//! Prompt descriptors and the envelopes for `prompts/list` and `prompts/get`.

const std = @import("std");
const ContentBlock = @import("content.zig").ContentBlock;
const metadata = @import("metadata.zig");

pub const PromptArgument = struct {
    name: []const u8,
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    required: ?bool = null,
};

pub const Prompt = struct {
    name: []const u8,
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    arguments: ?[]const PromptArgument = null,
    icons: ?[]const metadata.Icon = null,
};

pub const Role = enum {
    user,
    assistant,

    pub fn jsonStringify(self: Role, jw: anytype) !void {
        try jw.write(@tagName(self));
    }

    pub fn jsonParseFromValue(
        allocator: std.mem.Allocator,
        source: std.json.Value,
        options: std.json.ParseOptions,
    ) !Role {
        _ = allocator;
        _ = options;
        if (source != .string) return error.UnexpectedToken;
        if (std.mem.eql(u8, source.string, "user")) return .user;
        if (std.mem.eql(u8, source.string, "assistant")) return .assistant;
        return error.UnknownField;
    }

    pub fn jsonParse(
        allocator: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) !Role {
        const v = try std.json.innerParse(std.json.Value, allocator, source, options);
        return jsonParseFromValue(allocator, v, options);
    }
};

pub const PromptMessage = struct {
    role: Role,
    content: ContentBlock,
};

pub const ListPromptsResult = struct {
    prompts: []const Prompt,
    nextCursor: ?[]const u8 = null,
};

pub const GetPromptRequestParams = struct {
    name: []const u8,
    arguments: ?std.json.Value = null,
};

pub const GetPromptResult = struct {
    messages: []const PromptMessage,
    description: ?[]const u8 = null,
};

test "Role round-trips" {
    const out = try std.json.Stringify.valueAlloc(std.testing.allocator, Role.assistant, .{});
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("\"assistant\"", out);

    const parsed = try std.json.parseFromSlice(Role, std.testing.allocator, "\"user\"", .{});
    defer parsed.deinit();
    try std.testing.expectEqual(Role.user, parsed.value);
}

test "Role rejects unknown" {
    try std.testing.expectError(error.UnknownField, std.json.parseFromSlice(Role, std.testing.allocator, "\"system\"", .{}));
}

test "PromptMessage round-trips" {
    const src =
        \\{"role":"user","content":{"type":"text","text":"hi"}}
    ;
    const parsed = try std.json.parseFromSlice(PromptMessage, std.testing.allocator, src, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(Role.user, parsed.value.role);
    try std.testing.expect(parsed.value.content == .text);
}

test "Prompt with arguments round-trips" {
    const src =
        \\{"name":"summarize","arguments":[{"name":"text","required":true}]}
    ;
    const parsed = try std.json.parseFromSlice(Prompt, std.testing.allocator, src, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("summarize", parsed.value.name);
    try std.testing.expectEqual(@as(usize, 1), parsed.value.arguments.?.len);
    try std.testing.expectEqual(true, parsed.value.arguments.?[0].required.?);
}
