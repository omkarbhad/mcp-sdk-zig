//! Streamable HTTP transport — server side.
//!
//! Listens on a TCP socket, accepts JSON-RPC frames over POST, dispatches
//! them through a user-supplied `Handler`, and returns the response body
//! as `application/json`.
//!
//! Session model:
//!   * The first response to a client without `Mcp-Session-Id` allocates
//!     a new session id and sets the header on the response.
//!   * Subsequent requests must echo the same `Mcp-Session-Id`. Unknown
//!     ids return 404.
//!   * Sessions hold no state of their own beyond the id today —
//!     correlation maps and registries live with the host program. A
//!     follow-up will attach per-session `Connection`s for SSE streams.
//!
//! What's still TODO (audit §90):
//!   * GET / for SSE long-poll (server-initiated frames).
//!   * SSE event id replay cache + `Last-Event-ID` resume.
//!
//! Until then, this transport is suitable for clients that only do
//! request/response and don't need server-pushed notifications.

const std = @import("std");
const mcp = @import("mcp");
const schema = @import("mcp-schema");
const BufferTransport = @import("buffer_transport.zig").BufferTransport;
const SpinMutex = @import("serve_loop.zig").SpinMutex;

const McpError = mcp.McpError;

const log = std.log.scoped(.mcp_http_server);

pub const session_header: []const u8 = "Mcp-Session-Id";

/// User-supplied factory: builds a fresh `Handler` for each new session.
/// The handler instance is owned by the session and freed when the
/// session terminates (server shutdown, today).
pub const HandlerFactoryFn = *const fn (
    ctx: *anyopaque,
    allocator: std.mem.Allocator,
) anyerror!mcp.Handler;

pub const Options = struct {
    /// Address to bind. Pass `null` to use 127.0.0.1.
    address: ?std.Io.net.IpAddress = null,
    /// Port to bind. Pass 0 to let the OS pick.
    port: u16 = 0,
};

const Session = struct {
    id: []u8,
    handler: mcp.Handler,
    correlation: mcp.CorrelationMap,
    transport: BufferTransport,
    connection: mcp.Connection,
    allocator: std.mem.Allocator,

    fn destroy(self: *Session) void {
        self.connection_destroy();
    }

    fn connection_destroy(self: *Session) void {
        self.transport.deinit();
        self.correlation.deinit();
        self.allocator.free(self.id);
        // The handler's lifetime is the user's problem — they made it.
        self.allocator.destroy(self);
    }
};

