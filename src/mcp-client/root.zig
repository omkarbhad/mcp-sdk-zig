//! mcp-client — high-level client builder, typed request methods, subscriptions.

const std = @import("std");
pub const mcp = @import("mcp");
pub const schema = @import("mcp-schema");
pub const mcp_async = @import("mcp-async");

test {
    std.testing.refAllDecls(@This());
}
