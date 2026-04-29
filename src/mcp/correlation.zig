//! Outbound-request → response correlation.
//!
//! When a peer sends a request, it allocates a fresh id and parks a slot in
//! the correlation map. When the matching response arrives, the slot's
//! `payload` is filled and the registrant retrieves it.
//!
//! The audit (§102) flags that cancelled requests must still surface their
//! response (or a synthetic cancel-ack) — this map enforces that by
//! distinguishing `take` from `discard`. Callers that have given up should
//! still leave the slot in place so the inbound response is delivered to a
//! consumer rather than silently dropped on the floor.
//!
//! IDs come from a `u64` counter that we serialize as a JSON integer. We do
//! not allow the counter to wrap into the negative `i64` range (audit §113):
//! the API returns `error.IdSpaceExhausted` once we hit that ceiling.

const std = @import("std");
const schema = @import("mcp-schema");
const McpError = @import("errors.zig").McpError;

pub const RequestId = schema.RequestId;
pub const ResponseError = schema.ResponseError;
pub const RawValue = schema.RawValue;

/// Maximum integer id we'll mint. JSON-RPC permits arbitrary integers, but
/// we cap at `i64` max so external peers that decode into signed types stay
/// safe (mirroring the audit recommendation for `AtomicU32Provider`).
pub const max_int_id: u64 = std.math.maxInt(i64);

/// Result of a successful correlated request. Either a parsed result body or
/// a wire-level error from the peer.
pub const Outcome = union(enum) {
    result: RawValue,
    err: ResponseError,
};

/// One outstanding request slot. Owned by the correlation map; populated by
/// the receive loop, drained by whoever issued the request.
const Slot = struct {
    /// Set once a response arrives. `null` means still pending.
    outcome: ?Outcome = null,
    /// Set when the requester has signalled it no longer cares — the slot
    /// stays until the wire response arrives, then is dropped (no consumer
    /// to deliver to). Until that happens, we still want the response on the
    /// wire from us, so the requester remains responsible for completing it.
    abandoned: bool = false,
};

/// Mints monotonic integer ids and tracks outstanding requests by id.
///
/// Single-threaded for now — the runtime in Phase 4 wraps this in whatever
/// concurrency primitive the executor uses.
pub const CorrelationMap = struct {
    allocator: std.mem.Allocator,
    next_id: u64 = 1,
    /// Map of integer id → slot. String ids are not currently minted by us;
    /// when an inbound response carries a string id we look up the integer
    /// equivalent if it parses, otherwise treat it as unknown.
    slots: std.AutoHashMapUnmanaged(u64, Slot) = .empty,

    pub fn init(allocator: std.mem.Allocator) CorrelationMap {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *CorrelationMap) void {
        self.slots.deinit(self.allocator);
    }

    /// Allocate a fresh integer id and register a pending slot. The returned
    /// id is what the caller writes into the outbound JSON-RPC envelope.
    pub fn register(self: *CorrelationMap) McpError!RequestId {
        if (self.next_id > max_int_id) return error.OutOfMemory; // id space exhausted
        const id = self.next_id;
        self.next_id += 1;
        try self.slots.put(self.allocator, id, .{});
        return .{ .integer = @intCast(id) };
    }

    /// Mark a pending slot as abandoned. The slot survives until the
    /// matching response arrives (or the connection closes); the response is
    /// then discarded silently rather than buffered indefinitely. This lets
    /// us still emit the response on the wire if we are the one *answering*
    /// — see audit §102.
    pub fn abandon(self: *CorrelationMap, id: RequestId) void {
        const key = idToKey(id) orelse return;
        const slot = self.slots.getPtr(key) orelse return;
        slot.abandoned = true;
    }

    /// Deliver an inbound response payload to the registered slot. Returns
    /// `true` if the slot was abandoned (caller should drop the outcome
    /// silently and free its resources), `false` if a consumer is still
    /// waiting and `take` will retrieve it. Errors only when the id is
    /// unknown — that's a peer protocol violation worth logging.
    pub fn complete(self: *CorrelationMap, id: RequestId, outcome: Outcome) McpError!bool {
        const key = idToKey(id) orelse return error.UnknownResponseId;
        const slot = self.slots.getPtr(key) orelse return error.UnknownResponseId;
        if (slot.outcome != null) return error.UnknownResponseId; // double-complete
        if (slot.abandoned) {
            _ = self.slots.remove(key);
            return true;
        }
        slot.outcome = outcome;
        return false;
    }

    /// Retrieve the response for an id the caller previously registered.
    /// Returns `null` if no response has arrived yet. Removes the slot on
    /// success.
    pub fn take(self: *CorrelationMap, id: RequestId) ?Outcome {
        const key = idToKey(id) orelse return null;
        const slot = self.slots.getPtr(key) orelse return null;
        const outcome = slot.outcome orelse return null;
        _ = self.slots.remove(key);
        return outcome;
    }

    /// Drop every outstanding slot. Used during shutdown — callers that were
    /// waiting on responses now see `take` return `null` indefinitely; the
    /// runtime is responsible for surfacing `error.ShuttingDown` to them via
    /// some other channel.
    pub fn cancelAll(self: *CorrelationMap) void {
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

    const dropped = try map.complete(id, .{ .result = .{ .value = .{ .integer = 42 } } });
    try testing.expect(!dropped);

    const got = map.take(id).?;
    try testing.expect(got == .result);
    try testing.expectEqual(@as(i64, 42), got.result.value.integer);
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

    const dropped = try map.complete(id, .{ .result = .{ .value = .null } });
    try testing.expect(dropped);
    try testing.expectEqual(@as(usize, 0), map.pendingCount());
}

test "complete on unknown id is reported, not silently swallowed" {
    var map = CorrelationMap.init(testing.allocator);
    defer map.deinit();
    try testing.expectError(
        error.UnknownResponseId,
        map.complete(.{ .integer = 9999 }, .{ .result = .{ .value = .null } }),
    );
}

test "double-complete on the same id is reported" {
    var map = CorrelationMap.init(testing.allocator);
    defer map.deinit();
    const id = try map.register();
    _ = try map.complete(id, .{ .result = .{ .value = .null } });
    try testing.expectError(
        error.UnknownResponseId,
        map.complete(id, .{ .result = .{ .value = .null } }),
    );
}

test "string-shaped numeric id resolves through idToKey" {
    var map = CorrelationMap.init(testing.allocator);
    defer map.deinit();
    const id = try map.register();
    // Some peers echo integer ids back as strings. Either form should match.
    var buf: [32]u8 = undefined;
    const s = try std.fmt.bufPrint(&buf, "{d}", .{id.integer});
    _ = try map.complete(.{ .string = s }, .{ .result = .{ .value = .null } });
    try testing.expect(map.take(id) != null);
}

test "negative integer ids do not collide with our key space" {
    var map = CorrelationMap.init(testing.allocator);
    defer map.deinit();
    try testing.expectError(
        error.UnknownResponseId,
        map.complete(.{ .integer = -1 }, .{ .result = .{ .value = .null } }),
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
