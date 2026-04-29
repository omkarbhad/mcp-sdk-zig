//! Threaded serve loop.
//!
//! Owns a reader thread that calls `Connection.pumpOne` in a hot loop,
//! plus a writer-side spinlock (`SharedConnection`) so application threads
//! can safely call `sendRequest` / `sendNotification` while the reader
//! thread is mid-pump. Per AUDIT §128 the transport's writer side must
//! never be reached through a borrowed pointer captured in a queued
//! closure; here every writer goes through the same mutex-guarded
//! Connection that the reader uses.
//!
//! Concurrency model:
//!   - One reader thread per `ServeLoop`. It is the sole caller of
//!     `pumpOne` (and therefore the sole reader of the transport).
//!   - Any number of producer threads may call `request` /
//!     `notify` / `sendRaw`. Each acquires `write_mu`, encodes its frame,
//!     hands it to the transport, and releases. Reads and writes interleave
//!     because the transport itself is duplex — read() blocks waiting for
//!     bytes, which doesn't impede write().
//!   - Shutdown: `stop()` flips a flag, then closes the transport so the
//!     blocking read returns; the thread observes the flag, drops out of
//!     the loop, and `stop()` joins it.
//!
//! This is the minimum-viable concurrency that lets a server accept
//! background tool calls without losing send / receive ordering. A real
//! task manager (audit §111) layers on top.

const std = @import("std");
const mcp = @import("mcp");
const schema = @import("mcp-schema");

const McpError = mcp.McpError;
const RawValue = schema.RawValue;
const RequestId = schema.RequestId;

