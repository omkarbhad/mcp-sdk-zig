//! In-memory transport adapter.
//!
//! Used by the HTTP server to bridge a single request/response cycle into
//! the duplex `Connection` model: callers stage inbound frame bytes via
//! `pushInbound`, then call `pumpOne` on a `Connection` that wraps this
//! transport, then call `takeOutbound` to recover whatever the handler
//! wrote.
//!
//! Each `pushInbound` adds exactly one logical frame (no newline framing
//! — we deliver it whole). `readFrame` returns the queued bytes once
//! and then reports `error.TransportClosed` so the connection can't
//! block waiting for more input.

const std = @import("std");
const mcp = @import("mcp");
const McpError = mcp.McpError;
const Transport = mcp.Transport;
const TransportFrame = mcp.TransportFrame;

pub const BufferTransport = struct {
    allocator: std.mem.Allocator,
    inbound: std.ArrayListUnmanaged([]u8) = .empty,
    outbound: std.ArrayListUnmanaged([]u8) = .empty,
    closed: bool = false,

    pub fn init(allocator: std.mem.Allocator) BufferTransport {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *BufferTransport) void {
        for (self.inbound.items) |b| self.allocator.free(b);
        self.inbound.deinit(self.allocator);
        for (self.outbound.items) |b| self.allocator.free(b);
        self.outbound.deinit(self.allocator);
    }

    pub fn transport(self: *BufferTransport) Transport {
        return .{ .ptr = self, .vtable = &vtable };
    }

    /// Stage `bytes` so the next `Connection.pumpOne` reads them.
    pub fn pushInbound(self: *BufferTransport, bytes: []const u8) McpError!void {
        const owned = self.allocator.dupe(u8, bytes) catch return error.OutOfMemory;
        self.inbound.append(self.allocator, owned) catch {
            self.allocator.free(owned);
            return error.OutOfMemory;
        };
    }

    /// Concatenate every outbound frame the connection wrote, separated by
    /// newlines, and clear the buffer. Caller owns the returned slice.
    pub fn takeOutbound(self: *BufferTransport, allocator: std.mem.Allocator) ![]u8 {
        var total: usize = 0;
        for (self.outbound.items) |b| total += b.len + 1; // +1 for '\n'
        if (total == 0) return allocator.alloc(u8, 0);
        const out = try allocator.alloc(u8, total);
        var pos: usize = 0;
        for (self.outbound.items) |b| {
            @memcpy(out[pos .. pos + b.len], b);
            pos += b.len;
            out[pos] = '\n';
            pos += 1;
        }
        for (self.outbound.items) |b| self.allocator.free(b);
        self.outbound.clearRetainingCapacity();
        return out;
    }

    pub fn outboundCount(self: *const BufferTransport) usize {
        return self.outbound.items.len;
    }

    /// Transfer ownership of every queued outbound frame to the caller,
    /// reusing each slice in place. The returned items are individually
    /// allocated by the buffer transport's allocator; caller frees with
    /// the same allocator. After this call the buffer is empty.
    pub fn drainOutbound(self: *BufferTransport) ![][]u8 {
        const items = try self.outbound.toOwnedSlice(self.allocator);
        return items;
    }

    const vtable = Transport.VTable{
        .write_frame = vtableWrite,
        .read_frame = vtableRead,
        .close = vtableClose,
    };

    fn vtableWrite(ctx: *anyopaque, frame: TransportFrame) McpError!void {
        const self: *BufferTransport = @ptrCast(@alignCast(ctx));
        const owned = self.allocator.dupe(u8, frame.bytes) catch return error.OutOfMemory;
        self.outbound.append(self.allocator, owned) catch {
            self.allocator.free(owned);
            return error.OutOfMemory;
        };
    }

    fn vtableRead(ctx: *anyopaque, allocator: std.mem.Allocator) McpError![]u8 {
        const self: *BufferTransport = @ptrCast(@alignCast(ctx));
        if (self.inbound.items.len == 0) return error.TransportClosed;
        const frame = self.inbound.orderedRemove(0);
        defer self.allocator.free(frame);
        return allocator.dupe(u8, frame) catch error.OutOfMemory;
    }

    fn vtableClose(ctx: *anyopaque) void {
        const self: *BufferTransport = @ptrCast(@alignCast(ctx));
        self.closed = true;
    }
};

const testing = std.testing;

test "BufferTransport round-trips inbound and outbound frames" {
    var bt = BufferTransport.init(testing.allocator);
    defer bt.deinit();

    try bt.pushInbound("hi");
    const t = bt.transport();
    const got = try t.readFrame(testing.allocator);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("hi", got);

    try t.writeFrame(.{ .bytes = "ack" });
    const out = try bt.takeOutbound(testing.allocator);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("ack\n", out);
}

test "readFrame on empty inbound reports TransportClosed" {
    var bt = BufferTransport.init(testing.allocator);
    defer bt.deinit();
    const t = bt.transport();
    try testing.expectError(error.TransportClosed, t.readFrame(testing.allocator));
}
