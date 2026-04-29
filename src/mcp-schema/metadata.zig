//! Cross-cutting metadata bolted onto descriptors:
//!
//!   * `Annotations`     — audience / priority / lastModified hints,
//!                          attachable to content blocks and resources.
//!   * `Icon` / `IconTheme` — visual identity for tools, prompts, etc.
//!   * `ToolAnnotations` — read-only / destructive / idempotent / open-world
//!                          hints for tool catalog UIs.
//!   * `ToolExecution`   — task-support mode (forbidden / optional / required).
//!   * `Meta`            — extension JSON object reserved under the `_meta`
//!                          key on requests, results, and notifications
//!                          (SEP-1319). Wire shape is opaque so we just
//!                          carry a `RawValue`.
//!
//! Field names match the wire format directly (camelCase). Everything is
//! optional so existing types can adopt these fields without breaking
//! compatibility with the simpler descriptors we shipped earlier.

const std = @import("std");
const RawValue = @import("serde_util.zig").RawValue;
const Role = @import("prompt.zig").Role;

pub const Annotations = struct {
    audience: ?[]const Role = null,
    priority: ?f64 = null,
    lastModified: ?[]const u8 = null,
};

pub const IconTheme = enum {
    light,
    dark,

    pub fn jsonStringify(self: IconTheme, jw: anytype) !void {
        try jw.write(@tagName(self));
    }

    pub fn jsonParseFromValue(
        allocator: std.mem.Allocator,
        source: std.json.Value,
        options: std.json.ParseOptions,
    ) !IconTheme {
        _ = allocator;
        _ = options;
        if (source != .string) return error.UnexpectedToken;
        const fields = @typeInfo(IconTheme).@"enum".fields;
        inline for (fields) |f| {
            if (std.mem.eql(u8, f.name, source.string)) return @enumFromInt(f.value);
        }
        return error.UnknownField;
    }

    pub fn jsonParse(
        allocator: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) !IconTheme {
        const v = try std.json.innerParse(std.json.Value, allocator, source, options);
        return jsonParseFromValue(allocator, v, options);
    }
};

pub const Icon = struct {
    src: []const u8,
    mimeType: ?[]const u8 = null,
    sizes: ?[]const []const u8 = null,
    theme: ?IconTheme = null,
};

pub const ToolAnnotations = struct {
    title: ?[]const u8 = null,
    readOnlyHint: ?bool = null,
    destructiveHint: ?bool = null,
    idempotentHint: ?bool = null,
    openWorldHint: ?bool = null,
};

pub const TaskSupport = enum {
    forbidden,
    optional,
    required,

    pub fn jsonStringify(self: TaskSupport, jw: anytype) !void {
        try jw.write(@tagName(self));
    }

    pub fn jsonParseFromValue(
        allocator: std.mem.Allocator,
        source: std.json.Value,
        options: std.json.ParseOptions,
    ) !TaskSupport {
        _ = allocator;
        _ = options;
        if (source != .string) return error.UnexpectedToken;
        const fields = @typeInfo(TaskSupport).@"enum".fields;
        inline for (fields) |f| {
            if (std.mem.eql(u8, f.name, source.string)) return @enumFromInt(f.value);
        }
        return error.UnknownField;
    }

    pub fn jsonParse(
        allocator: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) !TaskSupport {
        const v = try std.json.innerParse(std.json.Value, allocator, source, options);
        return jsonParseFromValue(allocator, v, options);
    }
};

pub const ToolExecution = struct {
    taskSupport: ?TaskSupport = null,
};

/// Protocol-level metadata bag sent under the `_meta` key (SEP-1319).
/// Wire shape is an arbitrary JSON object; we keep it as a thin wrapper
/// over `std.json.Value` so callers can both read individual keys and
/// pass the whole bag through opaquely.
pub const Meta = struct {
    value: std.json.Value,

    /// Lookup a string-valued key. Returns `null` if the key is absent
    /// or its value is not a JSON string.
    pub fn getString(self: Meta, key: []const u8) ?[]const u8 {
        if (self.value != .object) return null;
        const v = self.value.object.get(key) orelse return null;
        return switch (v) {
            .string => |s| s,
            else => null,
        };
    }

    /// Lookup an integer-valued key.
    pub fn getInt(self: Meta, key: []const u8) ?i64 {
        if (self.value != .object) return null;
        const v = self.value.object.get(key) orelse return null;
        return switch (v) {
            .integer => |i| i,
            else => null,
        };
    }

    /// True if the underlying object has `key`.
    pub fn has(self: Meta, key: []const u8) bool {
        if (self.value != .object) return false;
        return self.value.object.contains(key);
    }

    pub fn jsonStringify(self: Meta, jw: anytype) !void {
        try jw.write(self.value);
    }

    pub fn jsonParse(
        allocator: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) !Meta {
        const v = try std.json.innerParse(std.json.Value, allocator, source, options);
        return .{ .value = v };
    }

    pub fn jsonParseFromValue(
        allocator: std.mem.Allocator,
        source: std.json.Value,
        options: std.json.ParseOptions,
    ) !Meta {
        _ = allocator;
        _ = options;
        return .{ .value = source };
    }
};

test "Annotations round-trips" {
    const src =
        \\{"audience":["assistant"],"priority":0.7}
    ;
    const parsed = try std.json.parseFromSlice(Annotations, std.testing.allocator, src, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 1), parsed.value.audience.?.len);
    try std.testing.expectEqual(Role.assistant, parsed.value.audience.?[0]);
}

test "Icon serializes only present fields" {
    const i: Icon = .{ .src = "https://x", .theme = .dark };
    const out = try std.json.Stringify.valueAlloc(std.testing.allocator, i, .{ .emit_null_optional_fields = false });
    defer std.testing.allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "https://x") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "dark") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "sizes") == null);
}

test "ToolAnnotations omits absent hints" {
    const a: ToolAnnotations = .{ .readOnlyHint = true };
    const out = try std.json.Stringify.valueAlloc(std.testing.allocator, a, .{ .emit_null_optional_fields = false });
    defer std.testing.allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "readOnlyHint") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "destructiveHint") == null);
}

test "TaskSupport round-trips" {
    const out = try std.json.Stringify.valueAlloc(std.testing.allocator, TaskSupport.required, .{});
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("\"required\"", out);
}

test "Meta accessors read string and integer fields" {
    const src =
        \\{"trace_id":"abc","attempt":3}
    ;
    const parsed = try std.json.parseFromSlice(Meta, std.testing.allocator, src, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("abc", parsed.value.getString("trace_id").?);
    try std.testing.expectEqual(@as(i64, 3), parsed.value.getInt("attempt").?);
    try std.testing.expect(parsed.value.has("trace_id"));
    try std.testing.expect(!parsed.value.has("nope"));
    try std.testing.expect(parsed.value.getString("attempt") == null); // wrong type
}

test "Meta round-trips an opaque payload" {
    const src =
        \\{"a":1,"b":[1,2],"c":{"d":"e"}}
    ;
    const parsed = try std.json.parseFromSlice(Meta, std.testing.allocator, src, .{});
    defer parsed.deinit();
    const out = try std.json.Stringify.valueAlloc(std.testing.allocator, parsed.value, .{});
    defer std.testing.allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"a\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"d\":\"e\"") != null);
}
