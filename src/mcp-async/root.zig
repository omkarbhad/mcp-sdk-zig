//! mcp-async — runtime glue: event loop, task manager, cancellation.

const std = @import("std");
pub const mcp = @import("mcp");

test {
    std.testing.refAllDecls(@This());
}