/// Tiny spin-mutex. Sufficient because critical sections are bounded —
/// each `lock` / `unlock` pair brackets exactly one `encodeFrame` +
/// `writeFrame`, both of which are bounded by the frame size.
pub const SpinMutex = struct {
    flag: std.atomic.Value(u32) = .init(0),

    pub fn lock(self: *SpinMutex) void {
        while (self.flag.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    pub fn unlock(self: *SpinMutex) void {
        self.flag.store(0, .release);
    }
};

/// Wraps a `mcp.Connection` so multiple producer threads can issue
/// outbound requests / notifications safely. The reader thread inside
/// `ServeLoop` is the only caller of `pumpOne`; sends from any thread go
/// through `request` / `notify` and acquire the mutex.
///
/// The mutex covers both transport writes AND correlation-map mutations.
/// `sendRequest` calls `correlation.register` (writer) and `pumpOne`
/// concurrently calls `correlation.complete` (writer); both take this
/// mutex, plus any external code that reads via `take` must call `take`
/// here so it serializes against `complete`.
pub const SharedConnection = struct {
    inner: *mcp.Connection,
    mu: SpinMutex = .{},

    pub fn init(inner: *mcp.Connection) SharedConnection {
        return .{ .inner = inner };
    }

    /// Install the spinlock as the connection's `Sync` hook. Call this
    /// once after construction; the connection now serialises its
    /// correlation-map mutations and outbound writes against this mutex.
    /// Any direct readers of `correlation.take` must use `take` here so
    /// they don't race the reader thread's `complete`.
    pub fn attach(self: *SharedConnection) void {
        self.inner.setSync(.{
            .ctx = &self.mu,
            .lock_fn = lockHook,
            .unlock_fn = unlockHook,
        });
    }

    fn lockHook(ctx: *anyopaque) void {
        const m: *SpinMutex = @ptrCast(@alignCast(ctx));
        m.lock();
    }
    fn unlockHook(ctx: *anyopaque) void {
        const m: *SpinMutex = @ptrCast(@alignCast(ctx));
        m.unlock();
    }

    pub fn request(
        self: *SharedConnection,
        method: []const u8,
        params: ?RawValue,
    ) McpError!RequestId {
        return self.inner.sendRequest(method, params);
    }

    pub fn notify(
        self: *SharedConnection,
        method: []const u8,
        params: ?RawValue,
    ) McpError!void {
        return self.inner.sendNotification(method, params);
    }

    /// Thread-safe wrapper around `correlation.take`. Polls without
    /// blocking; callers that want to wait should loop with a yield.
    pub fn take(self: *SharedConnection, id: RequestId) ?mcp.CompletedOutcome {
        self.mu.lock();
        defer self.mu.unlock();
        return self.inner.correlation.take(id);
    }
};

/// Runs the inbound pump on its own thread until the transport closes or
/// `stop` is called. The owning code is responsible for the lifetimes of
/// the connection and any handler state — `ServeLoop` only orchestrates.
pub const ServeLoop = struct {
    allocator: std.mem.Allocator,
    connection: *mcp.Connection,
    thread: ?std.Thread = null,
    /// Set by `stop` to ask the reader to exit at the next iteration.
    stopping: std.atomic.Value(bool) = .init(false),
    /// Latched on the reader thread when the loop exits — non-null iff the
    /// loop terminated with an error other than `TransportClosed`.
    last_error: ?McpError = null,

    pub fn init(
        allocator: std.mem.Allocator,
        connection: *mcp.Connection,
    ) ServeLoop {
        return .{
            .allocator = allocator,
            .connection = connection,
        };
    }

    pub fn start(self: *ServeLoop) !void {
        std.debug.assert(self.thread == null);
        self.thread = try std.Thread.spawn(.{}, runner, .{self});
    }

    /// Signal the reader to exit. Closes the transport so a blocking read
    /// unwinds, then joins the thread. Idempotent.
    pub fn stop(self: *ServeLoop) void {
        return self.stopWithDrain(.{});
    }

    pub const DrainOptions = struct {
        /// Maximum spins to wait for in-flight task-manager jobs to
        /// finish before forcing the reader to exit. 0 means "don't
        /// wait" (legacy behaviour). Audit §41: dropping in-flight
        /// responses on shutdown is a real bug — give handlers a
        /// budget to write their responses out to the wire.
        ///
        /// We measure in spin iterations rather than wall time so this
        /// stays free of `std.Io`. ~5M iterations corresponds to a few
        /// hundred ms on modern hardware, plenty for a typical handler
        /// to finish a write.
        max_spin_iters: u64 = 5_000_000,
    };

    /// Signal the reader to exit, but first wait up to
    /// `opts.max_spin_iters` spins for any in-flight task-manager jobs
    /// to drain. After that the transport is closed and the reader
    /// thread joined. Idempotent.
    pub fn stopWithDrain(self: *ServeLoop, opts: DrainOptions) void {
        if (self.thread == null) return;

        // Phase 1: stop accepting new work + wait for in-flight to drain.
        self.stopping.store(true, .release);
        if (self.connection.tasks) |tm| {
            var spins: u64 = 0;
            while (spins < opts.max_spin_iters and tm.pendingCount() > 0) : (spins += 1) {
                std.atomic.spinLoopHint();
            }
        }

        // Phase 2: close the transport so the blocking read unwinds.
        self.connection.transport.close();
        self.thread.?.join();
        self.thread = null;
    }

    fn runner(self: *ServeLoop) void {
        while (!self.stopping.load(.acquire)) {
            self.connection.pumpOne() catch |err| switch (err) {
                error.TransportClosed => return,
                // Recoverable per-frame errors: keep going. The connection
                // already wrote a JSON-RPC error response back to the peer
                // where it could.
                error.MalformedJson, error.InvalidEnvelope, error.UnknownResponseId => continue,
                else => {
                    self.last_error = err;
                    return;
                },
            };
        }
    }
};

// ---------------------------------------------------------------------------
// Tests — exercise SpinMutex; ServeLoop coverage lives in mcp-test where we
// can build a full peer over a MemoryPipe.
// ---------------------------------------------------------------------------

const testing = std.testing;

test "SpinMutex serializes counter increments across threads" {
    var mu: SpinMutex = .{};
    var counter: u64 = 0;
    const Worker = struct {
        fn run(m: *SpinMutex, c: *u64) void {
            var i: u32 = 0;
            while (i < 10_000) : (i += 1) {
                m.lock();
                c.* += 1;
                m.unlock();
            }
        }
    };
    const t1 = try std.Thread.spawn(.{}, Worker.run, .{ &mu, &counter });
    const t2 = try std.Thread.spawn(.{}, Worker.run, .{ &mu, &counter });
    t1.join();
    t2.join();
    try testing.expectEqual(@as(u64, 20_000), counter);
}
