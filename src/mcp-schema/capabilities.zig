//! Capability advertisements exchanged during the initialize handshake.
//!
//! All sub-capabilities are optional: absence means "feature not supported".
//! Presence with an empty struct means "supported, no additional flags".
//!
//! Field names match the wire format (camelCase) directly — `std.json` uses
//! struct field names verbatim, no rename layer.

const std = @import("std");
const RawValue = @import("serde_util.zig").RawValue;

/// `roots` capability on the client side: ability to expose filesystem roots
/// to the server.
pub const RootsCapabilities = struct {
    listChanged: ?bool = null,
};

/// Empty marker — server uses presence of the field, no flags yet.
pub const SamplingCapability = struct {};
pub const ElicitationCapability = struct {};

pub const PromptsCapability = struct {
    listChanged: ?bool = null,
};

pub const ResourcesCapability = struct {
    subscribe: ?bool = null,
    listChanged: ?bool = null,
};

pub const ToolsCapability = struct {
    listChanged: ?bool = null,
};

/// Client capabilities advertised in `initialize`.
pub const ClientCapabilities = struct {
    experimental: ?RawValue = null,
    roots: ?RootsCapabilities = null,
    sampling: ?SamplingCapability = null,
    elicitation: ?ElicitationCapability = null,
};

/// Server capabilities returned in the `initialize` result.
pub const ServerCapabilities = struct {
    experimental: ?RawValue = null,
    logging: ?RawValue = null,
    completions: ?RawValue = null,
    prompts: ?PromptsCapability = null,
    resources: ?ResourcesCapability = null,
    tools: ?ToolsCapability = null,
};

test "ServerCapabilities omits null fields" {
    const caps: ServerCapabilities = .{
        .tools = .{ .listChanged = true },
    };
    const out = try std.json.Stringify.valueAlloc(std.testing.allocator, caps, .{ .emit_null_optional_fields = false });
    defer std.testing.allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "tools") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "listChanged") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "prompts") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "experimental") == null);
}

test "ClientCapabilities round-trips with sampling" {
    const src =
        \\{"sampling":{},"roots":{"listChanged":true}}
    ;
    const parsed = try std.json.parseFromSlice(ClientCapabilities, std.testing.allocator, src, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.sampling != null);
    try std.testing.expect(parsed.value.roots != null);
    try std.testing.expect(parsed.value.roots.?.listChanged.? == true);
}
