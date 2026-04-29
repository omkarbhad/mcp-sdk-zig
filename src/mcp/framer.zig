//! Newline-delimited JSON framer for JSON-RPC over byte streams.
//!
//! The MCP stdio transport puts exactly one JSON object per line, terminated
//! by `\n` (and optionally preceded by `\r`). This framer reads from a byte
//! reader, returning one frame at a time, and distinguishes:
//!
//!   - `error.TransportClosed`  — clean EOF, nothing buffered.
//!   - `error.OversizedMessage` — a single line exceeded `max_frame_size`.
//!   - `error.MalformedJson`    — bytes were not valid UTF-8 / not valid
//!                                JSON. Surfaced separately so the caller can
//!                                emit a JSON-RPC `-32700 Parse error` instead
//!                                of dropping silently.
//!   - `error.TransportIo`      — anything the underlying reader threw.
//!
//! Trailing data without a final newline at EOF is treated as a single frame
//! after CR/whitespace normalisation; an empty trailing fragment is EOF.

const std = @import("std");
const McpError = @import("errors.zig").McpError;

pub const default_max_frame_size: usize = 64 * 1024 * 1024; // 64 MiB.

/// One decoded frame plus an `arena` whose lifetime owns `bytes` and any
/// derived JSON values. Caller calls `deinit` to free.
pub const Frame = struct {
    arena: std.heap.ArenaAllocator,
    bytes: []u8,

    pub fn deinit(self: *Frame) void {
        self.arena.deinit();
    }
};

/// Read-side framer. Buffers bytes until a `\n` is seen, then returns the
/// payload (with any trailing `\r` stripped) as a freshly-allocated `Frame`.
pub const LineDecoder = struct {
    allocator: std.mem.Allocator,
    /// Backing buffer for the in-progress line. Resized as bytes accumulate.
    buf: std.ArrayList(u8),
    max_frame_size: usize,
    eof: bool = false,

    pub fn init(allocator: std.mem.Allocator) LineDecoder {
        return .{
            .allocator = allocator,
            .buf = .empty,
            .max_frame_size = default_max_frame_size,
        };
    }

    pub fn initCapacity(allocator: std.mem.Allocator, max_frame_size: usize) LineDecoder {
        return .{
            .allocator = allocator,
            .buf = .empty,
            .max_frame_size = max_frame_size,
        };
    }

    pub fn deinit(self: *LineDecoder) void {
        self.buf.deinit(self.allocator);
    }

    /// Feed `chunk` into the decoder and try to extract one frame from the
    /// in-progress buffer. If no complete line is available yet, returns
    /// `null`. Callers loop: feed → drain → feed.
    ///
    /// A single call may produce at most one frame; remaining bytes (if a
    /// chunk straddles multiple lines) stay in the buffer for the next
    /// `feed` or `drain` call.
    pub fn feed(self: *LineDecoder, chunk: []const u8) McpError!?Frame {
        if (chunk.len == 0) return null;
        if (self.buf.items.len + chunk.len > self.max_frame_size and
            std.mem.indexOfScalar(u8, chunk, '\n') == null)
        {
            return error.OversizedMessage;
        }
        try self.buf.appendSlice(self.allocator, chunk);
        return self.takeOne();
    }

    /// Drain any remaining buffered frames without feeding new bytes. Returns
    /// `null` once the buffer holds no complete line.
    pub fn drain(self: *LineDecoder) McpError!?Frame {
        return self.takeOne();
    }

    /// Mark EOF. After this call, `flushEof` will emit any non-empty trailing
    /// fragment as a final frame; subsequent `drain` calls return `null`.
    pub fn markEof(self: *LineDecoder) void {
        self.eof = true;
    }

    /// On EOF, hand back any buffered partial line as a final frame after
    /// stripping a trailing `\r`. Returns `error.TransportClosed` if nothing
    /// is buffered. Caller should only invoke this once `markEof` has been
    /// called and `drain` has returned `null`.
    pub fn flushEof(self: *LineDecoder) McpError!Frame {
        if (!self.eof) return error.TransportIo;
        const trimmed = trimTrailingCr(self.buf.items);
        if (trimmed.len == 0) {
            self.buf.clearRetainingCapacity();
            return error.TransportClosed;
        }
        return self.takeFrame(trimmed.len);
    }

    fn takeOne(self: *LineDecoder) McpError!?Frame {
        const idx = std.mem.indexOfScalar(u8, self.buf.items, '\n') orelse return null;
        const frame = try self.takeFrame(idx);
        // Drop the consumed line + the newline itself.
        const consumed = idx + 1;
        const remaining = self.buf.items.len - consumed;
        std.mem.copyForwards(u8, self.buf.items[0..remaining], self.buf.items[consumed..]);
        self.buf.shrinkRetainingCapacity(remaining);
        return frame;
    }

    fn takeFrame(self: *LineDecoder, line_len: usize) McpError!Frame {
        const trimmed = trimTrailingCr(self.buf.items[0..line_len]);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();
        const owned = try arena.allocator().dupe(u8, trimmed);
        return .{ .arena = arena, .bytes = owned };
    }
};

