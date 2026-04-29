//! End-to-end smoke tests for `mcp.Connection` over an in-memory pipe.

const std = @import("std");
const mcp = @import("mcp");
const schema = @import("mcp-schema");
const MemoryPipe = @import("memory_pipe.zig").MemoryPipe;

/// Echoes every request back as `{"echo": <method>}`. Returns
/// `method_not_found` for an explicit `__missing__` method to exercise the
/// error path.
const EchoHandler = struct {
    last_notification: ?[]const u8 = null,
    arena: std.heap.ArenaAllocator,

    fn init(allocator: std.mem.Allocator) EchoHandler {
        return .{ .arena = std.heap.ArenaAllocator.init(allocator) };
    }

    fn deinit(self: *EchoHandler) void {
        self.arena.deinit();
    }

    fn handler(self: *EchoHandler) mcp.connection.Handler {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable = mcp.connection.Handler.VTable{
        .on_request = onRequest,
        .on_notification = onNotification,
    };

    fn onRequest(
        ctx: *anyopaque,
        request: mcp.connection.InboundRequest,
        arena: std.mem.Allocator,
    ) mcp.Outcome {
        const self: *EchoHandler = @alignCast(@ptrCast(ctx));
        _ = self;

        if (std.mem.eql(u8, request.method, "__missing__")) {
            return .{ .err = .{
                .code = schema.@"error".method_not_found,
                .message = "Method not found",
            } };
        }

        // Build `{"echo":"<method>"}` as a json.Value.
        var obj: std.json.ObjectMap = .empty;
        const method_copy = arena.dupe(u8, request.method) catch unreachable;
        obj.put(arena, "echo", .{ .string = method_copy }) catch unreachable;
        return .{ .result = .{ .value = .{ .object = obj } } };
    }

    fn onNotification(
        ctx: *anyopaque,
        notification: mcp.connection.InboundNotification,
    ) void {
        const self: *EchoHandler = @alignCast(@ptrCast(ctx));
        const copy = self.arena.allocator().dupe(u8, notification.method) catch return;
        self.last_notification = copy;
    }
};

/// Handler that ignores everything — used on the "client" side where we
/// don't expect inbound requests. Any inbound request becomes an
/// internal_error so the test can detect it.
const ClientHandler = struct {
    fn handler(self: *ClientHandler) mcp.connection.Handler {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable = mcp.connection.Handler.VTable{
        .on_request = onRequest,
        .on_notification = onNotification,
    };

    fn onRequest(
        ctx: *anyopaque,
        request: mcp.connection.InboundRequest,
        arena: std.mem.Allocator,
    ) mcp.Outcome {
        _ = ctx;
        _ = request;
        _ = arena;
        return .{ .err = .{
            .code = schema.@"error".internal_error,
            .message = "client does not accept requests",
        } };
    }

    fn onNotification(
        ctx: *anyopaque,
        notification: mcp.connection.InboundNotification,
    ) void {
        _ = ctx;
        _ = notification;
    }
};

const testing = std.testing;

test "request gets routed back as a response" {
    const alloc = testing.allocator;
    var pipe = MemoryPipe.init(alloc);
    defer pipe.deinit();

    var a = pipe.endA();
    var b = pipe.endB();

    var client_corr = mcp.CorrelationMap.init(alloc);
    defer client_corr.deinit();
    var client_handler = ClientHandler{};
    var client = mcp.connection.Connection.init(alloc, a.transport(), &client_corr, client_handler.handler());

    var server_corr = mcp.CorrelationMap.init(alloc);
    defer server_corr.deinit();
    var server_handler = EchoHandler.init(alloc);
    defer server_handler.deinit();
    var server = mcp.connection.Connection.init(alloc, b.transport(), &server_corr, server_handler.handler());

    const id = try client.sendRequest("ping", null);
    try server.pumpOne(); // server reads, dispatches, writes response
    try client.pumpOne(); // client reads, completes correlation slot

    var completed = client_corr.take(id).?;
    defer completed.deinit();
    try testing.expect(completed.outcome == .result);
    const echo_v = completed.outcome.result.value.object.get("echo").?;
    try testing.expectEqualStrings("ping", echo_v.string);
}

test "unknown method returns method_not_found, connection stays open" {
    const alloc = testing.allocator;
    var pipe = MemoryPipe.init(alloc);
    defer pipe.deinit();

    var a = pipe.endA();
    var b = pipe.endB();

    var client_corr = mcp.CorrelationMap.init(alloc);
    defer client_corr.deinit();
    var client_handler = ClientHandler{};
    var client = mcp.connection.Connection.init(alloc, a.transport(), &client_corr, client_handler.handler());

    var server_corr = mcp.CorrelationMap.init(alloc);
    defer server_corr.deinit();
    var server_handler = EchoHandler.init(alloc);
    defer server_handler.deinit();
    var server = mcp.connection.Connection.init(alloc, b.transport(), &server_corr, server_handler.handler());

    const id = try client.sendRequest("__missing__", null);
    try server.pumpOne();
    try client.pumpOne();

    var completed = client_corr.take(id).?;
    defer completed.deinit();
    try testing.expect(completed.outcome == .err);
    try testing.expectEqual(schema.@"error".method_not_found, completed.outcome.err.code);

    // And the next request still works.
    const id2 = try client.sendRequest("ping", null);
    try server.pumpOne();
    try client.pumpOne();
    var completed2 = client_corr.take(id2).?;
    defer completed2.deinit();
    try testing.expect(completed2.outcome == .result);
}

test "notifications are delivered without a response" {
    const alloc = testing.allocator;
    var pipe = MemoryPipe.init(alloc);
    defer pipe.deinit();

    var a = pipe.endA();
    var b = pipe.endB();

    var client_corr = mcp.CorrelationMap.init(alloc);
    defer client_corr.deinit();
    var client_handler = ClientHandler{};
    var client = mcp.connection.Connection.init(alloc, a.transport(), &client_corr, client_handler.handler());

    var server_corr = mcp.CorrelationMap.init(alloc);
    defer server_corr.deinit();
    var server_handler = EchoHandler.init(alloc);
    defer server_handler.deinit();
    var server = mcp.connection.Connection.init(alloc, b.transport(), &server_corr, server_handler.handler());

    try client.sendNotification("notifications/initialized", null);
    try server.pumpOne();

    try testing.expect(server_handler.last_notification != null);
    try testing.expectEqualStrings("notifications/initialized", server_handler.last_notification.?);
}

test "abandoned request still consumes the inbound response without leaking" {
    const alloc = testing.allocator;
    var pipe = MemoryPipe.init(alloc);
    defer pipe.deinit();

    var a = pipe.endA();
    var b = pipe.endB();

    var client_corr = mcp.CorrelationMap.init(alloc);
    defer client_corr.deinit();
    var client_handler = ClientHandler{};
    var client = mcp.connection.Connection.init(alloc, a.transport(), &client_corr, client_handler.handler());

    var server_corr = mcp.CorrelationMap.init(alloc);
    defer server_corr.deinit();
    var server_handler = EchoHandler.init(alloc);
    defer server_handler.deinit();
    var server = mcp.connection.Connection.init(alloc, b.transport(), &server_corr, server_handler.handler());

    const id = try client.sendRequest("ping", null);
    client_corr.abandon(id);

    try server.pumpOne();
    try client.pumpOne();

    // Slot was abandoned so the outcome is dropped on arrival; correlation
    // map ends empty.
    try testing.expectEqual(@as(usize, 0), client_corr.pendingCount());
    try testing.expect(client_corr.take(id) == null);
}
