//! Outbound-request → response correlation.
//!
//! When a peer sends a request, it allocates a fresh id and parks a slot in
//! the correlation map. When the matching response arrives, the inbound
//! parser hands a fully-owned arena and `Outcome` to `complete`; the
//! requester later calls `take` and receives both, transferring ownership.
//!
//! The audit (§102) flags that cancelled requests must still surface their
//! response (or a synthetic cancel-ack) — this map enforces that by
//! distinguishing a live consumer from an abandoned slot. Abandoned slots
//! still accept `complete` (the response *was* on the wire) but free the
//! payload immediately.
//!
//! IDs come from a `u64` counter capped at `i64` max, so external peers
//! decoding into signed types stay safe (audit §113).

const std = @import("std");
const schema = @import("mcp-schema");
const McpError = @import("errors.zig").McpError;

pub const RequestId = schema.RequestId;
pub const ResponseError = schema.ResponseError;
pub const RawValue = schema.RawValue;

pub const max_int_id: u64 = std.math.maxInt(i64);

/// Result of a correlated request. The arena that owns its heap memory
/// travels with the outcome — see `CompletedOutcome`.
pub const Outcome = union(enum) {
    result: RawValue,
    err: ResponseError,
};

/// `Outcome` plus the arena that owns any heap memory it points at. The
/// requester calls `deinit` once it's done reading the payload.
pub const CompletedOutcome = struct {
    arena: std.heap.ArenaAllocator,
    outcome: Outcome,

    pub fn deinit(self: *CompletedOutcome) void {
        self.arena.deinit();
    }
};

const Slot = struct {
    arena: ?std.heap.ArenaAllocator = null,
    outcome: ?Outcome = null,
    abandoned: bool = false,
};

pub const CorrelationMap = struct {
    allocator: std.mem.Allocator,
    next_id: u64 = 1,
    slots: std.AutoHashMapUnmanaged(u64, Slot) = .empty,

    pub fn init(allocator: std.mem.Allocator) CorrelationMap {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *CorrelationMap) void {
        var it = self.slots.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.arena) |*a| a.deinit();
        }
        self.slots.deinit(self.allocator);
    }

    pub fn register(self: *CorrelationMap) McpError!RequestId {
        if (self.next_id > max_int_id) return error.OutOfMemory;
        const id = self.next_id;
        self.next_id += 1;
        try self.slots.put(self.allocator, id, .{});
        return .{ .integer = @intCast(id) };
    }

    pub fn abandon(self: *CorrelationMap, id: RequestId) void {
        const key = idToKey(id) orelse return;
        const slot = self.slots.getPtr(key) orelse return;
        slot.abandoned = true;
    }

    /// Hand a parsed response (and the arena that owns it) to the slot for
    /// `id`. Returns `true` if the slot was abandoned — caller's arena is
    /// freed immediately and the slot is removed. Returns `false` when a
    /// consumer is still waiting; ownership of `arena` transfers into the
    /// slot.
    pub fn complete(
        self: *CorrelationMap,
        id: RequestId,
        arena: std.heap.ArenaAllocator,
        outcome: Outcome,
    ) McpError!bool {
        const key = idToKey(id) orelse {
            var owned = arena;
            owned.deinit();
            return error.UnknownResponseId;
        };
        const slot = self.slots.getPtr(key) orelse {
            var owned = arena;
            owned.deinit();
            return error.UnknownResponseId;
        };
        if (slot.outcome != null) {
            var owned = arena;
            owned.deinit();
            return error.UnknownResponseId;
        }
        if (slot.abandoned) {
            var owned = arena;
            owned.deinit();
            _ = self.slots.remove(key);
            return true;
        }
        slot.arena = arena;
        slot.outcome = outcome;
        return false;
    }

    /// Retrieve the response. Caller owns the returned `CompletedOutcome` and
    /// must call `deinit` on it.
    pub fn take(self: *CorrelationMap, id: RequestId) ?CompletedOutcome {
        const key = idToKey(id) orelse return null;
        const slot = self.slots.getPtr(key) orelse return null;
        const outcome = slot.outcome orelse return null;
        const arena = slot.arena.?;
        _ = self.slots.remove(key);
        return .{ .arena = arena, .outcome = outcome };
    }

    pub fn cancelAll(self: *CorrelationMap) void {
        var it = self.slots.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.arena) |*a| a.deinit();
        }
        self.slots.clearRetainingCapacity();
    }

    pub fn pendingCount(self: *const CorrelationMap) usize {
        return self.slots.count();
    }
};

