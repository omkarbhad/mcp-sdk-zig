//! Transport vtable.
//!
//! Synchronous, line-oriented. Every JSON-RPC message occupies exactly one
//! frame; the transport owns delimiting (newline-terminated). Concrete
//! implementations plug in alongside their I/O strategy (stdio, child
//! process, in-memory pipe).
//!
//! Per AUDIT §128: the writer side must not capture a borrowed transport
//! pointer in a queued send — concrete implementations are expected to own
//! their write side (file handle, internal buffer, channel to a writer
//! thread). The vtable is intentionally synchronous; concurrency lives in
//! whoever owns the transport.

const std = @import("std");
const McpError = @import("errors.zig").McpError;

/// One JSON-RPC message worth of bytes. The slice never includes framing
/// overhead; the transport adds delimiting on write.
pub const Frame = struct {
    bytes: []const u8,
};

/// Synchronous bidirectional byte channel for JSON-RPC frames.
pub const Transport = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Write a frame containing exactly one JSON-RPC message. The
        /// transport adds any framing (newline / length prefix / etc).
        write_frame: *const fn (ctx: *anyopaque, frame: Frame) McpError!void,

        /// Read the next frame, allocating bytes from `allocator`. Caller
        /// owns the returned slice. Returns `error.TransportClosed` on clean
        /// EOF.
        read_frame: *const fn (
            ctx: *anyopaque,
            allocator: std.mem.Allocator,
        ) McpError![]u8,

        /// Release any internal resources. Idempotent.
        close: *const fn (ctx: *anyopaque) void,
    };

    pub fn writeFrame(self: Transport, frame: Frame) McpError!void {
        return self.vtable.write_frame(self.ptr, frame);
    }

    pub fn readFrame(self: Transport, allocator: std.mem.Allocator) McpError![]u8 {
        return self.vtable.read_frame(self.ptr, allocator);
    }

    pub fn close(self: Transport) void {
        self.vtable.close(self.ptr);
    }
};

/// Encode a JSON-serializable value as a single newline-terminated frame
/// allocated by `allocator`. Caller owns the returned slice.
pub fn encodeFrame(
    allocator: std.mem.Allocator,
    value: anytype,
) McpError![]u8 {
    const body = std.json.Stringify.valueAlloc(
        allocator,
        value,
        .{ .emit_null_optional_fields = false },
    ) catch return error.OutOfMemory;
    defer allocator.free(body);

    const out = allocator.alloc(u8, body.len + 1) catch return error.OutOfMemory;
    @memcpy(out[0..body.len], body);
    out[body.len] = '\n';
    return out;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "encodeFrame appends newline and omits null optionals" {
    const Msg = struct {
        jsonrpc: []const u8 = "2.0",
        method: []const u8 = "ping",
        params: ?u32 = null,
    };
    const out = try encodeFrame(testing.allocator, Msg{});
    defer testing.allocator.free(out);
    try testing.expect(out[out.len - 1] == '\n');
    try testing.expect(std.mem.indexOf(u8, out, "params") == null);
    try testing.expect(std.mem.indexOf(u8, out, "\"method\":\"ping\"") != null);
}
