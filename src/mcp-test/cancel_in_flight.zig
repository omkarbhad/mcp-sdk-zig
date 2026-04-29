//! End-to-end concurrent cancellation test (audit §43).
//!
//! Wires:
//!   * Server side: a `Connection` with a `TaskManager` and a `ServeLoop`
//!     reader thread. Inbound requests dispatch onto the worker pool, so
//!     a `notifications/cancelled` arriving mid-flight gets parsed even
//!     while a slow tool is running.
//!   * Client side: a separate reader thread and a `SharedConnection`.
//!
//! The "slow" tool registers a cancellation token under the inbound
//! request id, spins polling the token, and returns `isError=true` on
//! cancel. The test asserts the token flipped *while* the tool was
//! running.

const std = @import("std");
const mcp = @import("mcp");
const schema = @import("mcp-schema");
const mcp_async = @import("mcp-async");
const mcp_server = @import("mcp-server");
const ThreadedPipe = @import("threaded_pipe.zig").ThreadedPipe;

const testing = std.testing;

const SlowTool = struct {
    server: *mcp_server.Server,
    started: std.atomic.Value(bool) = .init(false),
    observed_cancel: std.atomic.Value(bool) = .init(false),

    fn descriptor(arena: std.mem.Allocator) !schema.Tool {
        const empty = try std.json.parseFromSliceLeaky(std.json.Value, arena,
            \\{"type":"object"}
        , .{});
        return .{
            .name = "slow",
            .description = "Spins until cancelled",
            .inputSchema = .{ .value = empty },
        };
    }

    fn invoke(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        _: ?schema.RawValue,
    ) !schema.CallToolResult {
        const self: *SlowTool = @ptrCast(@alignCast(ctx));

        // Register a token under the request id we know the client will
        // use. (The client sends initialize=1 then tools/call=2.)
        var token = mcp.Token.init();
        try self.server.acquireToken(.{ .integer = 2 }, &token);
        defer self.server.releaseToken(.{ .integer = 2 });

        self.started.store(true, .release);

        // Spin until cancelled or timeout. The reader thread is free
        // because we're on a worker — so the cancel notification can
        // reach the token's flag.
        var spins: u64 = 0;
        while (spins < 50_000_000) : (spins += 1) {
            if (token.isCancelled()) {
                self.observed_cancel.store(true, .release);
                const blocks = try arena.alloc(schema.ContentBlock, 1);
                blocks[0] = .{ .text = .{ .text = "cancelled" } };
                return .{ .content = blocks, .isError = true };
            }
            std.atomic.spinLoopHint();
        }
        return error.TimedOut;
    }
};

const ClientHandler = struct {
    fn h(self: *@This()) mcp.Handler {
        return .{ .ptr = self, .vtable = &v };
    }
    const v = mcp.Handler.VTable{
        .on_request = onReq,
        .on_notification = onNote,
    };
    fn onReq(_: *anyopaque, _: mcp.InboundRequest, _: std.mem.Allocator) mcp.Outcome {
        return .{ .err = .{ .code = -32603, .message = "no" } };
    }
    fn onNote(_: *anyopaque, _: mcp.InboundNotification) void {}
};

const ClientReader = struct {
    connection: *mcp.Connection,
    stop_flag: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    fn start(self: *@This()) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }
    fn stop(self: *@This()) void {
        if (self.thread == null) return;
        self.stop_flag.store(true, .release);
        self.connection.transport.close();
        self.thread.?.join();
        self.thread = null;
    }
    fn run(self: *@This()) void {
        while (!self.stop_flag.load(.acquire)) {
            self.connection.pumpOne() catch |err| switch (err) {
                error.TransportClosed => return,
                error.MalformedJson, error.InvalidEnvelope, error.UnknownResponseId => continue,
                else => return,
            };
        }
    }
};

fn awaitResponse(shared: *mcp_async.SharedConnection, id: schema.RequestId) !mcp.CompletedOutcome {
    while (true) {
        if (shared.take(id)) |slot| return slot;
        std.atomic.spinLoopHint();
    }
}