fn idToKey(id: RequestId) ?u64 {
    return switch (id) {
        .integer => |i| if (i < 0) null else @intCast(i),
        .string => |s| std.fmt.parseInt(u64, s, 10) catch null,
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn freshArena() std.heap.ArenaAllocator {
    return std.heap.ArenaAllocator.init(testing.allocator);
}

test "register hands out monotonically increasing ids" {
    var map = CorrelationMap.init(testing.allocator);
    defer map.deinit();
    const a = try map.register();
    const b = try map.register();
    try testing.expectEqual(@as(i64, 1), a.integer);
    try testing.expectEqual(@as(i64, 2), b.integer);
}

test "complete then take returns the outcome and drops the slot" {
    var map = CorrelationMap.init(testing.allocator);
    defer map.deinit();
    const id = try map.register();

    const dropped = try map.complete(id, freshArena(), .{ .result = .{ .value = .{ .integer = 42 } } });
    try testing.expect(!dropped);

    var got = map.take(id).?;
    defer got.deinit();
    try testing.expect(got.outcome == .result);
    try testing.expectEqual(@as(i64, 42), got.outcome.result.value.integer);
    try testing.expectEqual(@as(usize, 0), map.pendingCount());
}

test "take before complete returns null" {
    var map = CorrelationMap.init(testing.allocator);
    defer map.deinit();
    const id = try map.register();
    try testing.expect(map.take(id) == null);
    try testing.expectEqual(@as(usize, 1), map.pendingCount());
}

test "abandoned slot drops the outcome on complete" {
    var map = CorrelationMap.init(testing.allocator);
    defer map.deinit();
    const id = try map.register();
    map.abandon(id);

    const dropped = try map.complete(id, freshArena(), .{ .result = .{ .value = .null } });
    try testing.expect(dropped);
    try testing.expectEqual(@as(usize, 0), map.pendingCount());
}

test "complete on unknown id is reported, not silently swallowed" {
    var map = CorrelationMap.init(testing.allocator);
    defer map.deinit();
    try testing.expectError(
        error.UnknownResponseId,
        map.complete(.{ .integer = 9999 }, freshArena(), .{ .result = .{ .value = .null } }),
    );
}

test "double-complete on the same id is reported" {
    var map = CorrelationMap.init(testing.allocator);
    defer map.deinit();
    const id = try map.register();
    _ = try map.complete(id, freshArena(), .{ .result = .{ .value = .null } });
    try testing.expectError(
        error.UnknownResponseId,
        map.complete(id, freshArena(), .{ .result = .{ .value = .null } }),
    );
    var taken = map.take(id).?;
    taken.deinit();
}

test "string-shaped numeric id resolves through idToKey" {
    var map = CorrelationMap.init(testing.allocator);
    defer map.deinit();
    const id = try map.register();
    var buf: [32]u8 = undefined;
    const s = try std.fmt.bufPrint(&buf, "{d}", .{id.integer});
    _ = try map.complete(.{ .string = s }, freshArena(), .{ .result = .{ .value = .null } });
    var got = map.take(id).?;
    defer got.deinit();
}

test "negative integer ids do not collide with our key space" {
    var map = CorrelationMap.init(testing.allocator);
    defer map.deinit();
    try testing.expectError(
        error.UnknownResponseId,
        map.complete(.{ .integer = -1 }, freshArena(), .{ .result = .{ .value = .null } }),
    );
}

test "cancelAll wipes pending slots" {
    var map = CorrelationMap.init(testing.allocator);
    defer map.deinit();
    _ = try map.register();
    _ = try map.register();
    try testing.expectEqual(@as(usize, 2), map.pendingCount());
    map.cancelAll();
    try testing.expectEqual(@as(usize, 0), map.pendingCount());
}
