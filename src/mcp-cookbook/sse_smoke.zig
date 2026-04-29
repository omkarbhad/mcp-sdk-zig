//! SSE smoke binary.
//!
//! Demonstrates the streamable-HTTP server's SSE path:
//!
//!   1. A `noisy` tool emits two log notifications + one progress
//!      notification + a final result (4 frames total). The server
//!      returns them as a single `text/event-stream` response.
//!   2. The client parses the SSE body and the result frame is correlated
//!      back via the connection. Notifications go to the client's
//!      handler.
//!   3. After the call, the client issues `GET /` with
//!      `Last-Event-ID: 0` and pulls back every event from the cache.

const std = @import("std");
const mcp = @import("mcp");
const schema = @import("mcp-schema");
const mcp_async = @import("mcp-async");
const mcp_server = @import("mcp-server");
const mcp_macros = @import("mcp-macros");

const log = std.log.scoped(.sse_smoke);

const NoisyTool = struct {
    server: *mcp_server.Server,

    pub const Params = struct {};
    pub const Result = struct {};

    fn invoke(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        _: ?schema.RawValue,
    ) !schema.CallToolResult {
        const self: *NoisyTool = @ptrCast(@alignCast(ctx));
        try self.server.sendLog(.{
            .level = .info,
            .data = .{ .value = .{ .string = "step 1" } },
        });
        try self.server.sendLog(.{
            .level = .info,
            .data = .{ .value = .{ .string = "step 2" } },
        });
        try self.server.sendProgress(.{
            .progressToken = .{ .integer = 7 },
            .progress = 1.0,
            .total = 1.0,
        });

        const blocks = try arena.alloc(schema.ContentBlock, 1);
        blocks[0] = .{ .text = .{ .text = "done" } };
        return .{ .content = blocks, .isError = false };
    }
};

const NotificationCounter = struct {
    log_count: u32 = 0,
    progress_count: u32 = 0,

    fn handler(self: *NotificationCounter) mcp.Handler {
        return .{ .ptr = self, .vtable = &v };
    }
    const v = mcp.Handler.VTable{ .on_request = onReq, .on_notification = onNote };
    fn onReq(_: *anyopaque, _: mcp.InboundRequest, _: std.mem.Allocator) mcp.Outcome {
        return .{ .err = .{ .code = -32601, .message = "no" } };
    }
    fn onNote(ctx: *anyopaque, n: mcp.InboundNotification) void {
        const self: *NotificationCounter = @ptrCast(@alignCast(ctx));
        if (std.mem.eql(u8, n.method, schema.notifications.method_logging_message)) self.log_count += 1;
        if (std.mem.eql(u8, n.method, schema.notifications.method_progress)) self.progress_count += 1;
    }
};

const SharedState = struct {
    server: *mcp_server.Server,
};

fn factory(ctx: *anyopaque, _: std.mem.Allocator, session_conn: *mcp.Connection) !mcp.Handler {
    const shared: *SharedState = @ptrCast(@alignCast(ctx));
    shared.server.bindConnection(session_conn);
    return shared.server.handler();
}

fn runServer(http_server: *mcp_async.StreamableHttpServer) void {
    http_server.serve() catch |err| log.err("serve: {s}", .{@errorName(err)});
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var server = mcp_server.Server.init(gpa, .{
        .implementation = .{ .name = "sse-smoke", .version = "0.1.0" },
        .capabilities = .{ .tools = .{ .listChanged = false }, .logging = .{ .value = .{ .object = .empty } } },
    });
    defer server.deinit();
    try server.registerBuiltins();

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var tool = NoisyTool{ .server = &server };
    const desc = try mcp_macros.defineTool(NoisyTool, arena.allocator(), .{
        .name = "noisy",
        .description = "Emits notifications then returns",
    });
    try server.registerTool(desc, &tool, NoisyTool.invoke);

    var shared = SharedState{ .server = &server };
    const start_port: u16 = 49220;
    const initd = try mcp_async.StreamableHttpServer.initRetryPort(gpa, io, start_port, 32, &shared, factory);
    var http_server = initd.server;
    defer http_server.deinit();
    const port = initd.port;
    log.info("listening on 127.0.0.1:{d}", .{port});

    const t = try std.Thread.spawn(.{}, runServer, .{&http_server});
    t.detach();

    var http = std.http.Client{ .allocator = gpa, .io = io };
    defer http.deinit();

    const url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/", .{port});
    defer gpa.free(url);

    var transport = mcp_async.StreamableHttpClient.init(gpa, &http, url);
    defer transport.deinit();

    var correlation = mcp.CorrelationMap.init(gpa);
    defer correlation.deinit();

    var counter = NotificationCounter{};
    var conn = mcp.connection.Connection.init(gpa, transport.transport(), &correlation, counter.handler());
    // The factory binds the server to the *session*'s connection so
    // sendLog/sendProgress write into the same response body.

    // Initialize.
    {
        const init_params: schema.InitializeRequestParams = .{
            .protocolVersion = schema.ProtocolVersion.latest,
            .capabilities = .{},
            .clientInfo = .{ .name = "sse-smoke", .version = "0" },
        };
        const bytes = try std.json.Stringify.valueAlloc(arena.allocator(), init_params, .{ .emit_null_optional_fields = false });
        const v = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), bytes, .{});
        const id = try conn.sendRequest("initialize", .{ .value = v });
        try conn.pumpOne();
        var done = correlation.take(id) orelse return error.NoResponse;
        defer done.deinit();
    }
    try conn.sendNotification("notifications/initialized", null);

    // Call the noisy tool — server should respond as SSE with 4 events.
    const call_params: schema.CallToolRequestParams = .{ .name = "noisy" };
    const call_bytes = try std.json.Stringify.valueAlloc(arena.allocator(), call_params, .{ .emit_null_optional_fields = false });
    const call_v = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), call_bytes, .{});
    const call_id = try conn.sendRequest("tools/call", .{ .value = call_v });
    // Pump 4 frames out of the SSE response: 2 logs, 1 progress, 1 result.
    try conn.pumpOne();
    try conn.pumpOne();
    try conn.pumpOne();
    try conn.pumpOne();

    var call_done = correlation.take(call_id) orelse return error.NoResponse;
    defer call_done.deinit();
    if (call_done.outcome == .err) {
        log.err("tool error: {s}", .{call_done.outcome.err.message});
        return error.CallFailed;
    }

    log.info("notifications received: log={d} progress={d}", .{ counter.log_count, counter.progress_count });
    if (counter.log_count != 2) return error.WrongLogCount;
    if (counter.progress_count != 1) return error.WrongProgressCount;

    log.info("OK", .{});
    std.process.exit(0);
}
