//! Per-request task manager.
//!
//! When the I/O thread (the connection's `pumpOne` caller) sees an
//! inbound request, it can either:
//!
//!   1. Run the handler inline (simple, but blocks the reader so a
//!      `notifications/cancelled` for the same id never lands until the
//!      handler returns). This is what `Connection` does by default.
//!   2. Submit the work to a `TaskManager` and return immediately, so
//!      the reader keeps pumping. The worker pool runs the handler,
//!      then writes the response back through the connection (which
//!      uses its `Sync` hook to serialize against other writers).
//!
//! Audit §43 calls for option 2 once a real concurrency story exists.
//! That story is now: `ServeLoop` spawns a reader thread; the
//! `TaskManager` adds a worker pool driven by a thread-safe job queue.
//! Cancellation tokens registered against the request id flip when the
//! cancel notification arrives, even mid-flight, because the reader is
//! free.
//!
//! For the v1 surface we keep the model simple:
//!   * Fixed worker count (default 4).
//!   * Bounded job queue with a spinlock + condition-variable-equivalent
//!     polling — no `std.Io` dependency in core, mirroring the rest of
//!     `mcp/`.
//!   * `submit` is non-blocking when capacity is available; returns
//!     `error.QueueFull` otherwise so the caller can degrade (e.g. run
//!     inline or send a `-32603` server-busy error).

const std = @import("std");

pub const Job = struct {
    /// The function the worker invokes. The closure captures whatever
    /// state the handler needs (request id, params bytes, response
    /// channel, etc.). `ctx` is opaque pointer the runtime passed
    /// through `submit`.
    run: *const fn (ctx: *anyopaque) void,
    ctx: *anyopaque,
};

/// Tiny atomic spinlock — same primitive as `mcp_async.SpinMutex` but
/// duplicated here to keep `mcp/` free of `mcp-async` imports. Critical
/// sections are bounded (queue push / pop), spin is fine.
const SpinMutex = struct {
    flag: std.atomic.Value(u32) = .init(0),

    fn lock(self: *SpinMutex) void {
        while (self.flag.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    fn unlock(self: *SpinMutex) void {
        self.flag.store(0, .release);
    }
};

pub const TaskManagerError = error{
    QueueFull,
    OutOfMemory,
};

pub const Options = struct {
    worker_count: usize = 4,
    queue_capacity: usize = 64,
};

pub const TaskManager = struct {
    allocator: std.mem.Allocator,
    workers: []std.Thread,
    queue: std.ArrayListUnmanaged(Job) = .empty,
    capacity: usize,
    mu: SpinMutex = .{},
    /// Set by `shutdown`; workers exit at the next iteration once the
    /// queue is drained. The drain guarantee is intentional — the audit
    /// flags "shutdown drops in-flight responses" as a real bug.
    stopping: std.atomic.Value(bool) = .init(false),
    /// Number of jobs currently being executed by a worker (i.e. dequeued
    /// but not yet returned). `shutdown` waits until this hits zero
    /// before joining workers.
    in_flight: std.atomic.Value(u32) = .init(0),

    pub fn init(allocator: std.mem.Allocator, opts: Options) !TaskManager {
        const workers = try allocator.alloc(std.Thread, opts.worker_count);
        errdefer allocator.free(workers);

        var tm: TaskManager = .{
            .allocator = allocator,
            .workers = workers,
            .capacity = opts.queue_capacity,
        };
        // Pre-reserve queue capacity so push paths can't OOM the spinlock.
        try tm.queue.ensureTotalCapacity(allocator, opts.queue_capacity);
        return tm;
    }

    /// Spawn the workers. Must be called exactly once after `init`.
    pub fn start(self: *TaskManager) !void {
        for (self.workers, 0..) |*w, i| {
            _ = i;
            w.* = try std.Thread.spawn(.{}, workerLoop, .{self});
        }
    }

    /// Drain remaining jobs, signal stop, and join workers. Idempotent.
    pub fn shutdown(self: *TaskManager) void {
        if (self.stopping.load(.acquire)) return;
        self.stopping.store(true, .release);
        for (self.workers) |w| w.join();
    }

    pub fn deinit(self: *TaskManager) void {
        self.shutdown();
        self.queue.deinit(self.allocator);
        self.allocator.free(self.workers);
    }

    pub fn submit(self: *TaskManager, job: Job) TaskManagerError!void {
        self.mu.lock();
        defer self.mu.unlock();
        if (self.queue.items.len >= self.capacity) return error.QueueFull;
        // We pre-allocated capacity in `init`; appendAssumeCapacity is safe.
        self.queue.appendAssumeCapacity(job);
    }

    /// Snapshot of in-flight + queued work. Used in tests and in
    /// `ServeLoop.stop` to observe drain progress.
    pub fn pendingCount(self: *TaskManager) usize {
        self.mu.lock();
        defer self.mu.unlock();
        return self.queue.items.len + @as(usize, self.in_flight.load(.acquire));
    }

    fn workerLoop(self: *TaskManager) void {
        while (true) {
            const job_opt = self.tryPop();
            if (job_opt) |job| {
                _ = self.in_flight.fetchAdd(1, .acq_rel);
                job.run(job.ctx);
                _ = self.in_flight.fetchSub(1, .acq_rel);
                continue;
            }
            if (self.stopping.load(.acquire)) {
                // Once we observe stop AND the queue is empty AND no
                // worker is mid-job, we can exit. Re-check both under
                // the lock to avoid losing a race with a late submit.
                self.mu.lock();
                const empty = self.queue.items.len == 0;
                self.mu.unlock();
                if (empty and self.in_flight.load(.acquire) == 0) return;
            }
            std.atomic.spinLoopHint();
        }
    }

    fn tryPop(self: *TaskManager) ?Job {
        self.mu.lock();
        defer self.mu.unlock();
        if (self.queue.items.len == 0) return null;
        return self.queue.orderedRemove(0);
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

const Counter = struct {
    value: std.atomic.Value(u32) = .init(0),

    fn job(self: *Counter) Job {
        return .{ .run = run, .ctx = self };
    }

    fn run(ctx: *anyopaque) void {
        const c: *Counter = @ptrCast(@alignCast(ctx));
        _ = c.value.fetchAdd(1, .monotonic);
    }
};

test "submit + run executes the job on a worker" {
    var tm = try TaskManager.init(testing.allocator, .{ .worker_count = 2, .queue_capacity = 8 });
    defer tm.deinit();
    try tm.start();

    var c: Counter = .{};
    try tm.submit(c.job());
    try tm.submit(c.job());
    try tm.submit(c.job());

    while (c.value.load(.acquire) < 3) std.atomic.spinLoopHint();
    try testing.expectEqual(@as(u32, 3), c.value.load(.acquire));
}

test "submit beyond capacity returns error.QueueFull" {
    var tm = try TaskManager.init(testing.allocator, .{ .worker_count = 0, .queue_capacity = 2 });
    defer tm.deinit();
    // Don't start workers — queue stays full.
    var c: Counter = .{};
    try tm.submit(c.job());
    try tm.submit(c.job());
    try testing.expectError(error.QueueFull, tm.submit(c.job()));
}

test "shutdown drains the queue before workers exit" {
    var tm = try TaskManager.init(testing.allocator, .{ .worker_count = 1, .queue_capacity = 16 });
    defer tm.deinit();
    try tm.start();

    var c: Counter = .{};
    var i: u32 = 0;
    while (i < 10) : (i += 1) try tm.submit(c.job());

    tm.shutdown();
    try testing.expectEqual(@as(u32, 10), c.value.load(.acquire));
}
