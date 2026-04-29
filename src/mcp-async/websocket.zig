//! WebSocket Transport (RFC 6455) — server side adapter and client.
//!
//! Server side: wraps a `std.http.Server.WebSocket` (produced by
//! `Request.respondWebSocket`) so it presents the `mcp.Transport`
//! vtable. One MCP frame per WS message; text frames carry the
//! JSON-RPC payload.
//!
//! Client side: opens an HTTP/1.1 connection to the server, performs
//! the `Sec-WebSocket-Key` handshake, then sends/receives masked
//! frames. The framing logic mirrors the stdlib server's
//! `readSmallMessage`/`writeMessage` but with mask bits set on
//! outbound frames (clients MUST mask per RFC 6455 §5.3).

const std = @import("std");
const mcp = @import("mcp");

const McpError = mcp.McpError;
const Transport = mcp.Transport;
const TransportFrame = mcp.TransportFrame;

const ws_magic = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

// ---------------------------------------------------------------------------
// Server-side adapter
// ---------------------------------------------------------------------------

pub const ServerTransport = struct {
    allocator: std.mem.Allocator,
    ws: *std.http.Server.WebSocket,
    closed: bool = false,

    pub fn init(allocator: std.mem.Allocator, ws: *std.http.Server.WebSocket) ServerTransport {
        return .{ .allocator = allocator, .ws = ws };
    }

    pub fn transport(self: *ServerTransport) Transport {
        return .{ .ptr = self, .vtable = &server_vtable };
    }

    const server_vtable = Transport.VTable{
        .write_frame = serverWrite,
        .read_frame = serverRead,
        .close = serverClose,
    };

    fn serverWrite(ctx: *anyopaque, frame: TransportFrame) McpError!void {
        const self: *ServerTransport = @ptrCast(@alignCast(ctx));
        if (self.closed) return error.TransportClosed;
        self.ws.writeMessage(frame.bytes, .text) catch return error.TransportIo;
    }

    fn serverRead(ctx: *anyopaque, allocator: std.mem.Allocator) McpError![]u8 {
        const self: *ServerTransport = @ptrCast(@alignCast(ctx));
        if (self.closed) return error.TransportClosed;
        const msg = self.ws.readSmallMessage() catch |err| switch (err) {
            error.ConnectionClose => {
                self.closed = true;
                return error.TransportClosed;
            },
            else => return error.TransportIo,
        };
        return allocator.dupe(u8, msg.data) catch error.OutOfMemory;
    }

    fn serverClose(ctx: *anyopaque) void {
        const self: *ServerTransport = @ptrCast(@alignCast(ctx));
        self.closed = true;
    }
};

// ---------------------------------------------------------------------------
// Client-side
// ---------------------------------------------------------------------------

