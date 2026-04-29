//! `notifications/cancelled` plumbing test.
//!
//! End-to-end cancellation of a *running* handler requires the handler to
//! execute off the reader thread (the audit's task-manager work, §43).
//! Until that lands the synchronous dispatcher means a long handler
//! blocks the reader and the cancel notification never gets parsed.
//!
//! The pieces we *can* prove now:
//!   1. `Server.acquireToken` records a token under the request id.
//!   2. The cancelled-notification handler flips that token.
//!   3. A handler that polls `token.isCancelled()` would observe the cancel
//!      (covered by `cancellation.zig` unit tests in mcp/).
//!
//! When the task manager exists this file gets a real over-the-wire test.

const std = @import("std");
const mcp = @import("mcp");
const schema = @import("mcp-schema");
const mcp_server = @import("mcp-server");

const testing = std.testing;

test "Server.acquireToken + cancelled-notification flips the token" {
    const alloc = testing.allocator;
    var server = mcp_server.Server.init(alloc, .{
        .implementation = .{ .name = "x", .version = "0.0.1" },
    });
    defer server.deinit();
    try server.registerBuiltins();

    var token = mcp.Token.init();
    try server.acquireToken(.{ .integer = 7 }, &token);
    defer server.releaseToken(.{ .integer = 7 });

    try testing.expect(!token.isCancelled());

    // Drive the cancelled-notification handler directly through the
    // dispatcher, simulating an inbound notification.
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const params_v = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(),
        \\{"requestId":7,"reason":"user aborted"}
    , .{});

    const handler = server.handler();
    handler.onNotification(.{
        .method = schema.notifications.method_cancelled,
        .params = .{ .value = params_v },
    });

    try testing.expect(token.isCancelled());
}

test "cancel notification for unknown id is a no-op" {
    const alloc = testing.allocator;
    var server = mcp_server.Server.init(alloc, .{
        .implementation = .{ .name = "x", .version = "0.0.1" },
    });
    defer server.deinit();
    try server.registerBuiltins();

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const params_v = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(),
        \\{"requestId":999}
    , .{});

    server.handler().onNotification(.{
        .method = schema.notifications.method_cancelled,
        .params = .{ .value = params_v },
    });
    // No assertion — just that we don't crash on unknown id.
}
