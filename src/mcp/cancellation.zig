//! Cancellation tokens.
//!
//! A token is a shared atomic flag plus a parent link. Cancelling a parent
//! propagates to every child that holds a reference; children created
//! `derive(parent)` cancel together with the parent the first time
//! `isCancelled` is observed on them.
//!
//! The runtime owns one token tree per peer:
//!
//!   loop_token
//!     └── per_request_token (one per inbound request the handler runs)
//!           └── handler-supplied derived tokens
//!
//! Audit §40 — pervasive cancellation primitive built before the task
//! manager that consumes it. No threading primitives required: tokens are
//! just atomics, callers poll at yield points.

const std = @import("std");

pub const Token = struct {
    cancelled: std.atomic.Value(bool) = .init(false),
    parent: ?*Token = null,

    /// A free-standing token with no parent.
    pub fn init() Token {
        return .{};
    }

    /// Derive a child whose `isCancelled` returns `true` whenever the
    /// parent is cancelled. The caller owns the returned value's storage
    /// (typically stack-allocated alongside one request).
    pub fn derive(parent: *Token) Token {
        return .{ .parent = parent };
    }

    /// Mark this token (and, by virtue of the parent link, every child
    /// that derives from it) as cancelled. Idempotent.
    pub fn cancel(self: *Token) void {
        self.cancelled.store(true, .release);
    }

    /// True if this token or any ancestor has been cancelled.
    pub fn isCancelled(self: *const Token) bool {
        if (self.cancelled.load(.acquire)) return true;
        if (self.parent) |p| return p.isCancelled();
        return false;
    }
};

const testing = std.testing;

test "fresh token is not cancelled" {
    var t = Token.init();
    try testing.expect(!t.isCancelled());
}

test "cancel sets the flag" {
    var t = Token.init();
    t.cancel();
    try testing.expect(t.isCancelled());
}

test "child observes parent cancellation" {
    var parent = Token.init();
    var child = Token.derive(&parent);
    try testing.expect(!child.isCancelled());
    parent.cancel();
    try testing.expect(child.isCancelled());
}

test "child can be cancelled without affecting parent" {
    var parent = Token.init();
    var child = Token.derive(&parent);
    child.cancel();
    try testing.expect(child.isCancelled());
    try testing.expect(!parent.isCancelled());
}

test "deeply nested chain propagates" {
    var root = Token.init();
    var l1 = Token.derive(&root);
    var l2 = Token.derive(&l1);
    var l3 = Token.derive(&l2);
    root.cancel();
    try testing.expect(l3.isCancelled());
}
