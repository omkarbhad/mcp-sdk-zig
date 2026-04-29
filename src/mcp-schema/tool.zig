//! Tool descriptor and the request/result envelopes for `tools/call` and
//! `tools/list`.

const std = @import("std");
const RawValue = @import("serde_util.zig").RawValue;
const ContentBlock = @import("content.zig").ContentBlock;
const metadata = @import("metadata.zig");

/// Static description of a tool the server exposes. `inputSchema` is a raw
/// JSON Schema object — we don't introspect it here. Optional `annotations`
/// and `execution` carry MCP UI hints + task-support mode.
pub const Tool = struct {
    name: []const u8,
    description: ?[]const u8 = null,
    title: ?[]const u8 = null,
    inputSchema: RawValue,
    outputSchema: ?RawValue = null,
    annotations: ?metadata.ToolAnnotations = null,
    execution: ?metadata.ToolExecution = null,
    icons: ?[]const metadata.Icon = null,
};

/// Params of a `tools/call` request.
pub const CallToolRequestParams = struct {
    name: []const u8,
    arguments: ?RawValue = null,
};

/// Result of a `tools/call` invocation.
pub const CallToolResult = struct {
    content: []const ContentBlock = &.{},
    structuredContent: ?RawValue = null,
    isError: ?bool = null,
};

/// Result of a `tools/list` request.
pub const ListToolsResult = struct {
    tools: []const Tool,
    nextCursor: ?[]const u8 = null,
};

/// Params for any paginated list request (`tools/list`, `resources/list`,
/// `prompts/list`).
pub const PaginatedRequestParams = struct {
    cursor: ?[]const u8 = null,
};

test "Tool round-trips with empty input schema" {
    const src =
        \\{"name":"echo","description":"Echo back","inputSchema":{"type":"object"}}
    ;
    const parsed = try std.json.parseFromSlice(Tool, std.testing.allocator, src, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("echo", parsed.value.name);
    try std.testing.expect(parsed.value.outputSchema == null);
}

test "CallToolRequestParams parses without arguments" {
    const src =
        \\{"name":"ping"}
    ;
    const parsed = try std.json.parseFromSlice(CallToolRequestParams, std.testing.allocator, src, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("ping", parsed.value.name);
    try std.testing.expect(parsed.value.arguments == null);
}

test "CallToolResult stringifies content array" {
    const blocks = [_]ContentBlock{.{ .text = .{ .text = "ok" } }};
    const r: CallToolResult = .{ .content = &blocks, .isError = false };
    const out = try std.json.Stringify.valueAlloc(std.testing.allocator, r, .{ .emit_null_optional_fields = false });
    defer std.testing.allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"content\":[{\"type\":\"text\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"isError\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "structuredContent") == null);
}

test "ListToolsResult round-trips with cursor" {
    const src =
        \\{"tools":[],"nextCursor":"abc"}
    ;
    const parsed = try std.json.parseFromSlice(ListToolsResult, std.testing.allocator, src, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 0), parsed.value.tools.len);
    try std.testing.expectEqualStrings("abc", parsed.value.nextCursor.?);
}
