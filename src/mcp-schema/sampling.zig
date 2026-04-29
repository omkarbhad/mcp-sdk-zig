//! `sampling/createMessage` request + response, plus the supporting model
//! preference and message types.
//!
//! `SamplingMessage.content` is a tagged union with `text`/`image`/`audio`
//! variants. Tool-use / tool-result content (SEP-1577) lives in `RawValue`
//! for now — the wire shape is stable but the Zig surface only carries
//! what cookbook examples need.

const std = @import("std");
const RawValue = @import("serde_util.zig").RawValue;
const ContentBlock = @import("content.zig").ContentBlock;
const Role = @import("prompt.zig").Role;

pub const method_create_message: []const u8 = "sampling/createMessage";

pub const SamplingMessage = struct {
    role: Role,
    content: ContentBlock,
};

pub const ContextInclusion = enum {
    none,
    thisServer,
    allServers,

    pub fn jsonStringify(self: ContextInclusion, jw: anytype) !void {
        try jw.write(@tagName(self));
    }

    pub fn jsonParseFromValue(
        allocator: std.mem.Allocator,
        source: std.json.Value,
        options: std.json.ParseOptions,
    ) !ContextInclusion {
        _ = allocator;
        _ = options;
        if (source != .string) return error.UnexpectedToken;
        const fields = @typeInfo(ContextInclusion).@"enum".fields;
        inline for (fields) |f| {
            if (std.mem.eql(u8, f.name, source.string)) return @enumFromInt(f.value);
        }
        return error.UnknownField;
    }

    pub fn jsonParse(
        allocator: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) !ContextInclusion {
        const v = try std.json.innerParse(std.json.Value, allocator, source, options);
        return jsonParseFromValue(allocator, v, options);
    }
};

pub const ModelHint = struct {
    name: ?[]const u8 = null,
};

pub const ModelPreferences = struct {
    hints: ?[]const ModelHint = null,
    costPriority: ?f64 = null,
    speedPriority: ?f64 = null,
    intelligencePriority: ?f64 = null,
};

pub const CreateMessageRequestParams = struct {
    messages: []const SamplingMessage,
    maxTokens: u32,
    modelPreferences: ?ModelPreferences = null,
    systemPrompt: ?[]const u8 = null,
    includeContext: ?ContextInclusion = null,
    temperature: ?f64 = null,
    stopSequences: ?[]const []const u8 = null,
    metadata: ?RawValue = null,
};

pub const CreateMessageResult = struct {
    role: Role,
    content: ContentBlock,
    model: []const u8,
    stopReason: ?[]const u8 = null,
};

test "SamplingMessage round-trips with text content" {
    const src =
        \\{"role":"user","content":{"type":"text","text":"hi"}}
    ;
    const parsed = try std.json.parseFromSlice(SamplingMessage, std.testing.allocator, src, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(Role.user, parsed.value.role);
    try std.testing.expect(parsed.value.content == .text);
}

test "ContextInclusion round-trips" {
    const out = try std.json.Stringify.valueAlloc(std.testing.allocator, ContextInclusion.allServers, .{});
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("\"allServers\"", out);

    const parsed = try std.json.parseFromSlice(ContextInclusion, std.testing.allocator, "\"thisServer\"", .{});
    defer parsed.deinit();
    try std.testing.expectEqual(ContextInclusion.thisServer, parsed.value);
}

test "CreateMessageRequestParams omits null fields" {
    const empty: CreateMessageRequestParams = .{ .messages = &.{}, .maxTokens = 100 };
    const out = try std.json.Stringify.valueAlloc(std.testing.allocator, empty, .{ .emit_null_optional_fields = false });
    defer std.testing.allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "modelPreferences") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "100") != null);
}

test "CreateMessageResult parses with stopReason" {
    const src =
        \\{"role":"assistant","content":{"type":"text","text":"hello"},"model":"claude","stopReason":"endTurn"}
    ;
    const parsed = try std.json.parseFromSlice(CreateMessageResult, std.testing.allocator, src, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("claude", parsed.value.model);
    try std.testing.expectEqualStrings("endTurn", parsed.value.stopReason.?);
}
