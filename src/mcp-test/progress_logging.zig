//! Integration test: server-emitted progress + logging notifications,
//! client-side capture, and `logging/setLevel` filtering.
//!
//! A tool emits one log at `debug` (filtered by default), one log at
//! `warning` (always passes), and a single progress notification before
//! returning. The client uses a custom Handler that records every
//! notification it sees, then asserts the expected wire shapes.

const std = @import("std");
const mcp = @import("mcp");
const schema = @import("mcp-schema");
const mcp_server = @import("mcp-server");
const MemoryPipe = @import("memory_pipe.zig").MemoryPipe;

const testing = std.testing;

const NoisyTool = struct {
    server: *mcp_server.Server,

    fn descriptor(arena: std.mem.Allocator) !schema.Tool {
        const empty = try std.json.parseFromSliceLeaky(std.json.Value, arena,
            \\{"type":"object"}
        , .{});
        return .{ .name = "noisy", .inputSchema = .{ .value = empty } };
    }

    fn invoke(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        _: ?schema.RawValue,
    ) !schema.CallToolResult {
        const self: *NoisyTool = @ptrCast(@alignCast(ctx));

        // Debug-level log — should be filtered when min_log_level >= info.
        try self.server.sendLog(.{
            .level = .debug,
            .data = .{ .value = .{ .string = "noisy debug" } },
        });
        // Warning-level log — always passes the default filter.
        try self.server.sendLog(.{
            .level = .warning,
            .data = .{ .value = .{ .string = "noisy warning" } },
        });
        // Progress halfway through.
        try self.server.sendProgress(.{
            .progressToken = .{ .integer = 42 },
            .progress = 0.5,
            .total = 1.0,
        });

        const blocks = try arena.alloc(schema.ContentBlock, 1);
        blocks[0] = .{ .text = .{ .text = "done" } };
        return .{ .content = blocks, .isError = false };
    }
};

const RecordingClient = struct {
    allocator: std.mem.Allocator,
    log_levels: std.ArrayListUnmanaged([]const u8) = .empty,
    progress_count: u32 = 0,

    fn deinit(self: *RecordingClient) void {
        for (self.log_levels.items) |s| self.allocator.free(s);
        self.log_levels.deinit(self.allocator);
    }

    fn handler(self: *RecordingClient) mcp.Handler {
        return .{ .ptr = self, .vtable = &v };
    }

    const v = mcp.Handler.VTable{
        .on_request = onReq,
        .on_notification = onNote,
    };

    fn onReq(_: *anyopaque, _: mcp.InboundRequest, _: std.mem.Allocator) mcp.Outcome {
        return .{ .err = .{ .code = schema.@"error".internal_error, .message = "no" } };
    }

    fn onNote(ctx: *anyopaque, n: mcp.InboundNotification) void {
        const self: *RecordingClient = @ptrCast(@alignCast(ctx));
        if (std.mem.eql(u8, n.method, schema.notifications.method_logging_message)) {
            const params = n.params orelse return;
            const obj = if (params.value == .object) params.value.object else return;
            const lvl = obj.get("level") orelse return;
            if (lvl != .string) return;
            const copy = self.allocator.dupe(u8, lvl.string) catch return;
            self.log_levels.append(self.allocator, copy) catch return;
        } else if (std.mem.eql(u8, n.method, schema.notifications.method_progress)) {
            self.progress_count += 1;
        }
    }
};

test "progress and logging notifications flow through to client" {
    const alloc = testing.allocator;

    var pipe = MemoryPipe.init(alloc);
    defer pipe.deinit();
    var a = pipe.endA();
    var b = pipe.endB();

    var server = mcp_server.Server.init(alloc, .{
        .implementation = .{ .name = "x", .version = "0" },
        .capabilities = .{ .logging = .{ .value = .{ .object = .empty } }, .tools = .{} },
    });
    defer server.deinit();
    try server.registerBuiltins();

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();

    var tool = NoisyTool{ .server = &server };
    try server.registerTool(try NoisyTool.descriptor(arena.allocator()), &tool, NoisyTool.invoke);

    var server_corr = mcp.CorrelationMap.init(alloc);
    defer server_corr.deinit();
    var server_conn = mcp.connection.Connection.init(alloc, b.transport(), &server_corr, server.handler());
    server.bindConnection(&server_conn);

    var client_corr = mcp.CorrelationMap.init(alloc);
    defer client_corr.deinit();
    var client_state = RecordingClient{ .allocator = alloc };
    defer client_state.deinit();
    var client_conn = mcp.connection.Connection.init(alloc, a.transport(), &client_corr, client_state.handler());

    // Handshake.
    {
        const params: schema.InitializeRequestParams = .{
            .protocolVersion = schema.ProtocolVersion.latest,
            .capabilities = .{},
            .clientInfo = .{ .name = "c", .version = "0" },
        };
        const bytes = try std.json.Stringify.valueAlloc(arena.allocator(), params, .{ .emit_null_optional_fields = false });
        const v = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), bytes, .{});
        const id = try client_conn.sendRequest("initialize", .{ .value = v });
        try server_conn.pumpOne();
        try client_conn.pumpOne();
        var done = client_corr.take(id).?;
        done.deinit();
    }
    try client_conn.sendNotification(schema.notifications.method_initialized, null);
    try server_conn.pumpOne();

    // Call the noisy tool. The server emits 1 debug log (filtered), 1
    // warning log (delivered), and 1 progress notification, then writes
    // the actual response. That's three notification frames + one
    // response frame on the wire — but the debug log is suppressed
    // server-side, so the client sees two notifications + one response.
    const call_params: schema.CallToolRequestParams = .{ .name = "noisy" };
    const call_bytes = try std.json.Stringify.valueAlloc(arena.allocator(), call_params, .{ .emit_null_optional_fields = false });
    const call_v = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), call_bytes, .{});
    const call_id = try client_conn.sendRequest("tools/call", .{ .value = call_v });
    try server_conn.pumpOne();

    // Pump the warning log, the progress, then the call response.
    try client_conn.pumpOne();
    try client_conn.pumpOne();
    try client_conn.pumpOne();

    var done = client_corr.take(call_id).?;
    defer done.deinit();
    try testing.expect(done.outcome == .result);

    try testing.expectEqual(@as(usize, 1), client_state.log_levels.items.len);
    try testing.expectEqualStrings("warning", client_state.log_levels.items[0]);
    try testing.expectEqual(@as(u32, 1), client_state.progress_count);
}

test "logging/setLevel raises the floor and lets debug through" {
    const alloc = testing.allocator;
    var server = mcp_server.Server.init(alloc, .{
        .implementation = .{ .name = "x", .version = "0" },
    });
    defer server.deinit();
    try server.registerBuiltins();

    // Default minimum is `info` — debug filtered.
    try testing.expectEqual(schema.LoggingLevel.info, server.min_log_level);

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();

    // Drive the setLevel handler directly.
    const params_v = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(),
        \\{"level":"debug"}
    , .{});
    const outcome = server.handler().onRequest(.{
        .id = .{ .integer = 1 },
        .method = schema.notifications.method_set_level,
        .params = .{ .value = params_v },
    }, arena.allocator());

    try testing.expect(outcome == .result);
    try testing.expectEqual(schema.LoggingLevel.debug, server.min_log_level);
}
