//! Server-Sent Events parser.
//!
//! Per WHATWG / W3C the wire format is one event per blank-line-terminated
//! group of lines. Each line is either:
//!
//!   * `field: value`
//!   * `field` (empty value)
//!   * `: comment` (ignored)
//!   * empty (dispatch the current event)
//!
//! Recognised fields: `id`, `event`, `data`, `retry`. Multiple `data:` lines
//! within one event concatenate with `\n`.
//!
//! This parser is byte-streamed: callers feed chunks via `feed`; complete
//! events fall out of `nextEvent`. State carries across feed calls so a
//! chunk can split mid-line or mid-event.

const std = @import("std");

pub const Event = struct {
    /// Owned slice (allocated by the parser's allocator). `null` if the
    /// event had no `id:` line.
    id: ?[]u8 = null,
    /// Owned slice. `null` if the event had no `event:` line — defaults
    /// to `message` per spec.
    event: ?[]u8 = null,
    /// Concatenated `data:` payload, owned by the parser's allocator.
    data: []u8 = &.{},
    /// Server-suggested reconnection delay in milliseconds, if present.
    retry_ms: ?u64 = null,

    pub fn deinit(self: *Event, allocator: std.mem.Allocator) void {
        if (self.id) |s| allocator.free(s);
        if (self.event) |s| allocator.free(s);
        if (self.data.len > 0) allocator.free(self.data);
        self.* = undefined;
    }
};