test "in-flight tools/call is cancelled by notifications/cancelled via task pool" {
    const alloc = testing.allocator;

    var pipe = ThreadedPipe.init(alloc);
    defer pipe.deinit();
    var a = pipe.endA();
    var b = pipe.endB();

    var server = mcp_server.Server.init(alloc, .{
        .implementation = .{ .name = "cancel-server", .version = "0.0.1" },
        .capabilities = .{ .tools = .{ .listChanged = false } },
    });
    defer server.deinit();
    try server.registerBuiltins();

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();

    var tool = SlowTool{ .server = &server };
    try server.registerTool(try SlowTool.descriptor(arena.allocator()), &tool, SlowTool.invoke);

    // Server: connection backed by the threaded pipe, with a task pool
    // so handlers don't block the reader.
    var server_corr = mcp.CorrelationMap.init(alloc);
    defer server_corr.deinit();
    var server_conn = mcp.connection.Connection.init(alloc, b.transport(), &server_corr, server.handler());

    var tasks = try mcp.TaskManager.init(alloc, .{ .worker_count = 2, .queue_capacity = 16 });
    defer tasks.deinit();
    try tasks.start();
    server_conn.setTaskManager(&tasks);

    var serve_loop = mcp_async.ServeLoop.init(alloc, &server_conn);
    try serve_loop.start();
    defer serve_loop.stop();

    // Client side.
    var client_corr = mcp.CorrelationMap.init(alloc);
    defer client_corr.deinit();
    var client_handler = ClientHandler{};
    var client_conn = mcp.connection.Connection.init(alloc, a.transport(), &client_corr, client_handler.h());

    var client_reader = ClientReader{ .connection = &client_conn };
    try client_reader.start();
    defer client_reader.stop();

    var shared = mcp_async.SharedConnection.init(&client_conn);
    shared.attach();

    // Handshake (id = 1).
    {
        const params: schema.InitializeRequestParams = .{
            .protocolVersion = schema.ProtocolVersion.latest,
            .capabilities = .{},
            .clientInfo = .{ .name = "c", .version = "0" },
        };
        const bytes = try std.json.Stringify.valueAlloc(arena.allocator(), params, .{ .emit_null_optional_fields = false });
        const v = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), bytes, .{});
        const id = try shared.request("initialize", .{ .value = v });
        try testing.expectEqual(@as(i64, 1), id.integer);
        var done = try awaitResponse(&shared, id);
        done.deinit();
    }
    try shared.notify("notifications/initialized", null);
    while (server.state != .ready) std.atomic.spinLoopHint();

    // Slow tool call (id = 2).
    const call_params_struct: schema.CallToolRequestParams = .{ .name = "slow" };
    const call_bytes = try std.json.Stringify.valueAlloc(arena.allocator(), call_params_struct, .{ .emit_null_optional_fields = false });
    const call_parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), call_bytes, .{});
    const call_id = try shared.request("tools/call", .{ .value = call_parsed });

    // Wait until the handler has registered its token, then cancel.
    while (!tool.started.load(.acquire)) std.atomic.spinLoopHint();

    const cancel_params_struct: schema.CancelledNotificationParams = .{
        .requestId = call_id,
        .reason = "user aborted",
    };
    const cancel_bytes = try std.json.Stringify.valueAlloc(arena.allocator(), cancel_params_struct, .{ .emit_null_optional_fields = false });
    const cancel_parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), cancel_bytes, .{});
    try shared.notify(schema.notifications.method_cancelled, .{ .value = cancel_parsed });

    // The handler observes the flip and returns isError=true.
    var completed = try awaitResponse(&shared, call_id);
    defer completed.deinit();
    try testing.expect(completed.outcome == .result);
    try testing.expect(tool.observed_cancel.load(.acquire));

    const result = try std.json.parseFromValueLeaky(
        schema.CallToolResult,
        completed.arena.allocator(),
        completed.outcome.result.value,
        .{ .ignore_unknown_fields = true },
    );
    try testing.expect(result.isError.? == true);
    try testing.expectEqualStrings("cancelled", result.content[0].text.text);
}
