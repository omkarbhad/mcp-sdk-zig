//! Streamable HTTP transport — client side.
//!
//! Implements the request/response half of the MCP HTTP transport spec:
//!
//!   * Outbound JSON-RPC frames are POSTed as `application/json` to a
//!     single endpoint URL.
//!   * The server responds with one of:
//!       - 200 + `application/json`: a single JSON-RPC frame.
//!       - 200 + `text/event-stream`: an SSE stream of frames.
//!       - 202 / 204 with no body for accepted notifications.
//!   * The first response sets `Mcp-Session-Id`; we capture it and
//!     include `Mcp-Session-Id: <id>` on every subsequent request.
//!
//! Today this transport handles **single-shot JSON responses only**. SSE
//! streaming + the GET /events long-poll for server-initiated frames
//! land in a follow-up alongside the HTTP server.
//!
//! Like other things in `mcp-async`, this requires a real `std.Io`
//! (transitively via `std.http.Client`).

const std = @import("std");
const mcp = @import("mcp");
const auth_mod = @import("auth.zig");

const Transport = mcp.Transport;
const TransportFrame = mcp.TransportFrame;
const McpError = mcp.McpError;

const log = std.log.scoped(.mcp_http_client);

pub const session_header: []const u8 = "Mcp-Session-Id";

pub const StreamableHttpClient = struct {
    allocator: std.mem.Allocator,
    http: *std.http.Client,
    endpoint: []const u8,
    /// Optional bearer-token provider. When set, every POST gets an
    /// `Authorization: Bearer …` header.
    auth: ?*auth_mod.ClientCredentialsManager = null,
    /// Set once the server returns it on the first response. Subsequent
    /// requests echo it back via the `Mcp-Session-Id` header.
    session_id: ?[]u8 = null,

    /// FIFO of bytes the server delivered in response to a previous POST
    /// but that the caller hasn't consumed yet. The transport is
    /// half-duplex: every `writeFrame` POSTs and immediately captures
    /// the JSON response into `pending`; `readFrame` drains that queue.
    pending: std.ArrayListUnmanaged([]u8) = .empty,

    pub fn init(
        allocator: std.mem.Allocator,
        http: *std.http.Client,
        endpoint: []const u8,
    ) StreamableHttpClient {
        return .{ .allocator = allocator, .http = http, .endpoint = endpoint };
    }

    /// Attach an OAuth client-credentials manager to inject bearer tokens.
    pub fn withAuth(
        self: *StreamableHttpClient,
        manager: *auth_mod.ClientCredentialsManager,
    ) void {
        self.auth = manager;
    }

    pub fn deinit(self: *StreamableHttpClient) void {
        if (self.session_id) |s| self.allocator.free(s);
        for (self.pending.items) |b| self.allocator.free(b);
        self.pending.deinit(self.allocator);
    }

    pub fn transport(self: *StreamableHttpClient) Transport {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable = Transport.VTable{
        .write_frame = vtableWrite,
        .read_frame = vtableRead,
        .close = vtableClose,
    };

    fn vtableWrite(ctx: *anyopaque, frame: TransportFrame) McpError!void {
        const self: *StreamableHttpClient = @ptrCast(@alignCast(ctx));
        return self.post(frame.bytes);
    }

    fn vtableRead(ctx: *anyopaque, allocator: std.mem.Allocator) McpError![]u8 {
        const self: *StreamableHttpClient = @ptrCast(@alignCast(ctx));
        if (self.pending.items.len == 0) return error.TransportClosed;
        const bytes = self.pending.orderedRemove(0);
        defer self.allocator.free(bytes);
        return allocator.dupe(u8, bytes) catch error.OutOfMemory;
    }

    fn vtableClose(ctx: *anyopaque) void {
        _ = ctx;
        // Stateless w.r.t. the underlying HTTP client; the user owns its
        // lifetime separately.
    }

    fn post(self: *StreamableHttpClient, payload: []const u8) McpError!void {
        const uri = std.Uri.parse(self.endpoint) catch return error.TransportIo;

        // Build extra headers: Accept + optional session id + optional bearer.
        var extra_buf: [4]std.http.Header = undefined;
        var extra_count: usize = 0;
        extra_buf[extra_count] = .{ .name = "Accept", .value = "application/json, text/event-stream" };
        extra_count += 1;
        if (self.session_id) |sid| {
            extra_buf[extra_count] = .{ .name = session_header, .value = sid };
            extra_count += 1;
        }
        // If we have an auth manager, fetch a token and include it. The
        // bearer string lives in `bearer_buf` so the slice handed to the
        // HTTP layer outlives this function call's nested scopes.
        var bearer_buf: [512]u8 = undefined;
        if (self.auth) |a| {
            const token = a.bearerToken() catch return error.TransportIo;
            const formatted = std.fmt.bufPrint(&bearer_buf, "Bearer {s}", .{token}) catch return error.TransportIo;
            extra_buf[extra_count] = .{ .name = "Authorization", .value = formatted };
            extra_count += 1;
        }

        var response_body: std.Io.Writer.Allocating = .init(self.allocator);
        defer response_body.deinit();

        var redirect_buf: [4096]u8 = undefined;

        var req = self.http.request(.POST, uri, .{
            .redirect_behavior = .unhandled,
            .extra_headers = extra_buf[0..extra_count],
            .keep_alive = true,
        }) catch |err| {
            log.err("request open failed: {s}", .{@errorName(err)});
            return error.TransportIo;
        };
        defer req.deinit();

        req.transfer_encoding = .{ .content_length = payload.len };
        // Advertise the body's content type via the request's headers.
        req.headers.content_type = .{ .override = "application/json" };

        var body = req.sendBodyUnflushed(&.{}) catch return error.TransportIo;
        body.writer.writeAll(payload) catch return error.TransportIo;
        body.end() catch return error.TransportIo;
        req.connection.?.flush() catch return error.TransportIo;

        var response = req.receiveHead(&redirect_buf) catch return error.TransportIo;

        // Capture session id on first response (or refresh if the server
        // rotates it, which the spec permits).
        var it = response.head.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, session_header)) {
                if (self.session_id) |old| self.allocator.free(old);
                self.session_id = self.allocator.dupe(u8, h.value) catch return error.OutOfMemory;
            }
        }

        // Read body. For 202/204 with no payload there's nothing to
        // enqueue — that's correct behaviour for accepted notifications.
        const content_length = response.head.content_length orelse 0;
        if (response.head.status == .accepted or response.head.status == .no_content or content_length == 0) {
            return;
        }

        var transfer_buf: [4096]u8 = undefined;
        const reader = response.reader(&transfer_buf);
        _ = reader.streamRemaining(&response_body.writer) catch return error.TransportIo;

        const owned = self.allocator.dupe(u8, response_body.written()) catch return error.OutOfMemory;
        errdefer self.allocator.free(owned);
        self.pending.append(self.allocator, owned) catch return error.OutOfMemory;
    }
};
