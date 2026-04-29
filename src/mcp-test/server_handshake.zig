//! Full client ↔ server handshake + tool round-trip over an in-memory pipe.
//!
//! The "client" is a bare `mcp.Connection` driving raw method calls; the
//! "server" is the high-level `mcp_server.Server` with builtins registered
//! and a single `add` tool exposed.

const std = @import("std");
const mcp = @import("mcp");
const schema = @import("mcp-schema");
const mcp_server = @import("mcp-server");
const MemoryPipe = @import("memory_pipe.zig").MemoryPipe;

const testing = std.testing;

/// Adds two numbers and returns the result both as a text content block
/// and a structured payload.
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

/// Client-side handler that refuses any inbound request and ignores
/// notifications. The conformance test only exercises client→server traffic.
const ClientHandler = struct {
    fn handler(self: *ClientHandler) mcp.Handler {
        return .{ .ptr = self, .vtable = &vtable };
    }
    const vtable = mcp.Handler.VTable{
        .on_request = onRequest,
        .on_notification = onNotification,
    };
    fn onRequest(_: *anyopaque, _: mcp.InboundRequest, _: std.mem.Allocator) mcp.Outcome {
        return .{ .err = .{ .code = schema.@"error".internal_error, .message = "client does not accept requests" } };
    }
    fn onNotification(_: *anyopaque, _: mcp.InboundNotification) void {}
};

fn paramsFromJson(arena: std.mem.Allocator, comptime src: []const u8) !?schema.RawValue {
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena, src, .{});
    return .{ .value = v };
}

test "initialize handshake transitions server through to ready and serves tools/call" {
    const alloc = testing.allocator;

    var pipe = MemoryPipe.init(alloc);
    defer pipe.deinit();
    var a = pipe.endA();
    var b = pipe.endB();

    // --- Server side ---
    var server = mcp_server.Server.init(alloc, .{
        .implementation = .{ .name = "test-server", .version = "0.0.1" },
        .capabilities = .{ .tools = .{ .listChanged = false } },
    });
    defer server.deinit();
    try server.registerBuiltins();

    // Tool registration uses an arena that outlives the test for the
    // descriptor's slices.
    var tool_arena = std.heap.ArenaAllocator.init(alloc);
    defer tool_arena.deinit();

    var add_tool = AddTool{};
    const desc = try AddTool.descriptor(tool_arena.allocator());
    try server.registerTool(desc, &add_tool, AddTool.invoke);

    var server_corr = mcp.CorrelationMap.init(alloc);
    defer server_corr.deinit();
    var server_conn = mcp.connection.Connection.init(alloc, b.transport(), &server_corr, server.handler());

    // --- Client side ---
    var client_corr = mcp.CorrelationMap.init(alloc);
    defer client_corr.deinit();
    var client_handler = ClientHandler{};
    var client_conn = mcp.connection.Connection.init(alloc, a.transport(), &client_corr, client_handler.handler());

    // --- Step 1: initialize round-trip ---
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();

    const init_params = try paramsFromJson(arena.allocator(),
        \\{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test-client","version":"0"}}
    );
    const init_id = try client_conn.sendRequest("initialize", init_params);
    try server_conn.pumpOne();
    try client_conn.pumpOne();

    var init_completed = client_corr.take(init_id).?;
    defer init_completed.deinit();
    try testing.expect(init_completed.outcome == .result);
    try testing.expectEqualStrings("test-server", init_completed.outcome.result.value.object.get("serverInfo").?.object.get("name").?.string);

    // Server is in `initialising` state until we send the notification.
    try testing.expectEqual(mcp_server.server.State.initialising, server.state);

    try client_conn.sendNotification("notifications/initialized", null);
    try server_conn.pumpOne();
    try testing.expectEqual(mcp_server.server.State.ready, server.state);

    // --- Step 2: tools/list returns the registered tool ---
    const list_id = try client_conn.sendRequest("tools/list", null);
    try server_conn.pumpOne();
    try client_conn.pumpOne();

    var list_completed = client_corr.take(list_id).?;
    defer list_completed.deinit();
    try testing.expect(list_completed.outcome == .result);
    const tools = list_completed.outcome.result.value.object.get("tools").?.array;
    try testing.expectEqual(@as(usize, 1), tools.items.len);
    try testing.expectEqualStrings("add", tools.items[0].object.get("name").?.string);

    // --- Step 3: tools/call invokes the tool and returns its content ---
    const call_params = try paramsFromJson(arena.allocator(),
        \\{"name":"add","arguments":{"a":2,"b":3}}
    );
    const call_id = try client_conn.sendRequest("tools/call", call_params);
    try server_conn.pumpOne();
    try client_conn.pumpOne();

    var call_completed = client_corr.take(call_id).?;
    defer call_completed.deinit();
    try testing.expect(call_completed.outcome == .result);
    const content = call_completed.outcome.result.value.object.get("content").?.array;
    try testing.expectEqual(@as(usize, 1), content.items.len);
    try testing.expectEqualStrings("5", content.items[0].object.get("text").?.string);
    try testing.expectEqual(@as(u32, 1), add_tool.invocations);
}

test "ping is answered before initialize completes" {
    const alloc = testing.allocator;

    var pipe = MemoryPipe.init(alloc);
    defer pipe.deinit();
    var a = pipe.endA();
    var b = pipe.endB();

    var server = mcp_server.Server.init(alloc, .{
        .implementation = .{ .name = "test-server", .version = "0.0.1" },
    });
    defer server.deinit();
    try server.registerBuiltins();

    var server_corr = mcp.CorrelationMap.init(alloc);
    defer server_corr.deinit();
    var server_conn = mcp.connection.Connection.init(alloc, b.transport(), &server_corr, server.handler());

    var client_corr = mcp.CorrelationMap.init(alloc);
    defer client_corr.deinit();
    var client_handler = ClientHandler{};
    var client_conn = mcp.connection.Connection.init(alloc, a.transport(), &client_corr, client_handler.handler());

    const id = try client_conn.sendRequest("ping", null);
    try server_conn.pumpOne();
    try client_conn.pumpOne();

    var completed = client_corr.take(id).?;
    defer completed.deinit();
    try testing.expect(completed.outcome == .result);
}
