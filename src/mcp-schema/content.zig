//! Content blocks returned by tools, prompts, and embedded in messages.
//!
//! Wire shape is a JSON object with a `type` discriminator: "text", "image",
//! "audio", or "resource". Field names on the wire are camelCase.

const std = @import("std");
const RawValue = @import("serde_util.zig").RawValue;

pub const TextContent = struct {
    text: []const u8,
};

pub const ImageContent = struct {
    data: []const u8,
    mimeType: []const u8,
};

pub const AudioContent = struct {
    data: []const u8,
    mimeType: []const u8,
};

/// Embedded resource — payload is whatever the server sent. We keep it as
/// `RawValue` until a higher layer decides what to do with it.
pub const EmbeddedResource = struct {
    resource: RawValue,
};

/// Tagged content block. The variant is selected by the wire-level `type`
/// field; serialization writes that field explicitly.
pub const ContentBlock = union(enum) {
    text: TextContent,
    image: ImageContent,
    audio: AudioContent,
    resource: EmbeddedResource,

    pub fn jsonStringify(self: ContentBlock, jw: anytype) !void {
        try jw.beginObject();
        try jw.objectField("type");
        switch (self) {
            .text => |t| {
                try jw.write("text");
                try jw.objectField("text");
                try jw.write(t.text);
            },
            .image => |i| {
                try jw.write("image");
                try jw.objectField("data");
                try jw.write(i.data);
                try jw.objectField("mimeType");
                try jw.write(i.mimeType);
            },
            .audio => |a| {
                try jw.write("audio");
                try jw.objectField("data");
                try jw.write(a.data);
                try jw.objectField("mimeType");
                try jw.write(a.mimeType);
            },
            .resource => |r| {
                try jw.write("resource");
                try jw.objectField("resource");
                try jw.write(r.resource);
            },
        }
        try jw.endObject();
    }

    pub fn jsonParse(
        allocator: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) !ContentBlock {
        const v = try std.json.innerParse(std.json.Value, allocator, source, options);
        return jsonParseFromValue(allocator, v, options);
    }

    pub fn jsonParseFromValue(
        allocator: std.mem.Allocator,
        source: std.json.Value,
        options: std.json.ParseOptions,
    ) !ContentBlock {
        if (source != .object) return error.UnexpectedToken;
        const obj = source.object;
        const tag_v = obj.get("type") orelse return error.MissingField;
        if (tag_v != .string) return error.UnexpectedToken;
        const tag = tag_v.string;

        if (std.mem.eql(u8, tag, "text")) {
            const text_v = obj.get("text") orelse return error.MissingField;
            if (text_v != .string) return error.UnexpectedToken;
            return .{ .text = .{ .text = try allocator.dupe(u8, text_v.string) } };
        } else if (std.mem.eql(u8, tag, "image")) {
            return .{ .image = try parseMedia(ImageContent, allocator, obj) };
        } else if (std.mem.eql(u8, tag, "audio")) {
            return .{ .audio = try parseMedia(AudioContent, allocator, obj) };
        } else if (std.mem.eql(u8, tag, "resource")) {
            const r_v = obj.get("resource") orelse return error.MissingField;
            _ = options;
            return .{ .resource = .{ .resource = .{ .value = r_v } } };
        }
        return error.UnknownField;
    }

    fn parseMedia(
        comptime T: type,
        allocator: std.mem.Allocator,
        obj: std.json.ObjectMap,
    ) !T {
        const data_v = obj.get("data") orelse return error.MissingField;
        const mime_v = obj.get("mimeType") orelse return error.MissingField;
        if (data_v != .string or mime_v != .string) return error.UnexpectedToken;
        return .{
            .data = try allocator.dupe(u8, data_v.string),
            .mimeType = try allocator.dupe(u8, mime_v.string),
        };
    }
};

test "TextContent block round-trips" {
    const block: ContentBlock = .{ .text = .{ .text = "hi" } };
    const out = try std.json.Stringify.valueAlloc(std.testing.allocator, block, .{});
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("{\"type\":\"text\",\"text\":\"hi\"}", out);

    const parsed = try std.json.parseFromSlice(ContentBlock, std.testing.allocator, out, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .text);
    try std.testing.expectEqualStrings("hi", parsed.value.text.text);
}

test "ImageContent block round-trips" {
    const src =
        \\{"type":"image","data":"aGVsbG8=","mimeType":"image/png"}
    ;
    const parsed = try std.json.parseFromSlice(ContentBlock, std.testing.allocator, src, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .image);
    try std.testing.expectEqualStrings("image/png", parsed.value.image.mimeType);
}

test "Unknown content type rejects" {
    const src =
        \\{"type":"video","data":"x"}
    ;
    try std.testing.expectError(error.UnknownField, std.json.parseFromSlice(ContentBlock, std.testing.allocator, src, .{}));
}

test "Missing discriminator rejects" {
    const src =
        \\{"text":"x"}
    ;
    try std.testing.expectError(error.MissingField, std.json.parseFromSlice(ContentBlock, std.testing.allocator, src, .{}));
}
