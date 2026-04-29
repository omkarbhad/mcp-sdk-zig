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
const SseCache = @import("sse_cache.zig").SseCache;

const McpError = mcp.McpError;

const log = std.log.scoped(.mcp_http_server);

pub const session_header: []const u8 = "Mcp-Session-Id";

/// User-supplied factory: builds a fresh `Handler` for each new session.
/// The handler instance is owned by the session and freed when the
/// session terminates (server shutdown, today).
///
/// The session's outbound `Connection` is passed in so the user can wire
/// it as the outbound channel for any per-session notifications they
/// emit (e.g. `Server.bindConnection`).
pub const HandlerFactoryFn = *const fn (
    ctx: *anyopaque,
    allocator: std.mem.Allocator,
    session_connection: *mcp.Connection,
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
    sse_cache: SseCache,
    allocator: std.mem.Allocator,

    fn destroy(self: *Session) void {
        self.transport.deinit();
        self.correlation.deinit();
        self.sse_cache.deinit();
        self.allocator.free(self.id);
        // The handler's lifetime is the user's problem — they made it.
        self.allocator.destroy(self);
    }
};

/// How many events we keep per session for SSE replay. The audit-flagged
/// concern is that a too-small cache silently drops events; clients
/// reconnecting with `Last-Event-ID` below the cache front receive a 404.
pub const default_sse_cache_capacity: usize = 256;

