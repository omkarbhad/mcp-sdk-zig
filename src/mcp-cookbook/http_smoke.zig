//! HTTP smoke binary.
//!
//! Stands up a `StreamableHttpServer` on 127.0.0.1:0, drives it with a
//! `StreamableHttpClient` from the same process (different thread), runs
//! the handshake and one `tools/call`, then shuts down.
//!
//! `zig build cookbook` builds the binary; running it prints OK / FAIL.

const std = @import("std");
const mcp = @import("mcp");
const schema = @import("mcp-schema");
const mcp_async = @import("mcp-async");
const mcp_server = @import("mcp-server");
const mcp_client = @import("mcp-client");
const mcp_macros = @import("mcp-macros");

const log = std.log.scoped(.http_smoke);

const AddTool = struct {
    pub const Params = struct { a: f64, b: f64 };
    pub const Result = struct { sum: f64 };

    fn invoke(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        arguments: ?schema.RawValue,
    ) !schema.CallToolResult {
        _ = ctx;
        const args_v = (arguments orelse return error.MissingArguments).value;
        const args = try std.json.parseFromValueLeaky(Params, arena, args_v, .{ .ignore_unknown_fields = true });
        const sum = args.a + args.b;
        const text = try std.fmt.allocPrint(arena, "{d}", .{sum});
        const blocks = try arena.alloc(schema.ContentBlock, 1);
        blocks[0] = .{ .text = .{ .text = text } };
        return .{ .content = blocks, .isError = false };
    }
};

const SharedState = struct {
    allocator: std.mem.Allocator,
    server: *mcp_server.Server,
    add_tool: *AddTool,
    arena: *std.heap.ArenaAllocator,
};

fn factory(ctx: *anyopaque, allocator: std.mem.Allocator, session_conn: *mcp.Connection) !mcp.Handler {
    _ = allocator;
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
        .implementation = .{ .name = "mcp-http-smoke", .version = "0.1.0" },
        .capabilities = .{ .tools = .{ .listChanged = false } },
    });
    defer server.deinit();
    try server.registerBuiltins();

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var add_tool = AddTool{};
    const desc = try mcp_macros.defineTool(AddTool, arena.allocator(), .{
        .name = "add",
        .description = "Sum two numbers",
    });
    try server.registerTool(desc, &add_tool, AddTool.invoke);

    var shared = SharedState{
        .allocator = gpa,
        .server = &server,
        .add_tool = &add_tool,
        .arena = &arena,
    };

    const start_port: u16 = 47720;
    const initd = try mcp_async.StreamableHttpServer.initRetryPort(gpa, io, start_port, 32, &shared, factory);
    var http_server = initd.server;
    defer http_server.deinit();

    const bound_port = initd.port;
    log.info("listening on 127.0.0.1:{d}", .{bound_port});

    const t = try std.Thread.spawn(.{}, runServer, .{&http_server});
    // The smoke binary detaches the server thread and exits — proper
    // shutdown requires a quit-signal mechanism that the bare
    // `std.http.Server` doesn't provide today.
    t.detach();

    // Build client.
    var http = std.http.Client{ .allocator = gpa, .io = io };
    defer http.deinit();

    const url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/", .{bound_port});
    defer gpa.free(url);

    var transport = mcp_async.StreamableHttpClient.init(gpa, &http, url);
    defer transport.deinit();

    var correlation = mcp.CorrelationMap.init(gpa);
    defer correlation.deinit();

    const ClientHandler = struct {
        fn h(self: *@This()) mcp.Handler {
            return .{ .ptr = self, .vtable = &v };
        }
        const v = mcp.Handler.VTable{ .on_request = onReq, .on_notification = onNote };
        fn onReq(_: *anyopaque, _: mcp.InboundRequest, _: std.mem.Allocator) mcp.Outcome {
            return .{ .err = .{ .code = schema.@"error".internal_error, .message = "no" } };
        }
        fn onNote(_: *anyopaque, _: mcp.InboundNotification) void {}
    };
    var client_handler = ClientHandler{};
    var conn = mcp.connection.Connection.init(gpa, transport.transport(), &correlation, client_handler.h());

    // Handshake.
    {
        const init_params: schema.InitializeRequestParams = .{
            .protocolVersion = schema.ProtocolVersion.latest,
            .capabilities = .{},
            .clientInfo = .{ .name = "smoke", .version = "0" },
        };
        const bytes = try std.json.Stringify.valueAlloc(arena.allocator(), init_params, .{ .emit_null_optional_fields = false });
        const v = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), bytes, .{});
        const id = try conn.sendRequest("initialize", .{ .value = v });
        try conn.pumpOne();
        var done = correlation.take(id) orelse return error.NoResponse;
        defer done.deinit();
        if (done.outcome == .err) {
            log.err("initialize failed: code={d} msg={s}", .{ done.outcome.err.code, done.outcome.err.message });
            return error.InitializeFailed;
        }
    }
    try conn.sendNotification("notifications/initialized", null);
    // The server-side state machine needs the inbound notification frame
    // pumped through too. The HTTP server does that synchronously when
    // the request body arrives; we just don't get a response.

    // tools/call
    const call_params: schema.CallToolRequestParams = .{
        .name = "add",
        .arguments = .{ .value = blk: {
            var obj: std.json.ObjectMap = .empty;
            try obj.put(arena.allocator(), "a", .{ .integer = 7 });
            try obj.put(arena.allocator(), "b", .{ .integer = 8 });
            break :blk .{ .object = obj };
        } },
    };
    const call_bytes = try std.json.Stringify.valueAlloc(arena.allocator(), call_params, .{ .emit_null_optional_fields = false });
    const call_v = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), call_bytes, .{});
    const call_id = try conn.sendRequest("tools/call", .{ .value = call_v });
    try conn.pumpOne();
    var call_completed = correlation.take(call_id) orelse return error.NoResponse;
    defer call_completed.deinit();
    if (call_completed.outcome == .err) return error.CallFailed;

    const result = try std.json.parseFromValueLeaky(schema.CallToolResult, call_completed.arena.allocator(), call_completed.outcome.result.value, .{ .ignore_unknown_fields = true });
    log.info("tools/call result: {s}", .{result.content[0].text.text});
    log.info("OK", .{});

    // We exit immediately; OS reclaims the listener fd. A real binary
    // would loop on the accept thread until a quit signal.
    std.process.exit(0);
}
