//! Wire-format conformance vectors.
//!
//! These tests pin the JSON shape we expect over the wire for every
//! tricky schema type. They double as living documentation: each `test`
//! is one case from the MCP spec the implementation MUST handle.
//!
//! When the spec evolves, update the vector and assert against the new
//! shape — failing tests catch silent serializer drift.

const std = @import("std");
const schema = @import("mcp-schema");

const testing = std.testing;

// ---------------------------------------------------------------------------
// JSON-RPC envelopes
// ---------------------------------------------------------------------------

test "vector: request envelope with integer id and params" {
    const wire =
        \\{"jsonrpc":"2.0","id":42,"method":"tools/call","params":{"name":"add","arguments":{"a":1,"b":2}}}
    ;
    const parsed = try std.json.parseFromSlice(schema.Request, testing.allocator, wire, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("2.0", parsed.value.jsonrpc);
    try testing.expectEqual(@as(i64, 42), parsed.value.id.integer);
    try testing.expectEqualStrings("tools/call", parsed.value.method);
    try testing.expect(parsed.value.params != null);
}

test "vector: request envelope with string id" {
    const wire =
        \\{"jsonrpc":"2.0","id":"abc-123","method":"ping"}
    ;
    const parsed = try std.json.parseFromSlice(schema.Request, testing.allocator, wire, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("abc-123", parsed.value.id.string);
}

test "vector: notification envelope (no id)" {
    const wire =
        \\{"jsonrpc":"2.0","method":"notifications/initialized"}
    ;
    const parsed = try std.json.parseFromSlice(schema.Notification, testing.allocator, wire, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("notifications/initialized", parsed.value.method);
    try testing.expect(parsed.value.params == null);
}

test "vector: response with result variant" {
    const wire =
        \\{"jsonrpc":"2.0","id":1,"result":{"ok":true}}
    ;
    const parsed = try std.json.parseFromSlice(schema.Response, testing.allocator, wire, .{});
    defer parsed.deinit();
    try testing.expect(parsed.value.payload == .result);
}

test "vector: response with error variant carries code -32601" {
    const wire =
        \\{"jsonrpc":"2.0","id":1,"error":{"code":-32601,"message":"Method not found"}}
    ;
    const parsed = try std.json.parseFromSlice(schema.Response, testing.allocator, wire, .{});
    defer parsed.deinit();
    try testing.expect(parsed.value.payload == .@"error");
    try testing.expectEqual(@as(i32, -32601), parsed.value.payload.@"error".code);
}

test "vector: response cannot carry both result AND error" {
    const wire =
        \\{"jsonrpc":"2.0","id":1,"result":{},"error":{"code":1,"message":"x"}}
    ;
    try testing.expectError(error.UnexpectedToken, std.json.parseFromSlice(schema.Response, testing.allocator, wire, .{}));
}

// ---------------------------------------------------------------------------
// Initialize handshake
// ---------------------------------------------------------------------------

test "vector: initialize request params" {
    const wire =
        \\{"protocolVersion":"2025-11-25","capabilities":{"sampling":{}},"clientInfo":{"name":"x","version":"0.1.0"}}
    ;
    const parsed = try std.json.parseFromSlice(schema.InitializeRequestParams, testing.allocator, wire, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("2025-11-25", parsed.value.protocolVersion.value);
    try testing.expect(parsed.value.capabilities.sampling != null);
}

test "vector: initialize result with instructions" {
    const wire =
        \\{"protocolVersion":"2025-11-25","capabilities":{"tools":{"listChanged":false}},"serverInfo":{"name":"srv","version":"1"},"instructions":"Welcome"}
    ;
    const parsed = try std.json.parseFromSlice(schema.InitializeResult, testing.allocator, wire, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("Welcome", parsed.value.instructions.?);
    try testing.expectEqual(false, parsed.value.capabilities.tools.?.listChanged.?);
}

// ---------------------------------------------------------------------------
// Content blocks (tagged union — the trickiest serde case)
// ---------------------------------------------------------------------------

test "vector: text content block" {
    const wire =
        \\{"type":"text","text":"hello"}
    ;
    const parsed = try std.json.parseFromSlice(schema.ContentBlock, testing.allocator, wire, .{});
    defer parsed.deinit();
    try testing.expect(parsed.value == .text);
    try testing.expectEqualStrings("hello", parsed.value.text.text);
}

test "vector: image content block uses mimeType camelCase" {
    const wire =
        \\{"type":"image","data":"aGVsbG8=","mimeType":"image/png"}
    ;
    const parsed = try std.json.parseFromSlice(schema.ContentBlock, testing.allocator, wire, .{});
    defer parsed.deinit();
    try testing.expect(parsed.value == .image);
    try testing.expectEqualStrings("image/png", parsed.value.image.mimeType);
}

test "vector: unknown content type is rejected (forward-compat fence)" {
    const wire =
        \\{"type":"video","data":"x"}
    ;
    try testing.expectError(error.UnknownField, std.json.parseFromSlice(schema.ContentBlock, testing.allocator, wire, .{}));
}

// ---------------------------------------------------------------------------
// Tool catalog + invocation
// ---------------------------------------------------------------------------

test "vector: tool descriptor with required input schema" {
    const wire =
        \\{"name":"echo","description":"Echo back","inputSchema":{"type":"object","properties":{"text":{"type":"string"}},"required":["text"]}}
    ;
    const parsed = try std.json.parseFromSlice(schema.Tool, testing.allocator, wire, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("echo", parsed.value.name);
}

test "vector: callTool result with text content and explicit isError=false" {
    const wire =
        \\{"content":[{"type":"text","text":"ok"}],"isError":false}
    ;
    const parsed = try std.json.parseFromSlice(schema.CallToolResult, testing.allocator, wire, .{});
    defer parsed.deinit();
    try testing.expectEqual(false, parsed.value.isError.?);
    try testing.expectEqual(@as(usize, 1), parsed.value.content.len);
}

test "vector: paginated listTools with nextCursor" {
    const wire =
        \\{"tools":[],"nextCursor":"page-2"}
    ;
    const parsed = try std.json.parseFromSlice(schema.ListToolsResult, testing.allocator, wire, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("page-2", parsed.value.nextCursor.?);
}

// ---------------------------------------------------------------------------
// Resources — tagged-but-untagged ResourceContents
// ---------------------------------------------------------------------------

test "vector: text resource contents" {
    const wire =
        \\{"uri":"file:///x","text":"hi","mimeType":"text/plain"}
    ;
    const parsed = try std.json.parseFromSlice(schema.ResourceContents, testing.allocator, wire, .{});
    defer parsed.deinit();
    try testing.expect(parsed.value == .text);
    try testing.expectEqualStrings("hi", parsed.value.text.text);
}

test "vector: blob resource contents" {
    const wire =
        \\{"uri":"file:///x","blob":"aGVsbG8="}
    ;
    const parsed = try std.json.parseFromSlice(schema.ResourceContents, testing.allocator, wire, .{});
    defer parsed.deinit();
    try testing.expect(parsed.value == .blob);
}

test "vector: ResourceContents with both text and blob is rejected" {
    const wire =
        \\{"uri":"file:///x","text":"a","blob":"b"}
    ;
    try testing.expectError(error.UnexpectedToken, std.json.parseFromSlice(schema.ResourceContents, testing.allocator, wire, .{}));
}

// ---------------------------------------------------------------------------
// Notifications
// ---------------------------------------------------------------------------

test "vector: cancelled notification with reason" {
    const wire =
        \\{"requestId":42,"reason":"user aborted"}
    ;
    const parsed = try std.json.parseFromSlice(schema.CancelledNotificationParams, testing.allocator, wire, .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(i64, 42), parsed.value.requestId.integer);
    try testing.expectEqualStrings("user aborted", parsed.value.reason.?);
}

test "vector: progress notification with total" {
    const wire =
        \\{"progressToken":1,"progress":0.5,"total":1,"message":"halfway"}
    ;
    const parsed = try std.json.parseFromSlice(schema.ProgressNotificationParams, testing.allocator, wire, .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(f64, 0.5), parsed.value.progress);
    try testing.expectEqualStrings("halfway", parsed.value.message.?);
}

test "vector: logging notification rejects unknown level" {
    const wire =
        \\{"level":"verbose","data":"x"}
    ;
    try testing.expectError(error.UnknownField, std.json.parseFromSlice(schema.LoggingMessageNotificationParams, testing.allocator, wire, .{}));
}

// ---------------------------------------------------------------------------
// Completion — Reference uses ref/prompt and ref/resource discriminators
// ---------------------------------------------------------------------------

test "vector: completion reference (prompt)" {
    const wire =
        \\{"type":"ref/prompt","name":"summarize"}
    ;
    const parsed = try std.json.parseFromSlice(schema.Reference, testing.allocator, wire, .{});
    defer parsed.deinit();
    try testing.expect(parsed.value == .prompt);
    try testing.expectEqualStrings("summarize", parsed.value.prompt.name);
}

test "vector: completion reference (resource)" {
    const wire =
        \\{"type":"ref/resource","uri":"file:///doc.md"}
    ;
    const parsed = try std.json.parseFromSlice(schema.Reference, testing.allocator, wire, .{});
    defer parsed.deinit();
    try testing.expect(parsed.value == .resource);
    try testing.expectEqualStrings("file:///doc.md", parsed.value.resource.uri);
}
