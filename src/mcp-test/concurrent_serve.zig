//! Concurrent integration test for `ServeLoop` + `SharedConnection`.
//!
//! A high-level Server runs on its own reader thread inside `ServeLoop`. On
//! the client side we run a similar reader thread (just `pumpOne` in a
//! loop) so responses get delivered into the correlation map without the
//! caller pumping. Multiple producer threads then issue concurrent
//! `tools/call` requests through `SharedConnection.request` and assert
//! that every one comes back with the right answer.

const std = @import("std");
const mcp = @import("mcp");
const schema = @import("mcp-schema");
const mcp_async = @import("mcp-async");
const mcp_server = @import("mcp-server");
const ThreadedPipe = @import("threaded_pipe.zig").ThreadedPipe;

const testing = std.testing;

/// Tool: returns `{"echo": <method-arg>}`.
const EchoTool = struct {
    invocations: std.atomic.Value(u32) = .init(0),

    fn descriptor(arena: std.mem.Allocator) !schema.Tool {
        const schema_json = try std.json.parseFromSliceLeaky(
            std.json.Value,
            arena,
            \\{"type":"object","properties":{"x":{"type":"integer"}},"required":["x"]}
        ,
            .{},
        );
        return .{
            .name = "doubler",
            .description = "Returns 2*x",
            .inputSchema = .{ .value = schema_json },
        };
    }

    fn invoke(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        arguments: ?schema.RawValue,
    ) !schema.CallToolResult {
        const self: *EchoTool = @ptrCast(@alignCast(ctx));
        _ = self.invocations.fetchAdd(1, .monotonic);

        const Args = struct { x: i64 };
        const args = if (arguments) |a|
            try std.json.parseFromValueLeaky(Args, arena, a.value, .{ .ignore_unknown_fields = true })
        else
            return error.MissingArguments;

        const text = try std.fmt.allocPrint(arena, "{d}", .{args.x * 2});
        const blocks = try arena.alloc(schema.ContentBlock, 1);
        blocks[0] = .{ .text = .{ .text = text } };
        return .{ .content = blocks, .isError = false };
    }
};

/// Refuses inbound requests (the test only drives client→server traffic).
const ClientHandler = struct {
    fn h(self: *@This()) mcp.Handler {
        return .{ .ptr = self, .vtable = &v };
    }
    const v = mcp.Handler.VTable{
        .on_request = onReq,
        .on_notification = onNote,
    };
    fn onReq(_: *anyopaque, _: mcp.InboundRequest, _: std.mem.Allocator) mcp.Outcome {
        return .{ .err = .{ .code = schema.@"error".internal_error, .message = "no" } };
    }
    fn onNote(_: *anyopaque, _: mcp.InboundNotification) void {}
};

/// Send a typed request through `SharedConnection` and block-poll the
/// correlation map for the response. Used after the client-side reader
/// thread has been spun up to deliver inbound frames.
fn awaitResponse(
    comptime Result: type,
    shared: *mcp_async.SharedConnection,
    id: schema.RequestId,
) !mcp.CompletedOutcome {
    _ = Result;
    while (true) {
        if (shared.take(id)) |slot| return slot;
        std.atomic.spinLoopHint();
    }
}

const ClientReader = struct {
    connection: *mcp.Connection,
    stop_flag: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    fn start(self: *ClientReader) !void {
        self.thread = try std.Thread.spawn(.{}, ClientReader.run, .{self});
    }

    fn stop(self: *ClientReader) void {
        if (self.thread == null) return;
        self.stop_flag.store(true, .release);
        self.connection.transport.close();
        self.thread.?.join();
        self.thread = null;
    }

    fn run(self: *ClientReader) void {
        while (!self.stop_flag.load(.acquire)) {
            self.connection.pumpOne() catch |err| switch (err) {
                error.TransportClosed => return,
                error.MalformedJson, error.InvalidEnvelope, error.UnknownResponseId => continue,
                else => return,
            };
        }
    }
};

