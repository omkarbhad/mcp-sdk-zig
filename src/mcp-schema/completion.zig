//! `completion/complete` request + response.
//!
//! `Reference` is a tagged union with the `type` discriminator using the
//! values `"ref/prompt"` or `"ref/resource"` per spec — note the slash in
//! the tag, which is why we hand-write serde rather than using a Zig
//! union(enum) with @tagName.

const std = @import("std");
const RawValue = @import("serde_util.zig").RawValue;

pub const method_complete: []const u8 = "completion/complete";

pub const PromptReference = struct {
    name: []const u8,
    title: ?[]const u8 = null,
};

pub const ResourceReference = struct {
    uri: []const u8,
};

pub const Reference = union(enum) {
    prompt: PromptReference,
    resource: ResourceReference,

    pub fn jsonStringify(self: Reference, jw: anytype) !void {
        try jw.beginObject();
        try jw.objectField("type");
        switch (self) {
            .prompt => |p| {
                try jw.write("ref/prompt");
                try jw.objectField("name");
                try jw.write(p.name);
                if (p.title) |t| {
                    try jw.objectField("title");
                    try jw.write(t);
                }
            },
            .resource => |r| {
                try jw.write("ref/resource");
                try jw.objectField("uri");
                try jw.write(r.uri);
            },
        }
        try jw.endObject();
    }

    pub fn jsonParse(
        allocator: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) !Reference {
        const v = try std.json.innerParse(std.json.Value, allocator, source, options);
        return jsonParseFromValue(allocator, v, options);
    }

    pub fn jsonParseFromValue(
        allocator: std.mem.Allocator,
        source: std.json.Value,
        options: std.json.ParseOptions,
    ) !Reference {
        if (source != .object) return error.UnexpectedToken;
        const obj = source.object;
        const tag_v = obj.get("type") orelse return error.MissingField;
        if (tag_v != .string) return error.UnexpectedToken;

        var sub_opts = options;
        sub_opts.ignore_unknown_fields = true;

        if (std.mem.eql(u8, tag_v.string, "ref/prompt")) {
            return .{ .prompt = try std.json.parseFromValueLeaky(PromptReference, allocator, source, sub_opts) };
        } else if (std.mem.eql(u8, tag_v.string, "ref/resource")) {
            return .{ .resource = try std.json.parseFromValueLeaky(ResourceReference, allocator, source, sub_opts) };
        }
        return error.UnknownField;
    }
};

pub const ArgumentInfo = struct {
    name: []const u8,
    value: []const u8,
};

pub const CompletionContext = struct {
    arguments: ?RawValue = null,
};

pub const CompleteRequestParams = struct {
    ref: Reference,
    argument: ArgumentInfo,
    context: ?CompletionContext = null,
};

pub const CompletionInfo = struct {
    values: []const []const u8,
    total: ?u32 = null,
    hasMore: ?bool = null,
};

pub const CompleteResult = struct {
    completion: CompletionInfo,
};

test "Reference (prompt) round-trips" {
    const r: Reference = .{ .prompt = .{ .name = "greet" } };
    const out = try std.json.Stringify.valueAlloc(std.testing.allocator, r, .{});
    defer std.testing.allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"type\":\"ref/prompt\"") != null);

    const parsed = try std.json.parseFromSlice(Reference, std.testing.allocator, out, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .prompt);
    try std.testing.expectEqualStrings("greet", parsed.value.prompt.name);
}

test "Reference (resource) round-trips" {
    const r: Reference = .{ .resource = .{ .uri = "file:///x" } };
    const out = try std.json.Stringify.valueAlloc(std.testing.allocator, r, .{});
    defer std.testing.allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "ref/resource") != null);
}

test "Reference rejects unknown tag" {
    const src =
        \\{"type":"ref/other","name":"x"}
    ;
    try std.testing.expectError(error.UnknownField, std.json.parseFromSlice(Reference, std.testing.allocator, src, .{}));
}

test "CompleteRequestParams parses with argument and reference" {
    const src =
        \\{"ref":{"type":"ref/prompt","name":"greet"},"argument":{"name":"who","value":"wo"}}
    ;
    const parsed = try std.json.parseFromSlice(CompleteRequestParams, std.testing.allocator, src, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("who", parsed.value.argument.name);
    try std.testing.expect(parsed.value.ref == .prompt);
}

test "CompletionInfo round-trips" {
    const arr = [_][]const u8{ "world", "wonder" };
    const info: CompletionInfo = .{ .values = &arr, .hasMore = false };
    const out = try std.json.Stringify.valueAlloc(std.testing.allocator, info, .{ .emit_null_optional_fields = false });
    defer std.testing.allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "world") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "total") == null);
}
