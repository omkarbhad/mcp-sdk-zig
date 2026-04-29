//! Standard notification payloads.
//!
//! `method` field on the wire is fixed per type. Notifications carry no
//! response — handlers consume them and any error is intentionally not
//! propagated back.

const std = @import("std");
const RawValue = @import("serde_util.zig").RawValue;
const RequestId = @import("rpc.zig").RequestId;

pub const method_initialized: []const u8 = "notifications/initialized";
pub const method_cancelled: []const u8 = "notifications/cancelled";
pub const method_progress: []const u8 = "notifications/progress";
pub const method_resources_list_changed: []const u8 = "notifications/resources/list_changed";
pub const method_resources_updated: []const u8 = "notifications/resources/updated";
pub const method_tools_list_changed: []const u8 = "notifications/tools/list_changed";
pub const method_prompts_list_changed: []const u8 = "notifications/prompts/list_changed";
pub const method_logging_message: []const u8 = "notifications/message";
pub const method_roots_list_changed: []const u8 = "notifications/roots/list_changed";

pub const CancelledNotificationParams = struct {
    requestId: RequestId,
    reason: ?[]const u8 = null,
};

pub const ProgressNotificationParams = struct {
    /// Progress token issued by the requester (string or integer per spec).
    progressToken: RequestId,
    /// Current progress value (relative units).
    progress: f64,
    /// Total work, if known.
    total: ?f64 = null,
    /// Human-readable message.
    message: ?[]const u8 = null,
};

pub const LoggingLevel = enum {
    debug,
    info,
    notice,
    warning,
    @"error",
    critical,
    alert,
    emergency,

    pub fn jsonStringify(self: LoggingLevel, jw: anytype) !void {
        try jw.write(@tagName(self));
    }

    pub fn jsonParseFromValue(
        allocator: std.mem.Allocator,
        source: std.json.Value,
        options: std.json.ParseOptions,
    ) !LoggingLevel {
        _ = allocator;
        _ = options;
        if (source != .string) return error.UnexpectedToken;
        const fields = @typeInfo(LoggingLevel).@"enum".fields;
        inline for (fields) |f| {
            if (std.mem.eql(u8, f.name, source.string)) return @enumFromInt(f.value);
        }
        return error.UnknownField;
    }

    pub fn jsonParse(
        allocator: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) !LoggingLevel {
        const v = try std.json.innerParse(std.json.Value, allocator, source, options);
        return jsonParseFromValue(allocator, v, options);
    }
};

pub const LoggingMessageNotificationParams = struct {
    level: LoggingLevel,
    /// Optional logger name.
    logger: ?[]const u8 = null,
    /// Free-form structured payload (string, object, …).
    data: RawValue,
};

pub const SetLevelRequestParams = struct {
    level: LoggingLevel,
};

pub const method_set_level: []const u8 = "logging/setLevel";

test "CancelledNotificationParams round-trips with integer id" {
    const src =
        \\{"requestId":42,"reason":"timeout"}
    ;
    const parsed = try std.json.parseFromSlice(CancelledNotificationParams, std.testing.allocator, src, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 42), parsed.value.requestId.integer);
    try std.testing.expectEqualStrings("timeout", parsed.value.reason.?);
}

test "ProgressNotificationParams omits null fields" {
    const p: ProgressNotificationParams = .{
        .progressToken = .{ .integer = 1 },
        .progress = 0.5,
    };
    const out = try std.json.Stringify.valueAlloc(std.testing.allocator, p, .{ .emit_null_optional_fields = false });
    defer std.testing.allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "total") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "0.5") != null);
}

test "LoggingLevel round-trips" {
    const out = try std.json.Stringify.valueAlloc(std.testing.allocator, LoggingLevel.warning, .{});
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("\"warning\"", out);

    const parsed = try std.json.parseFromSlice(LoggingLevel, std.testing.allocator, "\"emergency\"", .{});
    defer parsed.deinit();
    try std.testing.expectEqual(LoggingLevel.emergency, parsed.value);
}

test "LoggingLevel rejects unknown" {
    try std.testing.expectError(error.UnknownField, std.json.parseFromSlice(LoggingLevel, std.testing.allocator, "\"nope\"", .{}));
}
