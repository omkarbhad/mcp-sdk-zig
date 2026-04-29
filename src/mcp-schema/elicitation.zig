//! `elicitation/create` request + response.
//!
//! Servers use elicitation to ask the user for structured input mid-tool.
//! `requestedSchema` is a JSON Schema fragment (kept as `RawValue`); the
//! response either accepts and returns matching content, declines, or
//! cancels.

const std = @import("std");
const RawValue = @import("serde_util.zig").RawValue;

pub const method_create_elicitation: []const u8 = "elicitation/create";

pub const ElicitationAction = enum {
    accept,
    decline,
    cancel,

    pub fn jsonStringify(self: ElicitationAction, jw: anytype) !void {
        try jw.write(@tagName(self));
    }

    pub fn jsonParseFromValue(
        allocator: std.mem.Allocator,
        source: std.json.Value,
        options: std.json.ParseOptions,
    ) !ElicitationAction {
        _ = allocator;
        _ = options;
        if (source != .string) return error.UnexpectedToken;
        const fields = @typeInfo(ElicitationAction).@"enum".fields;
        inline for (fields) |f| {
            if (std.mem.eql(u8, f.name, source.string)) return @enumFromInt(f.value);
        }
        return error.UnknownField;
    }

    pub fn jsonParse(
        allocator: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) !ElicitationAction {
        const v = try std.json.innerParse(std.json.Value, allocator, source, options);
        return jsonParseFromValue(allocator, v, options);
    }
};

pub const CreateElicitationRequestParams = struct {
    message: []const u8,
    requestedSchema: RawValue,
};

pub const CreateElicitationResult = struct {
    action: ElicitationAction,
    /// When `action == .accept`, the user's answer matching
    /// `requestedSchema`. Null on decline / cancel.
    content: ?RawValue = null,
};

test "ElicitationAction round-trips" {
    const out = try std.json.Stringify.valueAlloc(std.testing.allocator, ElicitationAction.accept, .{});
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("\"accept\"", out);

    const parsed = try std.json.parseFromSlice(ElicitationAction, std.testing.allocator, "\"cancel\"", .{});
    defer parsed.deinit();
    try std.testing.expectEqual(ElicitationAction.cancel, parsed.value);
}

test "CreateElicitationResult parses accept with content" {
    const src =
        \\{"action":"accept","content":{"answer":"yes"}}
    ;
    const parsed = try std.json.parseFromSlice(CreateElicitationResult, std.testing.allocator, src, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(ElicitationAction.accept, parsed.value.action);
    try std.testing.expect(parsed.value.content != null);
}

test "CreateElicitationResult parses decline with no content" {
    const src =
        \\{"action":"decline"}
    ;
    const parsed = try std.json.parseFromSlice(CreateElicitationResult, std.testing.allocator, src, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(ElicitationAction.decline, parsed.value.action);
    try std.testing.expect(parsed.value.content == null);
}
