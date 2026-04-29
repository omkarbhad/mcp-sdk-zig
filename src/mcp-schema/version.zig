//! Protocol version identifiers.
//!
//! Versions are date-stamped strings ("YYYY-MM-DD"). Known versions are
//! exposed as named constants; unknown values still parse so a client can
//! decide whether to negotiate down rather than reject outright.

const std = @import("std");

pub const ProtocolVersion = struct {
    value: []const u8,

    pub const v_2024_11_05 = ProtocolVersion{ .value = "2024-11-05" };
    pub const v_2025_03_26 = ProtocolVersion{ .value = "2025-03-26" };
    pub const v_2025_06_18 = ProtocolVersion{ .value = "2025-06-18" };
    pub const v_2025_11_25 = ProtocolVersion{ .value = "2025-11-25" };

    pub const latest = v_2025_11_25;

    pub const known = [_]ProtocolVersion{
        v_2024_11_05,
        v_2025_03_26,
        v_2025_06_18,
        v_2025_11_25,
    };

    pub fn isKnown(self: ProtocolVersion) bool {
        for (known) |k| {
            if (std.mem.eql(u8, k.value, self.value)) return true;
        }
        return false;
    }

    pub fn eql(a: ProtocolVersion, b: ProtocolVersion) bool {
        return std.mem.eql(u8, a.value, b.value);
    }

    pub fn jsonStringify(self: ProtocolVersion, jw: anytype) !void {
        try jw.write(self.value);
    }

    pub fn jsonParse(
        allocator: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) !ProtocolVersion {
        const token = try source.nextAllocMax(allocator, .alloc_if_needed, options.max_value_len.?);
        switch (token) {
            .string => |s| return .{ .value = try allocator.dupe(u8, s) },
            .allocated_string => |s| return .{ .value = s },
            else => return error.UnexpectedToken,
        }
    }

    pub fn jsonParseFromValue(
        allocator: std.mem.Allocator,
        source: std.json.Value,
        options: std.json.ParseOptions,
    ) !ProtocolVersion {
        _ = options;
        if (source != .string) return error.UnexpectedToken;
        return .{ .value = try allocator.dupe(u8, source.string) };
    }
};

test "latest version is the most recent known" {
    try std.testing.expect(ProtocolVersion.latest.isKnown());
    try std.testing.expectEqualStrings("2025-11-25", ProtocolVersion.latest.value);
}

test "ProtocolVersion round-trips" {
    const out = try std.json.Stringify.valueAlloc(std.testing.allocator, ProtocolVersion.v_2025_06_18, .{});
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("\"2025-06-18\"", out);

    const parsed = try std.json.parseFromSlice(ProtocolVersion, std.testing.allocator, out, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.eql(ProtocolVersion.v_2025_06_18));
}

test "unknown version still parses but is not known" {
    const parsed = try std.json.parseFromSlice(ProtocolVersion, std.testing.allocator, "\"3000-01-01\"", .{});
    defer parsed.deinit();
    try std.testing.expect(!parsed.value.isKnown());
    try std.testing.expectEqualStrings("3000-01-01", parsed.value.value);
}
