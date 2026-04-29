//! mcp-server — high-level server builder, capability registration, tool dispatch.

const std = @import("std");
pub const mcp = @import("mcp");
pub const schema = @import("mcp-schema");
pub const mcp_async = @import("mcp-async");

test {
    std.testing.refAllDecls(@This());
}