fn trimTrailingCr(line: []const u8) []const u8 {
    if (line.len > 0 and line[line.len - 1] == '\r') return line[0 .. line.len - 1];
    return line;
}

/// Parse a frame's bytes into a `std.json.Value`, mapping JSON errors to
/// `McpError.MalformedJson`. The returned value's lifetime is bound to
/// `frame.arena`, so it stays alive until `frame.deinit()`.
pub fn parseFrameJson(frame: *Frame) McpError!std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, frame.arena.allocator(), frame.bytes, .{}) catch
        return error.MalformedJson;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "single frame in one feed" {
    var d = LineDecoder.init(testing.allocator);
    defer d.deinit();
    var frame = (try d.feed("{\"a\":1}\n")).?;
    defer frame.deinit();
    try testing.expectEqualStrings("{\"a\":1}", frame.bytes);
}

test "frame split across feeds" {
    var d = LineDecoder.init(testing.allocator);
    defer d.deinit();
    try testing.expect((try d.feed("{\"a\"")) == null);
    try testing.expect((try d.feed(":1}")) == null);
    var frame = (try d.feed("\n")).?;
    defer frame.deinit();
    try testing.expectEqualStrings("{\"a\":1}", frame.bytes);
}

test "two frames in one feed are drained one at a time" {
    var d = LineDecoder.init(testing.allocator);
    defer d.deinit();
    var f1 = (try d.feed("a\nb\n")).?;
    defer f1.deinit();
    try testing.expectEqualStrings("a", f1.bytes);

    var f2 = (try d.drain()).?;
    defer f2.deinit();
    try testing.expectEqualStrings("b", f2.bytes);

    try testing.expect((try d.drain()) == null);
}

test "trailing CR is stripped" {
    var d = LineDecoder.init(testing.allocator);
    defer d.deinit();
    var frame = (try d.feed("hi\r\n")).?;
    defer frame.deinit();
    try testing.expectEqualStrings("hi", frame.bytes);
}

test "EOF with no trailing data signals TransportClosed" {
    var d = LineDecoder.init(testing.allocator);
    defer d.deinit();
    d.markEof();
    try testing.expectError(error.TransportClosed, d.flushEof());
}

test "EOF with trailing fragment yields one final frame" {
    var d = LineDecoder.init(testing.allocator);
    defer d.deinit();
    _ = try d.feed("partial");
    d.markEof();
    var frame = try d.flushEof();
    defer frame.deinit();
    try testing.expectEqualStrings("partial", frame.bytes);
}

test "oversize frame is rejected without buffering" {
    var d = LineDecoder.initCapacity(testing.allocator, 8);
    defer d.deinit();
    try testing.expectError(error.OversizedMessage, d.feed("xxxxxxxxxxxxxxxxxx"));
}

test "parseFrameJson rejects malformed JSON distinctly" {
    var d = LineDecoder.init(testing.allocator);
    defer d.deinit();
    var frame = (try d.feed("not json\n")).?;
    defer frame.deinit();
    try testing.expectError(error.MalformedJson, parseFrameJson(&frame));
}

test "parseFrameJson succeeds on well-formed JSON" {
    var d = LineDecoder.init(testing.allocator);
    defer d.deinit();
    var frame = (try d.feed("{\"id\":1}\n")).?;
    defer frame.deinit();
    const v = try parseFrameJson(&frame);
    try testing.expect(v == .object);
}
