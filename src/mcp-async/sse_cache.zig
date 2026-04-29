//! Per-session SSE event-id replay cache.
//!
//! Each event the server emits over SSE gets a monotonic `event_id`. A
//! reconnecting client sends `Last-Event-ID: <n>` on its `GET` and
//! expects every event after `n` to be replayed.
//!
//! Audit §90: the trap is `saturating_sub` masking the case where the
//! requested id is BELOW the cache front (i.e. the client is too far
//! behind to recover). We surface that as
//! `error.LastEventIdBeforeCacheFront`; the HTTP layer maps it to 404 so
//! the client knows to start a fresh session rather than silently miss
//! events.

const std = @import("std");
const SpinMutex = @import("serve_loop.zig").SpinMutex;

pub const CacheEntry = struct {
    event_id: u64,
    /// Owned by the cache.
    data: []u8,
};

pub const ReplayError = error{
    /// The client's `Last-Event-ID` is older than the oldest entry in
    /// the cache. The client must start a fresh session.
    LastEventIdBeforeCacheFront,
    OutOfMemory,
};

pub const SseCache = struct {
    allocator: std.mem.Allocator,
    /// Fixed-capacity ring buffer.
    entries: std.ArrayListUnmanaged(CacheEntry) = .empty,
    capacity: usize,
    next_id: u64 = 1,
    mu: SpinMutex = .{},
    /// Monotonic generation counter — bumped on every `push`. GET
    /// handlers compare a snapshot against this to detect "anything new
    /// since I last looked" without holding the mutex.
    generation: std.atomic.Value(u64) = .init(0),

    pub fn init(allocator: std.mem.Allocator, capacity: usize) SseCache {
        std.debug.assert(capacity > 0);
        return .{ .allocator = allocator, .capacity = capacity };
    }

    /// Snapshot of the current generation. Pair with `waitForNewer` to
    /// implement a long-poll without taking the mutex on the hot path.
    pub fn snapshot(self: *const SseCache) u64 {
        return self.generation.load(.acquire);
    }

    /// Spin-wait until the cache's generation moves past `since` or
    /// `max_spin_iters` is exhausted. Returns true if new data arrived,
    /// false on timeout.
    pub fn waitForNewer(self: *const SseCache, since: u64, max_spin_iters: u64) bool {
        var spins: u64 = 0;
        while (spins < max_spin_iters) : (spins += 1) {
            if (self.generation.load(.acquire) > since) return true;
            std.atomic.spinLoopHint();
        }
        return false;
    }

    pub fn deinit(self: *SseCache) void {
        for (self.entries.items) |e| self.allocator.free(e.data);
        self.entries.deinit(self.allocator);
    }

    /// Append `data` and return the assigned id. The cache copies
    /// `data` into its own allocator.
    pub fn push(self: *SseCache, data: []const u8) ReplayError!u64 {
        self.mu.lock();
        defer self.mu.unlock();

        const id = self.next_id;
        self.next_id += 1;

        const owned = self.allocator.dupe(u8, data) catch return error.OutOfMemory;
        errdefer self.allocator.free(owned);

        if (self.entries.items.len >= self.capacity) {
            // Drop the oldest. front_event_id implicitly advances.
            const oldest = self.entries.orderedRemove(0);
            self.allocator.free(oldest.data);
        }
        self.entries.append(self.allocator, .{ .event_id = id, .data = owned }) catch
            return error.OutOfMemory;
        _ = self.generation.fetchAdd(1, .release);
        return id;
    }

    /// Return every entry strictly after `last_event_id`. Errors if the
    /// requested id is older than the cache's front entry.
    ///
    /// Caller must `deinit` each returned entry's `data`? No — the slices
    /// returned reference cache-owned memory and remain valid until the
    /// next `push` that evicts. Callers should copy if they need
    /// to release the cache lock between iteration and use.
    pub fn replaySince(
        self: *SseCache,
        last_event_id: u64,
    ) ReplayError![]CacheEntry {
        self.mu.lock();
        defer self.mu.unlock();

        if (self.entries.items.len == 0) {
            // No history. Either the client is fully caught up or we just
            // haven't emitted anything yet — return empty, not an error.
            return &.{};
        }

        const front = self.entries.items[0].event_id;
        // Guard against the saturating-sub trap (audit §90).
        if (last_event_id + 1 < front) return error.LastEventIdBeforeCacheFront;

        // Find the first entry with event_id > last_event_id.
        var start: usize = 0;
        while (start < self.entries.items.len and self.entries.items[start].event_id <= last_event_id) : (start += 1) {}
        const slice = self.entries.items[start..];
        const out = self.allocator.alloc(CacheEntry, slice.len) catch return error.OutOfMemory;
        for (slice, 0..) |e, i| {
            out[i] = .{
                .event_id = e.event_id,
                .data = self.allocator.dupe(u8, e.data) catch {
                    // Free anything we already duped.
                    for (out[0..i]) |prev| self.allocator.free(prev.data);
                    self.allocator.free(out);
                    return error.OutOfMemory;
                },
            };
        }
        return out;
    }

    pub fn freeReplay(self: *SseCache, replay: []CacheEntry) void {
        for (replay) |e| self.allocator.free(e.data);
        self.allocator.free(replay);
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "push assigns monotonic ids starting at 1" {
    var c = SseCache.init(testing.allocator, 8);
    defer c.deinit();
    try testing.expectEqual(@as(u64, 1), try c.push("a"));
    try testing.expectEqual(@as(u64, 2), try c.push("b"));
    try testing.expectEqual(@as(u64, 3), try c.push("c"));
}

test "replaySince returns entries strictly greater than the cursor" {
    var c = SseCache.init(testing.allocator, 8);
    defer c.deinit();
    _ = try c.push("a");
    _ = try c.push("b");
    _ = try c.push("c");

    const r = try c.replaySince(1);
    defer c.freeReplay(r);
    try testing.expectEqual(@as(usize, 2), r.len);
    try testing.expectEqualStrings("b", r[0].data);
    try testing.expectEqualStrings("c", r[1].data);
}

test "replaySince with cursor at head returns empty" {
    var c = SseCache.init(testing.allocator, 8);
    defer c.deinit();
    _ = try c.push("a");
    _ = try c.push("b");
    const r = try c.replaySince(2);
    defer c.freeReplay(r);
    try testing.expectEqual(@as(usize, 0), r.len);
}

test "replaySince errors when cursor is older than front (audit §90)" {
    var c = SseCache.init(testing.allocator, 2);
    defer c.deinit();
    _ = try c.push("a"); // id 1, evicted next push
    _ = try c.push("b"); // id 2
    _ = try c.push("c"); // id 3 — evicts id 1

    // Front is now event id 2. Asking for since=0 means "give me 1, 2, 3"
    // — but we no longer have id 1. That's the failure case the audit
    // calls out.
    try testing.expectError(error.LastEventIdBeforeCacheFront, c.replaySince(0));
}

test "replaySince empty cache is not an error" {
    var c = SseCache.init(testing.allocator, 4);
    defer c.deinit();
    const r = try c.replaySince(0);
    defer c.freeReplay(r);
    try testing.expectEqual(@as(usize, 0), r.len);
}

test "snapshot + waitForNewer detects pushes from another thread" {
    var c = SseCache.init(testing.allocator, 8);
    defer c.deinit();

    const before = c.snapshot();
    try testing.expectEqual(@as(u64, 0), before);

    const Producer = struct {
        fn run(cache: *SseCache) void {
            std.atomic.spinLoopHint();
            _ = cache.push("hi") catch {};
        }
    };
    const t = try std.Thread.spawn(.{}, Producer.run, .{&c});
    const got_new = c.waitForNewer(before, 50_000_000);
    t.join();
    try testing.expect(got_new);
    try testing.expect(c.snapshot() > before);
}

test "waitForNewer returns false on timeout" {
    var c = SseCache.init(testing.allocator, 8);
    defer c.deinit();
    // Tiny budget so the test stays fast.
    try testing.expect(!c.waitForNewer(0, 1_000));
}
