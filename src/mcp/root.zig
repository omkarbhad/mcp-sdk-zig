//! mcp — core protocol runtime: framing, request correlation, peer abstraction.

const std = @import("std");
pub const schema = @import("mcp-schema");

test {
    std.testing.refAllDecls(@This());
}
