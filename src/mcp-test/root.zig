//! mcp-test — test fixtures, mock peers, conformance vectors.

const std = @import("std");
pub const mcp = @import("mcp");
pub const schema = @import("mcp-schema");

test {
    std.testing.refAllDecls(@This());
}