const Worker = struct {
    shared: *mcp_async.SharedConnection,
    arena: *std.heap.ArenaAllocator,
    arena_mu: *mcp_async.SpinMutex,
    input: i64,
    expected: i64,
    err_flag: *std.atomic.Value(u32),

    fn run(self: *Worker) void {
        self.execute() catch {
            _ = self.err_flag.fetchAdd(1, .monotonic);
        };
    }

    fn execute(self: *Worker) !void {
        // Build params under arena_mu so concurrent workers don't race
        // each other on the shared arena.
        const params: schema.RawValue = blk: {
            self.arena_mu.lock();
            defer self.arena_mu.unlock();
            const a = self.arena.allocator();

            // The arguments to tools/call need their own JSON object.
            var args: std.json.ObjectMap = .empty;
            try args.put(a, "x", .{ .integer = self.input });

            const Params = schema.CallToolRequestParams;
            const params_struct: Params = .{ .name = "doubler", .arguments = .{ .value = .{ .object = args } } };

            // Encode to bytes then re-parse so the resulting Value is
            // standalone and survives outside this critical section.
            const bytes = try std.json.Stringify.valueAlloc(a, params_struct, .{ .emit_null_optional_fields = false });
            const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{});
            break :blk schema.RawValue{ .value = parsed };
        };

        const id = try self.shared.request("tools/call", params);
        var completed = try awaitResponse(schema.CallToolResult, self.shared, id);
        defer completed.deinit();

        if (completed.outcome == .err) return error.PeerError;

        const parsed = try std.json.parseFromValueLeaky(
            schema.CallToolResult,
            completed.arena.allocator(),
            completed.outcome.result.value,
            .{ .ignore_unknown_fields = true },
        );

        if (parsed.content.len != 1) return error.UnexpectedShape;
        const text = parsed.content[0].text.text;
        const got = try std.fmt.parseInt(i64, text, 10);
        if (got != self.expected) return error.WrongAnswer;
    }
};

test "16 concurrent tools/call requests over ServeLoop all complete correctly" {
    const alloc = testing.allocator;

    var pipe = ThreadedPipe.init(alloc);
    defer pipe.deinit();
    var a = pipe.endA();
    var b = pipe.endB();

    // ----- Server side -----
    var server = mcp_server.Server.init(alloc, .{
        .implementation = .{ .name = "concurrent-server", .version = "0.0.1" },
        .capabilities = .{ .tools = .{ .listChanged = false } },
    });
    defer server.deinit();
    try server.registerBuiltins();

    var tool_arena = std.heap.ArenaAllocator.init(alloc);
    defer tool_arena.deinit();

    var tool = EchoTool{};
    try server.registerTool(try EchoTool.descriptor(tool_arena.allocator()), &tool, EchoTool.invoke);

    var server_corr = mcp.CorrelationMap.init(alloc);
    defer server_corr.deinit();
    var server_conn = mcp.connection.Connection.init(alloc, b.transport(), &server_corr, server.handler());

    var serve_loop = mcp_async.ServeLoop.init(alloc, &server_conn);
    try serve_loop.start();
    defer serve_loop.stop();

    // ----- Client side -----
    var client_corr = mcp.CorrelationMap.init(alloc);
    defer client_corr.deinit();
    var client_handler = ClientHandler{};
    var client_conn = mcp.connection.Connection.init(alloc, a.transport(), &client_corr, client_handler.h());

    var client_reader = ClientReader{ .connection = &client_conn };
    try client_reader.start();
    defer client_reader.stop();

    var shared = mcp_async.SharedConnection.init(&client_conn);
    shared.attach();

    // ----- Handshake (single-threaded) -----
    var hs_arena = std.heap.ArenaAllocator.init(alloc);
    defer hs_arena.deinit();

    {
        const init_params_struct: schema.InitializeRequestParams = .{
            .protocolVersion = schema.ProtocolVersion.latest,
            .capabilities = .{},
            .clientInfo = .{ .name = "concurrent-client", .version = "0" },
        };
        const bytes = try std.json.Stringify.valueAlloc(hs_arena.allocator(), init_params_struct, .{ .emit_null_optional_fields = false });
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, hs_arena.allocator(), bytes, .{});
        const init_id = try shared.request("initialize", .{ .value = parsed });
        var completed = try awaitResponse(schema.InitializeResult, &shared, init_id);
        completed.deinit();
    }
    try shared.notify("notifications/initialized", null);
    // Give the server thread a moment to advance the state machine. In
    // practice the next tools/call would block until ready anyway, but the
    // test asserts state directly.
    while (server.state != .ready) std.atomic.spinLoopHint();

    // ----- Concurrent workers -----
    const worker_count = 16;
    var workers: [worker_count]Worker = undefined;
    var threads: [worker_count]std.Thread = undefined;
    var err_flag: std.atomic.Value(u32) = .init(0);

    var arg_arena = std.heap.ArenaAllocator.init(alloc);
    defer arg_arena.deinit();
    var arg_mu: mcp_async.SpinMutex = .{};

    for (&workers, 0..) |*w, i| {
        const x: i64 = @intCast(i + 1);
        w.* = .{
            .shared = &shared,
            .arena = &arg_arena,
            .arena_mu = &arg_mu,
            .input = x,
            .expected = x * 2,
            .err_flag = &err_flag,
        };
    }
    for (&workers, 0..) |*w, i| {
        threads[i] = try std.Thread.spawn(.{}, Worker.run, .{w});
    }
    for (threads) |t| t.join();

    try testing.expectEqual(@as(u32, 0), err_flag.load(.acquire));
    try testing.expectEqual(@as(u32, worker_count), tool.invocations.load(.acquire));
}