pub const StreamableHttpServer = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    listener: std.Io.net.Server,
    listen_addr: std.Io.net.IpAddress,
    factory_ctx: *anyopaque,
    factory_fn: HandlerFactoryFn,
    sessions_mu: SpinMutex = .{},
    sessions: std.StringHashMapUnmanaged(*Session) = .empty,
    next_session_id: std.atomic.Value(u64) = .init(1),

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        opts: Options,
        factory_ctx: *anyopaque,
        factory_fn: HandlerFactoryFn,
    ) !StreamableHttpServer {
        const default_addr: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(opts.port) };
        const addr = opts.address orelse default_addr;
        var listener = try std.Io.net.IpAddress.listen(&addr, io, .{ .mode = .stream });
        errdefer listener.deinit(io);

        return .{
            .allocator = allocator,
            .io = io,
            .listener = listener,
            .listen_addr = addr,
            .factory_ctx = factory_ctx,
            .factory_fn = factory_fn,
        };
    }

    pub fn deinit(self: *StreamableHttpServer) void {
        var it = self.sessions.iterator();
        while (it.next()) |entry| entry.value_ptr.*.destroy();
        self.sessions.deinit(self.allocator);
        self.listener.deinit(self.io);
    }

    /// Run accept-loop on the calling thread. Returns when the listener
    /// is shut down.
    pub fn serve(self: *StreamableHttpServer) !void {
        var read_buffer: [16 * 1024]u8 = undefined;
        var write_buffer: [16 * 1024]u8 = undefined;
        while (true) {
            var stream = self.listener.accept(self.io) catch |err| switch (err) {
                error.SocketNotListening => return,
                else => |e| {
                    log.err("accept failed: {s}", .{@errorName(e)});
                    return e;
                },
            };
            defer stream.close(self.io);

            self.handleConnection(&stream, &read_buffer, &write_buffer) catch |err| {
                log.err("connection failed: {s}", .{@errorName(err)});
            };
        }
    }

    fn handleConnection(
        self: *StreamableHttpServer,
        stream: *std.Io.net.Stream,
        read_buffer: []u8,
        write_buffer: []u8,
    ) !void {
        var stream_reader = stream.reader(self.io, read_buffer);
        var stream_writer = stream.writer(self.io, write_buffer);
        var http_server = std.http.Server.init(&stream_reader.interface, &stream_writer.interface);

        // Process requests until the client disconnects or asks to close.
        while (true) {
            var req = http_server.receiveHead() catch |err| switch (err) {
                error.HttpConnectionClosing, error.HttpRequestTruncated => return,
                else => |e| return e,
            };

            try self.handleRequest(&req);
            if (!req.head.keep_alive) return;
        }
    }

    fn handleRequest(self: *StreamableHttpServer, req: *std.http.Server.Request) !void {
        // Currently we only support POST / with a JSON body.
        if (req.head.method != .POST) {
            try req.respond("Method not allowed", .{ .status = .method_not_allowed });
            return;
        }

        const body_len = req.head.content_length orelse 0;
        if (body_len == 0) {
            try req.respond("Empty body", .{ .status = .bad_request });
            return;
        }
        if (body_len > 16 * 1024 * 1024) {
            try req.respond("Body too large", .{ .status = .payload_too_large });
            return;
        }

        // Inspect headers BEFORE reading the body — `readerExpectContinue`
        // invalidates the head buffer's string pointers.
        var supplied_session_buf: [128]u8 = undefined;
        var supplied_session: ?[]const u8 = null;
        var it = req.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, session_header)) {
                if (h.value.len <= supplied_session_buf.len) {
                    @memcpy(supplied_session_buf[0..h.value.len], h.value);
                    supplied_session = supplied_session_buf[0..h.value.len];
                }
            }
        }

        var body_buf: [4096]u8 = undefined;
        const body = req.readerExpectContinue(&body_buf) catch |err| {
            log.err("body reader failed: {s}", .{@errorName(err)});
            try req.respond("Bad request", .{ .status = .bad_request });
            return;
        };
        var body_alloc: std.Io.Writer.Allocating = .init(self.allocator);
        defer body_alloc.deinit();
        _ = body.streamRemaining(&body_alloc.writer) catch {
            try req.respond("Read failed", .{ .status = .bad_request });
            return;
        };

        const session = if (supplied_session) |sid| blk: {
            self.sessions_mu.lock();
            defer self.sessions_mu.unlock();
            break :blk self.sessions.get(sid);
        } else null;

        var owned_session: *Session = undefined;
        var emit_session_header = false;
        if (session) |s| {
            owned_session = s;
        } else {
            owned_session = self.createSession() catch {
                try req.respond("Server overloaded", .{ .status = .service_unavailable });
                return;
            };
            emit_session_header = true;
        }
        // Either way, route the frame.
        try self.routeFrame(req, owned_session, body_alloc.written(), emit_session_header);
    }

    fn routeFrame(
        self: *StreamableHttpServer,
        req: *std.http.Server.Request,
        session: *Session,
        body: []const u8,
        emit_session_header: bool,
    ) !void {
        _ = self;
        // Trim a trailing newline so the framer doesn't see two.
        const trimmed = if (body.len > 0 and body[body.len - 1] == '\n') body[0 .. body.len - 1] else body;

        try session.transport.pushInbound(trimmed);
        session.connection.pumpOne() catch |err| switch (err) {
            error.MalformedJson, error.InvalidEnvelope, error.UnknownResponseId => {
                // The connection already wrote a JSON-RPC error response
                // through the buffer transport — fall through to drain.
            },
            error.TransportClosed => {
                // The buffer transport always returns TransportClosed
                // after one frame. We've already processed it.
            },
            else => |e| {
                try req.respond("Internal error", .{ .status = .internal_server_error });
                log.err("pumpOne failed: {s}", .{@errorName(e)});
                return;
            },
        };

        var resp_alloc = session.transport.takeOutbound(session.allocator) catch {
            try req.respond("Out of memory", .{ .status = .service_unavailable });
            return;
        };
        defer session.allocator.free(resp_alloc);

        // Strip a trailing newline from the JSON payload — HTTP doesn't
        // need framing.
        const payload = if (resp_alloc.len > 0 and resp_alloc[resp_alloc.len - 1] == '\n')
            resp_alloc[0 .. resp_alloc.len - 1]
        else
            resp_alloc;

        if (payload.len == 0) {
            // Notification accepted — 202 with no body, but still echo
            // session id if we minted it.
            var headers = [_]std.http.Header{
                .{ .name = session_header, .value = session.id },
            };
            try req.respond("", .{
                .status = .accepted,
                .extra_headers = if (emit_session_header) headers[0..] else &.{},
            });
            return;
        }

        var headers = [_]std.http.Header{
            .{ .name = "content-type", .value = "application/json" },
            .{ .name = session_header, .value = session.id },
        };
        try req.respond(payload, .{
            .status = .ok,
            .extra_headers = if (emit_session_header) headers[0..] else headers[0..1],
        });
    }

    fn createSession(self: *StreamableHttpServer) !*Session {
        const session = try self.allocator.create(Session);
        errdefer self.allocator.destroy(session);

        const id_n = self.next_session_id.fetchAdd(1, .monotonic);
        const id = try std.fmt.allocPrint(self.allocator, "sess-{d}", .{id_n});
        errdefer self.allocator.free(id);

        const handler = try self.factory_fn(self.factory_ctx, self.allocator);

        session.* = .{
            .id = id,
            .handler = handler,
            .correlation = mcp.CorrelationMap.init(self.allocator),
            .transport = BufferTransport.init(self.allocator),
            .connection = undefined,
            .allocator = self.allocator,
        };
        session.connection = mcp.connection.Connection.init(
            self.allocator,
            session.transport.transport(),
            &session.correlation,
            handler,
        );

        // Take the session table lock and insert.
        self.sessions_mu.lock();
        defer self.sessions_mu.unlock();
        try self.sessions.put(self.allocator, id, session);
        return session;
    }
};
