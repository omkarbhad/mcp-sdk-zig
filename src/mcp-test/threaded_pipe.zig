//! Thread-safe blocking variant of MemoryPipe.
//!
//! Two endpoints, two FIFO queues. Writers acquire a spinlock and append;
//! readers poll the head with brief `std.Thread.sleep` backoff until a
//! frame is available or the channel is closed. This isn't pretty but it
//! avoids dragging `std.Io` into the test fixture, and it's enough to
//! exercise concurrent producer/consumer flows over `ServeLoop`.

const std = @import("std");
const mcp = @import("mcp");
const mcp_async = @import("mcp-async");
const McpError = mcp.McpError;
const Transport = mcp.Transport;
const TransportFrame = mcp.TransportFrame;
const SpinMutex = mcp_async.SpinMutex;

const Queue = std.ArrayListUnmanaged([]u8);

pub const ThreadedPipe = struct {
    allocator: std.mem.Allocator,
    a_to_b: Channel,
    b_to_a: Channel,

    const Channel = struct {
        mu: SpinMutex = .{},
        queue: Queue = .empty,
        write_closed: std.atomic.Value(bool) = .init(false),
        read_closed: std.atomic.Value(bool) = .init(false),
        allocator: std.mem.Allocator,

        fn deinit(self: *Channel) void {
            for (self.queue.items) |frame| self.allocator.free(frame);
            self.queue.deinit(self.allocator);
        }

        fn push(self: *Channel, frame: []u8) McpError!void {
            if (self.write_closed.load(.acquire)) {
                self.allocator.free(frame);
                return error.TransportClosed;
            }
            self.mu.lock();
            defer self.mu.unlock();
            self.queue.append(self.allocator, frame) catch {
                self.allocator.free(frame);
                return error.OutOfMemory;
            };
        }

        fn pop(self: *Channel, alloc: std.mem.Allocator) McpError![]u8 {
            // Spin with hint. Real production code would use a condvar;
            // this fixture trades a few CPU cycles for no Io dependency.
            // Test workloads run for milliseconds, so a busy spin is fine.
            while (true) {
                self.mu.lock();
                if (self.queue.items.len > 0) {
                    const frame = self.queue.orderedRemove(0);
                    self.mu.unlock();
                    defer self.allocator.free(frame);
                    return alloc.dupe(u8, frame) catch error.OutOfMemory;
                }
                self.mu.unlock();

                if (self.read_closed.load(.acquire)) return error.TransportClosed;
                std.atomic.spinLoopHint();
            }
        }

        fn closeForWriters(self: *Channel) void {
            self.write_closed.store(true, .release);
        }

        fn closeForReaders(self: *Channel) void {
            self.read_closed.store(true, .release);
        }
    };

    pub fn init(allocator: std.mem.Allocator) ThreadedPipe {
        return .{
            .allocator = allocator,
            .a_to_b = .{ .allocator = allocator },
            .b_to_a = .{ .allocator = allocator },
        };
    }

    pub fn deinit(self: *ThreadedPipe) void {
        self.a_to_b.deinit();
        self.b_to_a.deinit();
    }

    pub fn endA(self: *ThreadedPipe) Endpoint {
        return .{ .pipe = self, .write_q = &self.a_to_b, .read_q = &self.b_to_a, .is_a = true };
    }

    pub fn endB(self: *ThreadedPipe) Endpoint {
        return .{ .pipe = self, .write_q = &self.b_to_a, .read_q = &self.a_to_b, .is_a = false };
    }

    pub const Endpoint = struct {
        pipe: *ThreadedPipe,
        write_q: *Channel,
        read_q: *Channel,
        is_a: bool,

        pub fn transport(self: *Endpoint) Transport {
            return .{ .ptr = self, .vtable = &endpoint_vtable };
        }
    };

    const endpoint_vtable = Transport.VTable{
        .write_frame = endpointWrite,
        .read_frame = endpointRead,
        .close = endpointClose,
    };

    fn endpointWrite(ctx: *anyopaque, frame: TransportFrame) McpError!void {
        const self: *Endpoint = @alignCast(@ptrCast(ctx));
        const owned = self.pipe.allocator.dupe(u8, frame.bytes) catch return error.OutOfMemory;
        return self.write_q.push(owned);
    }

    fn endpointRead(ctx: *anyopaque, allocator: std.mem.Allocator) McpError![]u8 {
        const self: *Endpoint = @alignCast(@ptrCast(ctx));
        return self.read_q.pop(allocator);
    }

    fn endpointClose(ctx: *anyopaque) void {
        const self: *Endpoint = @alignCast(@ptrCast(ctx));
        // Closing this endpoint = no more writes from us; the peer's read
        // side should drain remaining frames then see EOF.
        self.write_q.closeForWriters();
        self.read_q.closeForReaders();
    }
};

const testing = std.testing;

test "ThreadedPipe round-trips between two threads" {
    var pipe = ThreadedPipe.init(testing.allocator);
    defer pipe.deinit();
    var a = pipe.endA();
    var b = pipe.endB();
    const ta = a.transport();
    const tb = b.transport();

    const Producer = struct {
        fn run(t: mcp.Transport) void {
            t.writeFrame(.{ .bytes = "hello" }) catch unreachable;
        }
    };
    const writer_thread = try std.Thread.spawn(.{}, Producer.run, .{ta});

    const got = try tb.readFrame(testing.allocator);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("hello", got);

    writer_thread.join();
}
