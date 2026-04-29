//! Full-stack integration test: high-level Client ↔ high-level Server over
//! the in-memory pipe. The client drives the connection synchronously by
//! pumping its own transport between sends, but it still calls into a
//! background-style server that needs its own `pumpOne` to make progress.
//!
//! For this single-threaded test we manually alternate `client` / `server`
//! pumps inside a small driver loop. Phase 4 will replace this with a real
//! reader thread on the server side.

const std = @import("std");
const mcp = @import("mcp");
const schema = @import("mcp-schema");
const mcp_server = @import("mcp-server");
const mcp_client = @import("mcp-client");
const MemoryPipe = @import("memory_pipe.zig").MemoryPipe;

const testing = std.testing;

/// Server-side `add` tool — reused from server_handshake but kept local to
/// avoid cross-test coupling.
const AddTool = struct {
    invocations: u32 = 0,

    fn descriptor(arena: std.mem.Allocator) !schema.Tool {
        const schema_json = try std.json.parseFromSliceLeaky(
            std.json.Value,
            arena,
            \\{"type":"object","properties":{"a":{"type":"number"},"b":{"type":"number"}},"required":["a","b"]}
        ,
            .{},
        );
        return .{
            .name = "add",
            .description = "Sum two numbers",
            .inputSchema = .{ .value = schema_json },
        };
    }

    fn invoke(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        arguments: ?schema.RawValue,
    ) !schema.CallToolResult {
        const self: *AddTool = @ptrCast(@alignCast(ctx));
        self.invocations += 1;

        const Args = struct { a: f64, b: f64 };
        const args = if (arguments) |a|
            try std.json.parseFromValueLeaky(Args, arena, a.value, .{ .ignore_unknown_fields = true })
        else
            return error.MissingArguments;

        const sum = args.a + args.b;
        const text = try std.fmt.allocPrint(arena, "{d}", .{sum});
        const blocks = try arena.alloc(schema.ContentBlock, 1);
        blocks[0] = .{ .text = .{ .text = text } };
        return .{ .content = blocks, .isError = false };
    }
};

/// Wraps a server-side `Connection` so the client's pump loop can advance
/// it whenever a frame is waiting on the wire. Implemented as a `Handler`
/// hooked into the client's connection: every time the client pumps an
/// inbound frame, it first runs `server.pumpOne()` to produce that frame.
const Driver = struct {
    server_conn: *mcp.Connection,
    /// Set when the server side hits TransportClosed.
    server_done: bool = false,

    /// Pump server until it produces at least one outbound frame to the
    /// client. The MemoryPipe is purely buffered, so a single pump turn is
    /// always enough for our request/response shapes.
    fn step(self: *Driver) !void {
        if (self.server_done) return;
        self.server_conn.pumpOne() catch |err| switch (err) {
            error.TransportClosed => {
                self.server_done = true;
            },
            else => return err,
        };
    }
};

/// Helper: drive both ends of a single client.request call.
fn driveCall(comptime Result: type, client: *mcp_client.Client, driver: *Driver, method: []const u8, params: anytype) !mcp_client.Response(Result) {
    // Issue the call but keep a manual loop so we can pump the server in
    // between client pumps.
    const id = blk: {
        var send_arena = std.heap.ArenaAllocator.init(client.allocator);
        defer send_arena.deinit();
        const params_value: ?schema.RawValue = if (@TypeOf(params) == @TypeOf(null))
            null
        else inner: {
            const bytes = try std.json.Stringify.valueAlloc(send_arena.allocator(), params, .{ .emit_null_optional_fields = false });
            const parsed = try std.json.parseFromSliceLeaky(std.json.Value, send_arena.allocator(), bytes, .{});
            break :inner schema.RawValue{ .value = parsed };
        };
        break :blk try client.connection.sendRequest(method, params_value);
    };

    while (true) {
        if (client.correlation.take(id)) |*slot| {
            var owned = slot.*;
            switch (owned.outcome) {
                .err => {
                    owned.deinit();
                    return error.PeerError;
                },
                .result => |r| {
                    const v = try std.json.parseFromValueLeaky(Result, owned.arena.allocator(), r.value, .{ .ignore_unknown_fields = true });
                    return mcp_client.Response(Result){ .arena = owned.arena, .value = v };
                },
            }
        }
        try driver.step();
        client.connection.pumpOne() catch |err| switch (err) {
            error.MalformedJson, error.InvalidEnvelope, error.UnknownResponseId => continue,
            else => return err,
        };
    }
}

test "client drives full handshake and tool call against high-level server" {
    const alloc = testing.allocator;

    var pipe = MemoryPipe.init(alloc);
    defer pipe.deinit();
    var a = pipe.endA();
    var b = pipe.endB();

    // Server
    var server = mcp_server.Server.init(alloc, .{
        .implementation = .{ .name = "test-server", .version = "0.0.1" },
        .capabilities = .{ .tools = .{ .listChanged = false } },
    });
    defer server.deinit();
    try server.registerBuiltins();

    var tool_arena = std.heap.ArenaAllocator.init(alloc);
    defer tool_arena.deinit();
    var add_tool = AddTool{};
    try server.registerTool(try AddTool.descriptor(tool_arena.allocator()), &add_tool, AddTool.invoke);

    var server_corr = mcp.CorrelationMap.init(alloc);
    defer server_corr.deinit();
    var server_conn = mcp.connection.Connection.init(alloc, b.transport(), &server_corr, server.handler());

    // Client
    var client_corr = mcp.CorrelationMap.init(alloc);
    defer client_corr.deinit();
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
    var client_handler = ClientHandler{};
    var client_conn = mcp.connection.Connection.init(alloc, a.transport(), &client_corr, client_handler.h());
    var client = mcp_client.Client.init(alloc, &client_conn, &client_corr);

    var driver = Driver{ .server_conn = &server_conn };

    // 1. initialize
    var init_resp = try driveCall(schema.InitializeResult, &client, &driver, "initialize",
        schema.InitializeRequestParams{
            .protocolVersion = schema.ProtocolVersion.latest,
            .capabilities = .{},
            .clientInfo = .{ .name = "test-client", .version = "0" },
        });
    defer init_resp.deinit();
    try testing.expectEqualStrings("test-server", init_resp.value.serverInfo.name);

    // 2. notifications/initialized — fire-and-forget; pump server once.
    try client.notifyInitialized();
    try driver.step();
    try testing.expectEqual(mcp_server.server.State.ready, server.state);

    // 3. tools/list
    var list_resp = try driveCall(schema.ListToolsResult, &client, &driver, "tools/list", null);
    defer list_resp.deinit();
    try testing.expectEqual(@as(usize, 1), list_resp.value.tools.len);
    try testing.expectEqualStrings("add", list_resp.value.tools[0].name);

    // 4. tools/call
    var args_arena = std.heap.ArenaAllocator.init(alloc);
    defer args_arena.deinit();
    const args_v = try std.json.parseFromSliceLeaky(std.json.Value, args_arena.allocator(),
        \\{"a":7,"b":8}
    , .{});
    var call_resp = try driveCall(schema.CallToolResult, &client, &driver, "tools/call",
        schema.CallToolRequestParams{ .name = "add", .arguments = .{ .value = args_v } });
    defer call_resp.deinit();
    try testing.expectEqual(@as(usize, 1), call_resp.value.content.len);
    try testing.expectEqualStrings("15", call_resp.value.content[0].text.text);
    try testing.expectEqual(@as(u32, 1), add_tool.invocations);
}