pub const ClientTransport = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    stream: std.Io.net.Stream,
    read_buf: []u8,
    write_buf: []u8,
    stream_reader: std.Io.net.Stream.Reader,
    stream_writer: std.Io.net.Stream.Writer,
    /// Random source used to mask outbound frames. RFC 6455 says the
    /// mask must be unpredictable; in tests a deterministic source is
    /// fine, in production callers plug in `io.random`.
    rand: *const fn (buf: []u8) void,
    closed: bool = false,
    /// In-progress fragmented message buffer. Allocated lazily.
    frag_buf: std.ArrayListUnmanaged(u8) = .empty,

    pub const Options = struct {
        host: []const u8,
        port: u16,
        /// Path on the server, e.g. "/" or "/mcp".
        path: []const u8 = "/",
        rand: *const fn (buf: []u8) void,
        /// Both buffers default to 64 KiB which fits the largest
        /// non-fragmented frame.
        read_buffer_size: usize = 64 * 1024,
        write_buffer_size: usize = 64 * 1024,
    };

    pub fn connect(allocator: std.mem.Allocator, io: std.Io, opts: Options) !ClientTransport {
        const addr = try std.Io.net.IpAddress.resolve(io, opts.host, opts.port);
        const stream = try std.Io.net.IpAddress.connect(&addr, io, .{});

        const read_buf = try allocator.alloc(u8, opts.read_buffer_size);
        errdefer allocator.free(read_buf);
        const write_buf = try allocator.alloc(u8, opts.write_buffer_size);
        errdefer allocator.free(write_buf);

        var self: ClientTransport = .{
            .allocator = allocator,
            .io = io,
            .stream = stream,
            .read_buf = read_buf,
            .write_buf = write_buf,
            .stream_reader = stream.reader(io, read_buf),
            .stream_writer = stream.writer(io, write_buf),
            .rand = opts.rand,
        };

        try self.handshake(opts.host, opts.port, opts.path);
        return self;
    }

    pub fn deinit(self: *ClientTransport) void {
        self.frag_buf.deinit(self.allocator);
        self.stream.close(self.io);
        self.allocator.free(self.read_buf);
        self.allocator.free(self.write_buf);
    }

    pub fn transport(self: *ClientTransport) Transport {
        return .{ .ptr = self, .vtable = &client_vtable };
    }

    const client_vtable = Transport.VTable{
        .write_frame = clientWrite,
        .read_frame = clientRead,
        .close = clientClose,
    };

    fn clientWrite(ctx: *anyopaque, frame: TransportFrame) McpError!void {
        const self: *ClientTransport = @ptrCast(@alignCast(ctx));
        if (self.closed) return error.TransportClosed;
        self.writeMaskedTextFrame(frame.bytes) catch return error.TransportIo;
    }

    fn clientRead(ctx: *anyopaque, allocator: std.mem.Allocator) McpError![]u8 {
        const self: *ClientTransport = @ptrCast(@alignCast(ctx));
        if (self.closed) return error.TransportClosed;
        const data = self.readNextMessage() catch |err| switch (err) {
            error.ConnectionClose => {
                self.closed = true;
                return error.TransportClosed;
            },
            else => return error.TransportIo,
        };
        return allocator.dupe(u8, data) catch error.OutOfMemory;
    }

    fn clientClose(ctx: *anyopaque) void {
        const self: *ClientTransport = @ptrCast(@alignCast(ctx));
        if (self.closed) return;
        self.closed = true;
        // Send a close frame; ignore failures — we're tearing down.
        var close_payload: [2]u8 = .{ 0x03, 0xe8 }; // 1000 normal closure
        self.writeFrame(.connection_close, &close_payload, true) catch {};
    }

    // ---- Handshake ----

    fn handshake(self: *ClientTransport, host: []const u8, port: u16, path: []const u8) !void {
        // RFC 6455 §4.1: 16 random bytes base64-encoded.
        var key_raw: [16]u8 = undefined;
        self.rand(&key_raw);
        var key_b64_buf: [24]u8 = undefined;
        const key_b64_len = std.base64.standard.Encoder.calcSize(key_raw.len);
        _ = std.base64.standard.Encoder.encode(key_b64_buf[0..key_b64_len], &key_raw);
        const key_b64 = key_b64_buf[0..key_b64_len];

        const w = &self.stream_writer.interface;
        try w.print(
            "GET {s} HTTP/1.1\r\nHost: {s}:{d}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: {s}\r\n\r\n",
            .{ path, host, port, key_b64 },
        );
        try w.flush();

        const r = &self.stream_reader.interface;
        // Consume status line + headers.
        const status_line = try r.takeDelimiterExclusive('\n');
        if (!std.mem.startsWith(u8, status_line, "HTTP/1.1 101")) return error.HandshakeFailed;

        var saw_accept = false;
        while (true) {
            const line = try r.takeDelimiterExclusive('\n');
            const trimmed = std.mem.trimRight(u8, line, "\r");
            if (trimmed.len == 0) break;
            if (std.ascii.startsWithIgnoreCase(trimmed, "sec-websocket-accept:")) {
                const val = std.mem.trim(u8, trimmed["sec-websocket-accept:".len..], " \t");
                const expected = computeAccept(key_b64);
                if (!std.mem.eql(u8, val, &expected)) return error.HandshakeFailed;
                saw_accept = true;
            }
        }
        if (!saw_accept) return error.HandshakeFailed;
    }

    fn computeAccept(client_key: []const u8) [28]u8 {
        var sha1 = std.crypto.hash.Sha1.init(.{});
        sha1.update(client_key);
        sha1.update(ws_magic);
        var digest: [20]u8 = undefined;
        sha1.final(&digest);
        var out: [28]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&out, &digest);
        return out;
    }

    // ---- Frame I/O ----

    fn writeMaskedTextFrame(self: *ClientTransport, data: []const u8) !void {
        try self.writeFrame(.text, data, false);
    }

    fn writeFrame(
        self: *ClientTransport,
        opcode: std.http.Server.WebSocket.Opcode,
        data: []const u8,
        is_close: bool,
    ) !void {
        _ = is_close;
        const w = &self.stream_writer.interface;

        // Header byte 0: FIN=1, opcode.
        const h0: u8 = 0x80 | @as(u8, @intFromEnum(opcode));
        try w.writeByte(h0);

        // Header byte 1: mask=1 + length.
        if (data.len < 126) {
            try w.writeByte(0x80 | @as(u8, @intCast(data.len)));
        } else if (data.len <= 0xffff) {
            try w.writeByte(0x80 | 126);
            try w.writeInt(u16, @intCast(data.len), .big);
        } else {
            try w.writeByte(0x80 | 127);
            try w.writeInt(u64, data.len, .big);
        }

        // Mask key.
        var mask: [4]u8 = undefined;
        self.rand(&mask);
        try w.writeAll(&mask);

        // Masked payload.
        var i: usize = 0;
        while (i < data.len) : (i += 1) {
            try w.writeByte(data[i] ^ mask[i % 4]);
        }
        try w.flush();
    }

    /// Read the next text or binary message, transparently handling
    /// fragmented messages and silently dropping pings (auto-pong) and
    /// pongs.
    fn readNextMessage(self: *ClientTransport) ![]const u8 {
        const r = &self.stream_reader.interface;
        self.frag_buf.clearRetainingCapacity();

        while (true) {
            const header = try r.takeArray(2);
            const h0 = header[0];
            const h1 = header[1];
            const fin = (h0 & 0x80) != 0;
            const opcode_raw: u4 = @intCast(h0 & 0x0f);
            const masked = (h1 & 0x80) != 0;
            const len_field: u7 = @intCast(h1 & 0x7f);

            const len: usize = switch (len_field) {
                126 => try r.takeInt(u16, .big),
                127 => std.math.cast(usize, try r.takeInt(u64, .big)) orelse return error.MessageOversize,
                else => len_field,
            };

            const mask: ?[4]u8 = if (masked) (try r.takeArray(4)).* else null;

            const payload = try r.take(len);
            if (mask) |m| {
                for (payload, 0..) |*b, idx| b.* ^= m[idx % 4];
            }

            const opcode: std.http.Server.WebSocket.Opcode = @enumFromInt(opcode_raw);
            switch (opcode) {
                .connection_close => return error.ConnectionClose,
                .ping => {
                    // Auto-respond with pong carrying same payload.
                    try self.writeFrame(.pong, payload, false);
                    continue;
                },
                .pong => continue,
                .text, .binary, .continuation => {},
                _ => return error.UnexpectedOpcode,
            }

            try self.frag_buf.appendSlice(self.allocator, payload);
            if (fin) break;
        }
        return self.frag_buf.items;
    }
};

const testing = std.testing;

// Deterministic stub random for tests.
fn stubRand(buf: []u8) void {
    for (buf, 0..) |*b, i| b.* = @intCast(i & 0xff);
}

test "computeAccept matches RFC 6455 §1.3 example" {
    const key = "dGhlIHNhbXBsZSBub25jZQ==";
    const got = ClientTransport.computeAccept(key);
    try testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", &got);
}

test "stub random fills deterministically" {
    var buf: [8]u8 = undefined;
    stubRand(&buf);
    try testing.expectEqual(@as(u8, 0), buf[0]);
    try testing.expectEqual(@as(u8, 7), buf[7]);
}