pub const Parser = struct {
    allocator: std.mem.Allocator,
    /// Bytes received but not yet split into lines.
    buf: std.ArrayListUnmanaged(u8) = .empty,
    /// Lines seen for the in-progress event, joined as the event is built.
    pending_id: ?std.ArrayListUnmanaged(u8) = null,
    pending_event: ?std.ArrayListUnmanaged(u8) = null,
    pending_data: std.ArrayListUnmanaged(u8) = .empty,
    pending_retry: ?u64 = null,
    /// True once we've appended at least one data: line — distinguishes
    /// "empty data" from "no data".
    has_data: bool = false,

    pub fn init(allocator: std.mem.Allocator) Parser {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Parser) void {
        self.buf.deinit(self.allocator);
        if (self.pending_id) |*l| l.deinit(self.allocator);
        if (self.pending_event) |*l| l.deinit(self.allocator);
        self.pending_data.deinit(self.allocator);
    }

    pub fn feed(self: *Parser, chunk: []const u8) !void {
        try self.buf.appendSlice(self.allocator, chunk);
    }

    /// Pull the next complete event out of the buffer, or `null` if more
    /// bytes are needed. Caller owns the returned event and frees with
    /// `event.deinit(allocator)`.
    pub fn nextEvent(self: *Parser) !?Event {
        while (true) {
            const newline = std.mem.indexOfScalar(u8, self.buf.items, '\n') orelse return null;
            // Slice the line out (trim a trailing \r).
            var line = self.buf.items[0..newline];
            if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];

            if (line.len == 0) {
                // Empty line — dispatch.
                self.consume(newline + 1);
                if (self.has_data or self.pending_event != null or self.pending_id != null or self.pending_retry != null) {
                    return try self.flush();
                }
                // No fields seen — keep going.
                continue;
            }

            try self.processLine(line);
            self.consume(newline + 1);
        }
    }

    fn consume(self: *Parser, n: usize) void {
        const rest = self.buf.items.len - n;
        std.mem.copyForwards(u8, self.buf.items[0..rest], self.buf.items[n..]);
        self.buf.shrinkRetainingCapacity(rest);
    }

    fn processLine(self: *Parser, line: []const u8) !void {
        if (line.len > 0 and line[0] == ':') return; // comment
        const colon = std.mem.indexOfScalar(u8, line, ':');
        const field = if (colon) |i| line[0..i] else line;
        const raw_value = if (colon) |i| line[i + 1 ..] else "";
        // Per spec: trim a single leading space from the value.
        const value = if (raw_value.len > 0 and raw_value[0] == ' ') raw_value[1..] else raw_value;

        if (std.mem.eql(u8, field, "id")) {
            try self.replaceLine(&self.pending_id, value);
        } else if (std.mem.eql(u8, field, "event")) {
            try self.replaceLine(&self.pending_event, value);
        } else if (std.mem.eql(u8, field, "data")) {
            if (self.has_data) try self.pending_data.append(self.allocator, '\n');
            try self.pending_data.appendSlice(self.allocator, value);
            self.has_data = true;
        } else if (std.mem.eql(u8, field, "retry")) {
            if (std.fmt.parseInt(u64, value, 10)) |ms| {
                self.pending_retry = ms;
            } else |_| {}
        } else {
            // Unknown field — spec says ignore.
        }
    }

    fn replaceLine(
        self: *Parser,
        target: *?std.ArrayListUnmanaged(u8),
        value: []const u8,
    ) !void {
        if (target.* == null) target.* = .empty;
        target.*.?.clearRetainingCapacity();
        try target.*.?.appendSlice(self.allocator, value);
    }

    fn flush(self: *Parser) !Event {
        var ev: Event = .{ .retry_ms = self.pending_retry };
        if (self.pending_id) |*list| {
            ev.id = try list.toOwnedSlice(self.allocator);
            self.pending_id = null;
        }
        if (self.pending_event) |*list| {
            ev.event = try list.toOwnedSlice(self.allocator);
            self.pending_event = null;
        }
        if (self.has_data) {
            ev.data = try self.pending_data.toOwnedSlice(self.allocator);
        }
        self.pending_retry = null;
        self.has_data = false;
        return ev;
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn expectEvent(p: *Parser, expected_data: []const u8, expected_id: ?[]const u8) !void {
    var ev = (try p.nextEvent()) orelse return error.NoEvent;
    defer ev.deinit(testing.allocator);
    try testing.expectEqualStrings(expected_data, ev.data);
    if (expected_id) |id| {
        try testing.expectEqualStrings(id, ev.id.?);
    } else {
        try testing.expect(ev.id == null);
    }
}

test "parses a single event with id and data" {
    var p = Parser.init(testing.allocator);
    defer p.deinit();
    try p.feed("id: 1\ndata: hello\n\n");
    try expectEvent(&p, "hello", "1");
}

test "concatenates multiple data: lines with newline" {
    var p = Parser.init(testing.allocator);
    defer p.deinit();
    try p.feed("data: line1\ndata: line2\n\n");
    try expectEvent(&p, "line1\nline2", null);
}

test "ignores comment lines" {
    var p = Parser.init(testing.allocator);
    defer p.deinit();
    try p.feed(": ping\n: another\ndata: x\n\n");
    try expectEvent(&p, "x", null);
}

test "handles event split across two feeds" {
    var p = Parser.init(testing.allocator);
    defer p.deinit();
    try p.feed("data: hel");
    try testing.expect((try p.nextEvent()) == null);
    try p.feed("lo\n\n");
    try expectEvent(&p, "hello", null);
}

test "two events back-to-back drain in order" {
    var p = Parser.init(testing.allocator);
    defer p.deinit();
    try p.feed("id: 1\ndata: a\n\nid: 2\ndata: b\n\n");
    try expectEvent(&p, "a", "1");
    try expectEvent(&p, "b", "2");
    try testing.expect((try p.nextEvent()) == null);
}

test "retry field captured" {
    var p = Parser.init(testing.allocator);
    defer p.deinit();
    try p.feed("retry: 5000\ndata: x\n\n");
    var ev = (try p.nextEvent()).?;
    defer ev.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 5000), ev.retry_ms.?);
}

test "CR-LF terminated lines parse identically" {
    var p = Parser.init(testing.allocator);
    defer p.deinit();
    try p.feed("data: x\r\n\r\n");
    try expectEvent(&p, "x", null);
}

test "missing leading space is tolerated" {
    var p = Parser.init(testing.allocator);
    defer p.deinit();
    try p.feed("data:hello\n\n");
    try expectEvent(&p, "hello", null);
}
