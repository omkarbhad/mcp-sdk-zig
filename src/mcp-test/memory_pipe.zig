//! Single-threaded in-memory bidirectional pipe used as a Transport in tests.
//!
//! Two endpoints share two FIFO queues (a→b, b→a). Reads on an empty queue
//! return `error.TransportClosed` — tests are expected to drive both ends
//! manually, alternating writes and `pumpOne` calls. This is intentional:
//! Phase 4 introduces real concurrency; the test fixture stays simple so
//! protocol tests stay deterministic.

const std = @import("std");
const mcp = @import("mcp");
const McpError = mcp.McpError;
const Transport = mcp.Transport;
const TransportFrame = mcp.TransportFrame;

const Queue = std.ArrayListUnmanaged([]u8);

pub const MemoryPipe = struct {
    allocator: std.mem.Allocator,
    a_to_b: Queue = .empty,
    b_to_a: Queue = .empty,
    closed_a: bool = false,
    closed_b: bool = false,

    pub fn init(allocator: std.mem.Allocator) MemoryPipe {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *MemoryPipe) void {
        self.drain(&self.a_to_b);
        self.drain(&self.b_to_a);
    }

    fn drain(self: *MemoryPipe, q: *Queue) void {
        for (q.items) |frame| self.allocator.free(frame);
        q.deinit(self.allocator);
    }

    pub fn endA(self: *MemoryPipe) Endpoint {
        return .{ .pipe = self, .write_q = &self.a_to_b, .read_q = &self.b_to_a, .is_a = true };
    }

    pub fn endB(self: *MemoryPipe) Endpoint {
        return .{ .pipe = self, .write_q = &self.b_to_a, .read_q = &self.a_to_b, .is_a = false };
    }

    pub const Endpoint = struct {
        pipe: *MemoryPipe,
        write_q: *Queue,
        read_q: *Queue,
        is_a: bool,

        pub fn transport(self: *Endpoint) Transport {
            return .{ .ptr = self, .vtable = &endpoint_vtable };
        }

        fn isWriteClosed(self: *const Endpoint) bool {
            // A's writes go a→b; that channel is closed if A closed.
            return if (self.is_a) self.pipe.closed_a else self.pipe.closed_b;
        }

        fn isReadClosed(self: *const Endpoint) bool {
            return if (self.is_a) self.pipe.closed_b else self.pipe.closed_a;
        }
    };

    const endpoint_vtable = Transport.VTable{
        .write_frame = endpointWrite,
        .read_frame = endpointRead,
        .close = endpointClose,
    };

    fn endpointWrite(ctx: *anyopaque, frame: TransportFrame) McpError!void {
        const self: *Endpoint = @alignCast(@ptrCast(ctx));
        if (self.isWriteClosed()) return error.TransportClosed;
        const owned = self.pipe.allocator.dupe(u8, frame.bytes) catch return error.OutOfMemory;
        self.write_q.append(self.pipe.allocator, owned) catch {
            self.pipe.allocator.free(owned);
            return error.OutOfMemory;
        };
    }

    fn endpointRead(ctx: *anyopaque, allocator: std.mem.Allocator) McpError![]u8 {
        const self: *Endpoint = @alignCast(@ptrCast(ctx));
        if (self.read_q.items.len == 0) {
            // Empty buffer: closed → EOF; otherwise the test forgot to drive
            // the other end. We surface TransportClosed in both cases since
            // there is no way to block in a single-threaded fixture.
            if (self.isReadClosed()) return error.TransportClosed;
            return error.TransportClosed;
        }
        const frame = self.read_q.orderedRemove(0);
        defer self.pipe.allocator.free(frame);
        return allocator.dupe(u8, frame) catch error.OutOfMemory;
    }

    fn endpointClose(ctx: *anyopaque) void {
        const self: *Endpoint = @alignCast(@ptrCast(ctx));
        if (self.is_a) self.pipe.closed_a = true else self.pipe.closed_b = true;
    }
};

const testing = std.testing;

test "MemoryPipe round-trips a frame" {
    var pipe = MemoryPipe.init(testing.allocator);
    defer pipe.deinit();

    var a = pipe.endA();
    var b = pipe.endB();
    const ta = a.transport();
    const tb = b.transport();

    try ta.writeFrame(.{ .bytes = "hi" });
    const got = try tb.readFrame(testing.allocator);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("hi", got);
}

test "MemoryPipe write after close fails" {
    var pipe = MemoryPipe.init(testing.allocator);
    defer pipe.deinit();
    var a = pipe.endA();
    const ta = a.transport();
    ta.close();
    try testing.expectError(error.TransportClosed, ta.writeFrame(.{ .bytes = "x" }));
}
