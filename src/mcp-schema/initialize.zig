//! `initialize` request/result and the peer `Implementation` descriptor.
//!
//! Field names match the wire format (camelCase) directly.

const std = @import("std");
const ProtocolVersion = @import("version.zig").ProtocolVersion;
const caps = @import("capabilities.zig");
const metadata = @import("metadata.zig");

/// Self-description of either peer (name + version, plus optional metadata).
pub const Implementation = struct {
    name: []const u8,
    version: []const u8,
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    websiteUrl: ?[]const u8 = null,
    icons: ?[]const metadata.Icon = null,
};

/// Params of the `initialize` request sent by the client.
pub const InitializeRequestParams = struct {
    protocolVersion: ProtocolVersion,
    capabilities: caps.ClientCapabilities,
    clientInfo: Implementation,
};

/// Result returned by the server in response to `initialize`.
pub const InitializeResult = struct {
    protocolVersion: ProtocolVersion,
    capabilities: caps.ServerCapabilities,
    serverInfo: Implementation,
    instructions: ?[]const u8 = null,
};

test "InitializeRequestParams round-trip" {
    const src =
        \\{"protocolVersion":"2025-06-18","capabilities":{"sampling":{}},"clientInfo":{"name":"x","version":"0.1.0"}}
    ;
    const parsed = try std.json.parseFromSlice(InitializeRequestParams, std.testing.allocator, src, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.protocolVersion.eql(ProtocolVersion.v_2025_06_18));
    try std.testing.expectEqualStrings("x", parsed.value.clientInfo.name);
    try std.testing.expect(parsed.value.capabilities.sampling != null);
}

test "InitializeResult stringifies without instructions when null" {
    const r: InitializeResult = .{
        .protocolVersion = ProtocolVersion.latest,
        .capabilities = .{ .tools = .{ .listChanged = false } },
        .serverInfo = .{ .name = "srv", .version = "0.0.1" },
    };
    const out = try std.json.Stringify.valueAlloc(std.testing.allocator, r, .{ .emit_null_optional_fields = false });
    defer std.testing.allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "instructions") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"serverInfo\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "2025-11-25") != null);
}
