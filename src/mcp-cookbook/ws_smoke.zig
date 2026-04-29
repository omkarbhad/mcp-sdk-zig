//! WebSocket smoke binary.
//!
//! Spawns a small TCP listener that, on the first inbound connection,
//! upgrades to WebSocket and serves one MCP `initialize` round-trip
//! through a `WsServerTransport`. A client thread connects, sends the
//! initialize frame, and asserts the response shape.
//!
//! Demonstrates that the WebSocket handshake (Sec-WebSocket-Key /
//! -Accept SHA-1 round-trip) and masked-frame encoding agree
//! end-to-end between client and server.

const std = @import("std");
const mcp = @import("mcp");
const schema = @import("mcp-schema");
const mcp_async = @import("mcp-async");
const mcp_server = @import("mcp-server");

const log = std.log.scoped(.ws_smoke);

const SharedState = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    server: *mcp_server.Server,
};

fn rand(buf: []u8) void {
    // Deterministic pseudo-random for the demo. Production should plug
    // in a real CSPRNG.
    var seed: u8 = 0x42;
    for (buf) |*b| {
        seed = seed *% 31 +% 7;
        b.* = seed;
    }
}

fn runServer(shared: *SharedState, port: u16) void {
    const addr: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(port) };
    var listener = std.Io.net.IpAddress.listen(&addr, shared.io, .{ .mode = .stream }) catch |e| {
        log.err("listen: {s}", .{@errorName(e)});
        return;
    };
    defer listener.deinit(shared.io);

    var stream = listener.accept(shared.io) catch |e| {
        log.err("accept: {s}", .{@errorName(e)});
        return;
    };
    defer stream.close(shared.io);

    var read_buf: [16 * 1024]u8 = undefined;
    var write_buf: [16 * 1024]u8 = undefined;
    var sr = stream.reader(shared.io, &read_buf);
    var sw = stream.writer(shared.io, &write_buf);
    var http_server = std.http.Server.init(&sr.interface, &sw.interface);

    var req = http_server.receiveHead() catch |e| {
        log.err("receiveHead: {s}", .{@errorName(e)});
        return;
    };
    var ws = req.respondWebSocket(.{
        .protocol = "mcp",
    }) catch |e| {
        log.err("respondWebSocket: {s}", .{@errorName(e)});
        return;
    };

    // Bridge the WebSocket into a Connection so the registered
    // `Server`'s built-in `initialize` handler runs.
    var ws_transport = mcp_async.WsServerTransport.init(shared.allocator, &ws);

    var correlation = mcp.CorrelationMap.init(shared.allocator);
    defer correlation.deinit();

    var conn = mcp.connection.Connection.init(
        shared.allocator,
        ws_transport.transport(),
        &correlation,
        shared.server.handler(),
    );
    shared.server.bindConnection(&conn);

    // One pump = one inbound frame, one response.
    conn.pumpOne() catch |e| log.err("pumpOne: {s}", .{@errorName(e)});
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var server = mcp_server.Server.init(gpa, .{
        .implementation = .{ .name = "mcp-ws-smoke", .version = "0.1.0" },
        .capabilities = .{},
    });
    defer server.deinit();
    try server.registerBuiltins();

    var shared = SharedState{ .allocator = gpa, .io = io, .server = &server };

    const port: u16 = 47880;
    const t = try std.Thread.spawn(.{}, runServer, .{ &shared, port });
    t.detach();

    // Tiny grace period for the server thread to bind. We can't poll
    // because the only "is it bound?" signal would be a successful
    // connect — which is exactly what we're about to do. Spin instead.
    var spin: u32 = 0;
    while (spin < 1_000_000) : (spin += 1) std.atomic.spinLoopHint();

    var client = try mcp_async.WsClientTransport.connect(gpa, io, .{
        .host = "127.0.0.1",
        .port = port,
        .path = "/",
        .rand = rand,
    });
    defer client.deinit();

    var correlation = mcp.CorrelationMap.init(gpa);
    defer correlation.deinit();

    const ClientHandler = struct {
        fn h(self: *@This()) mcp.Handler {
            return .{ .ptr = self, .vtable = &v };
        }
        const v = mcp.Handler.VTable{ .on_request = onReq, .on_notification = onNote };
        fn onReq(_: *anyopaque, _: mcp.InboundRequest, _: std.mem.Allocator) mcp.Outcome {
            return .{ .err = .{ .code = -32601, .message = "no" } };
        }
        fn onNote(_: *anyopaque, _: mcp.InboundNotification) void {}
    };
    var ch = ClientHandler{};
    var conn = mcp.connection.Connection.init(gpa, client.transport(), &correlation, ch.h());

    // Send `initialize`.
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const params: schema.InitializeRequestParams = .{
        .protocolVersion = schema.ProtocolVersion.latest,
        .capabilities = .{},
        .clientInfo = .{ .name = "ws-smoke", .version = "0" },
    };
    const bytes = try std.json.Stringify.valueAlloc(arena.allocator(), params, .{ .emit_null_optional_fields = false });
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), bytes, .{});
    const id = try conn.sendRequest("initialize", .{ .value = v });
    try conn.pumpOne();

    var done = correlation.take(id) orelse return error.NoResponse;
    defer done.deinit();
    if (done.outcome == .err) return error.InitializeFailed;

    log.info("OK: WebSocket round-trip succeeded", .{});
    std.process.exit(0);
}