/// Long-poll budget for the GET endpoint. When the cache has no events
/// after the client's `Last-Event-ID`, we spin-wait this many iterations
/// before responding with an empty body. Roughly tens of milliseconds on
/// modern hardware — enough to surface server-pushed notifications
/// without holding a worker thread for very long.
pub const default_long_poll_iters: u64 = 50_000_000;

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

    /// Try `start_port`, `start_port+1`, …, `start_port+max_attempts-1`
    /// until one binds. Returns the bound `StreamableHttpServer` plus
    /// the port it landed on. Useful for cookbook / test binaries that
    /// would otherwise collide with TIME_WAIT sockets from prior runs.
    pub const InitResult = struct {
        server: StreamableHttpServer,
        port: u16,
    };

    pub fn initRetryPort(
        allocator: std.mem.Allocator,
        io: std.Io,
        start_port: u16,
        max_attempts: u16,
        factory_ctx: *anyopaque,
        factory_fn: HandlerFactoryFn,
    ) !InitResult {
        var attempt: u16 = 0;
        while (attempt < max_attempts) : (attempt += 1) {
            const port = start_port + attempt;
            const result = StreamableHttpServer.init(
                allocator,
                io,
                .{ .port = port },
                factory_ctx,
                factory_fn,
            ) catch |err| switch (err) {
                error.AddressInUse => continue,
                else => return err,
            };
            return .{ .server = result, .port = port };
        }
        return error.AddressInUse;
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
        // Inspect headers BEFORE consuming the body — `readerExpectContinue`
        // invalidates the head buffer's string pointers.
        var supplied_session_buf: [128]u8 = undefined;
        var last_event_id_buf: [32]u8 = undefined;
        var supplied_session: ?[]const u8 = null;
        var last_event_id: ?u64 = null;
        var it = req.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, session_header)) {
                if (h.value.len <= supplied_session_buf.len) {
                    @memcpy(supplied_session_buf[0..h.value.len], h.value);
                    supplied_session = supplied_session_buf[0..h.value.len];
                }
            } else if (std.ascii.eqlIgnoreCase(h.name, "Last-Event-ID")) {
                if (h.value.len <= last_event_id_buf.len) {
                    @memcpy(last_event_id_buf[0..h.value.len], h.value);
                    const stamped = last_event_id_buf[0..h.value.len];
                    last_event_id = std.fmt.parseInt(u64, stamped, 10) catch null;
                }
            }
        }

        switch (req.head.method) {
            .GET => return self.handleGet(req, supplied_session, last_event_id),
            .POST => {},
            else => {
                // 405 — close the connection rather than try to keep it
                // alive, because methods like PUT/DELETE without a
                // declared body length make `discardBody` panic.
                try req.respond("Method not allowed", .{
                    .status = .method_not_allowed,
                    .keep_alive = false,
                });
                return;
            },
        }

        const body_len = req.head.content_length orelse 0;
        if (body_len == 0) {
            try req.respond("Empty body", .{
                .status = .bad_request,
                .keep_alive = false,
            });
            return;
        }
        if (body_len > 16 * 1024 * 1024) {
            try req.respond("Body too large", .{
                .status = .payload_too_large,
                .keep_alive = false,
            });
            return;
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
            // Strict session check on POST: if the client sent a session
            // header we don't know, return 404 so it starts a fresh one.
            if (supplied_session != null) {
                try req.respond("Unknown session", .{ .status = .not_found });
                return;
            }
            owned_session = self.createSession() catch {
                try req.respond("Server overloaded", .{ .status = .service_unavailable });
                return;
            };
            emit_session_header = true;
        }
        try self.routeFrame(req, owned_session, body_alloc.written(), emit_session_header);
    }

    fn handleGet(
        self: *StreamableHttpServer,
        req: *std.http.Server.Request,
        supplied_session: ?[]const u8,
        last_event_id: ?u64,
    ) !void {
        const sid = supplied_session orelse {
            try req.respond("Session id required", .{ .status = .bad_request });
            return;
        };
        const session = blk: {
            self.sessions_mu.lock();
            defer self.sessions_mu.unlock();
            break :blk self.sessions.get(sid);
        } orelse {
            try req.respond("Unknown session", .{ .status = .not_found });
            return;
        };

        const since = last_event_id orelse 0;

        // First pass: replay anything already in the cache.
        var replay = session.sse_cache.replaySince(since) catch |err| switch (err) {
            error.LastEventIdBeforeCacheFront => {
                // Audit §90: client is too far behind to recover.
                try req.respond("Last-Event-ID below cache front", .{ .status = .not_found });
                return;
            },
            error.OutOfMemory => {
                try req.respond("Out of memory", .{ .status = .service_unavailable });
                return;
            },
        };

        // If the cache had nothing new and the client supplied a cursor,
        // long-poll briefly so server-pushed events surface without the
        // client immediately re-issuing the GET. Without a cursor we
        // return immediately — the client is doing initial sync.
        if (replay.len == 0 and last_event_id != null) {
            const generation_at_start = session.sse_cache.snapshot();
            _ = session.sse_cache.waitForNewer(generation_at_start, default_long_poll_iters);
            // Re-replay; whatever arrived is now in the cache.
            session.sse_cache.freeReplay(replay);
            replay = session.sse_cache.replaySince(since) catch |err| switch (err) {
                error.LastEventIdBeforeCacheFront => {
                    try req.respond("Last-Event-ID below cache front", .{ .status = .not_found });
                    return;
                },
                error.OutOfMemory => {
                    try req.respond("Out of memory", .{ .status = .service_unavailable });
                    return;
                },
            };
        }
        defer session.sse_cache.freeReplay(replay);

        // Build the SSE body up front. v1 returns immediately after
        // replay — true long-polling needs a condvar that waits for new
        // pushes, which is a follow-up. Clients reconnect via
        // exponential backoff if the body is empty.
        var body: std.Io.Writer.Allocating = .init(self.allocator);
        defer body.deinit();
        for (replay) |entry| {
            try writeSseEvent(&body.writer, entry.event_id, entry.data);
        }

        var headers = [_]std.http.Header{
            .{ .name = "content-type", .value = "text/event-stream" },
            .{ .name = "cache-control", .value = "no-cache" },
            .{ .name = session_header, .value = session.id },
        };
        try req.respond(body.written(), .{
            .status = .ok,
            .extra_headers = headers[0..],
        });
    }

    fn routeFrame(
        self: *StreamableHttpServer,
        req: *std.http.Server.Request,
        session: *Session,
        body: []const u8,
        emit_session_header: bool,
    ) !void {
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

        const frames = session.transport.drainOutbound() catch {
            try req.respond("Out of memory", .{ .status = .service_unavailable });
            return;
        };
        defer {
            for (frames) |f| session.allocator.free(f);
            session.allocator.free(frames);
        }

        if (frames.len == 0) {
            // Notification accepted — 202 with no body.
            var headers = [_]std.http.Header{
                .{ .name = session_header, .value = session.id },
            };
            try req.respond("", .{
                .status = .accepted,
                .extra_headers = if (emit_session_header) headers[0..] else &.{},
            });
            return;
        }

        if (frames.len == 1) {
            // Single response — return as JSON for clients that don't
            // care about SSE.
            var headers = [_]std.http.Header{
                .{ .name = "content-type", .value = "application/json" },
                .{ .name = session_header, .value = session.id },
            };
            try req.respond(frames[0], .{
                .status = .ok,
                .extra_headers = if (emit_session_header) headers[0..] else headers[0..1],
            });
            return;
        }

        // Multiple frames → SSE. Each frame becomes one event with a
        // monotonic id sourced from the session's replay cache.
        var sse_body: std.Io.Writer.Allocating = .init(self.allocator);
        defer sse_body.deinit();
        for (frames) |frame| {
            const event_id = session.sse_cache.push(frame) catch {
                try req.respond("Out of memory", .{ .status = .service_unavailable });
                return;
            };
            try writeSseEvent(&sse_body.writer, event_id, frame);
        }

        var headers = [_]std.http.Header{
            .{ .name = "content-type", .value = "text/event-stream" },
            .{ .name = "cache-control", .value = "no-cache" },
            .{ .name = session_header, .value = session.id },
        };
        try req.respond(sse_body.written(), .{
            .status = .ok,
            .extra_headers = if (emit_session_header) headers[0..] else headers[0..2],
        });
    }

    // (writeSseEvent lives at module scope, below.)

    fn createSession(self: *StreamableHttpServer) !*Session {
        const session = try self.allocator.create(Session);
        errdefer self.allocator.destroy(session);

        const id_n = self.next_session_id.fetchAdd(1, .monotonic);
        const id = try std.fmt.allocPrint(self.allocator, "sess-{d}", .{id_n});
        errdefer self.allocator.free(id);

        // Initialise everything the factory needs first; the handler comes
        // last so it can capture the session's connection (so that
        // sendLog / sendProgress write back to *this* session).
        session.* = .{
            .id = id,
            .handler = stubHandler(),
            .correlation = mcp.CorrelationMap.init(self.allocator),
            .transport = BufferTransport.init(self.allocator),
            .sse_cache = SseCache.init(self.allocator, default_sse_cache_capacity),
            .connection = undefined,
            .allocator = self.allocator,
        };
        session.connection = mcp.connection.Connection.init(
            self.allocator,
            session.transport.transport(),
            &session.correlation,
            session.handler,
        );

        const real_handler = try self.factory_fn(self.factory_ctx, self.allocator, &session.connection);
        session.handler = real_handler;
        session.connection.handler = real_handler;

        // Take the session table lock and insert.
        self.sessions_mu.lock();
        defer self.sessions_mu.unlock();
        try self.sessions.put(self.allocator, id, session);
        return session;
    }
};

/// Dummy handler used while a session's connection is being set up — gets
/// replaced before any frames are pumped through it.
fn stubHandler() mcp.Handler {
    const Stub = struct {
        var dummy: u8 = 0;
        const vtable = mcp.Handler.VTable{
            .on_request = onReq,
            .on_notification = onNote,
        };
        fn onReq(_: *anyopaque, _: mcp.InboundRequest, _: std.mem.Allocator) mcp.Outcome {
            return .{ .err = .{ .code = -32603, .message = "stub" } };
        }
        fn onNote(_: *anyopaque, _: mcp.InboundNotification) void {}
    };
    return .{ .ptr = &Stub.dummy, .vtable = &Stub.vtable };
}

fn writeSseEvent(
    w: *std.Io.Writer,
    event_id: u64,
    data: []const u8,
) !void {
    try w.print("id: {d}\n", .{event_id});
    // SSE forbids embedded newlines in a single data: line; split.
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |line| {
        try w.print("data: {s}\n", .{line});
    }
    try w.writeAll("\n");
}
