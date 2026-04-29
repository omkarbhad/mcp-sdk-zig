//! Resource descriptors and the request/result envelopes for `resources/list`
//! and `resources/read`.
//!
//! `ResourceContents` is a union with two arms — text or blob — distinguished
//! by which payload field is present. We keep the wire shape's "untagged"
//! style (no `type` discriminator) since that matches the spec.

const std = @import("std");
const metadata = @import("metadata.zig");

pub const Resource = struct {
    uri: []const u8,
    name: []const u8,
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    mimeType: ?[]const u8 = null,
    size: ?u64 = null,
    annotations: ?metadata.Annotations = null,
    icons: ?[]const metadata.Icon = null,
};

pub const ResourceTemplate = struct {
    uriTemplate: []const u8,
    name: []const u8,
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    mimeType: ?[]const u8 = null,
    annotations: ?metadata.Annotations = null,
    icons: ?[]const metadata.Icon = null,
};

/// Untagged on the wire: the `text` vs `blob` field decides the variant.
pub const ResourceContents = union(enum) {
    text: TextResourceContents,
    blob: BlobResourceContents,

    pub const TextResourceContents = struct {
        uri: []const u8,
        text: []const u8,
        mimeType: ?[]const u8 = null,
    };

    pub const BlobResourceContents = struct {
        uri: []const u8,
        blob: []const u8,
        mimeType: ?[]const u8 = null,
    };

    pub fn jsonStringify(self: ResourceContents, jw: anytype) !void {
        switch (self) {
            .text => |t| try jw.write(t),
            .blob => |b| try jw.write(b),
        }
    }

    pub fn jsonParse(
        allocator: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) !ResourceContents {
        const v = try std.json.innerParse(std.json.Value, allocator, source, options);
        return jsonParseFromValue(allocator, v, options);
    }

    pub fn jsonParseFromValue(
        allocator: std.mem.Allocator,
        source: std.json.Value,
        options: std.json.ParseOptions,
    ) !ResourceContents {
        if (source != .object) return error.UnexpectedToken;
        const obj = source.object;
        const has_text = obj.get("text") != null;
        const has_blob = obj.get("blob") != null;
        if (has_text == has_blob) return error.UnexpectedToken;

        if (has_text) {
            return .{ .text = try std.json.parseFromValueLeaky(TextResourceContents, allocator, source, options) };
        }
        return .{ .blob = try std.json.parseFromValueLeaky(BlobResourceContents, allocator, source, options) };
    }
};

pub const ListResourcesResult = struct {
    resources: []const Resource,
    nextCursor: ?[]const u8 = null,
};

pub const ReadResourceRequestParams = struct {
    uri: []const u8,
};

pub const ReadResourceResult = struct {
    contents: []const ResourceContents,
};

pub const ListResourceTemplatesResult = struct {
    resourceTemplates: []const ResourceTemplate,
    nextCursor: ?[]const u8 = null,
};

pub const SubscribeRequestParams = struct {
    uri: []const u8,
};

pub const UnsubscribeRequestParams = struct {
    uri: []const u8,
};

pub const ResourceUpdatedNotificationParams = struct {
    uri: []const u8,
};

pub const method_subscribe: []const u8 = "resources/subscribe";
pub const method_unsubscribe: []const u8 = "resources/unsubscribe";
pub const method_templates_list: []const u8 = "resources/templates/list";

test "Resource round-trips" {
    const src =
        \\{"uri":"file:///x","name":"x","mimeType":"text/plain"}
    ;
    const parsed = try std.json.parseFromSlice(Resource, std.testing.allocator, src, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("file:///x", parsed.value.uri);
    try std.testing.expectEqualStrings("text/plain", parsed.value.mimeType.?);
}

test "ResourceContents text variant parses" {
    const src =
        \\{"uri":"file:///a","text":"hello"}
    ;
    const parsed = try std.json.parseFromSlice(ResourceContents, std.testing.allocator, src, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .text);
    try std.testing.expectEqualStrings("hello", parsed.value.text.text);
}

test "ResourceContents blob variant parses" {
    const src =
        \\{"uri":"file:///a","blob":"aGV5","mimeType":"application/octet-stream"}
    ;
    const parsed = try std.json.parseFromSlice(ResourceContents, std.testing.allocator, src, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .blob);
    try std.testing.expectEqualStrings("aGV5", parsed.value.blob.blob);
}

test "ResourceContents rejects ambiguous payload" {
    const src =
        \\{"uri":"file:///a","text":"x","blob":"y"}
    ;
    try std.testing.expectError(error.UnexpectedToken, std.json.parseFromSlice(ResourceContents, std.testing.allocator, src, .{}));
}

test "ReadResourceResult stringifies a single text resource" {
    const tc: ResourceContents.TextResourceContents = .{ .uri = "file:///a", .text = "hi" };
    const arr = [_]ResourceContents{.{ .text = tc }};
    const r: ReadResourceResult = .{ .contents = &arr };
    const out = try std.json.Stringify.valueAlloc(std.testing.allocator, r, .{ .emit_null_optional_fields = false });
    defer std.testing.allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"text\":\"hi\"") != null);
}
