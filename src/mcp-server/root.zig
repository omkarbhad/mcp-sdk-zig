//! mcp-server — high-level server builder, capability registration, tool dispatch.

const std = @import("std");
pub const mcp = @import("mcp");
pub const schema = @import("mcp-schema");
pub const mcp_async = @import("mcp-async");

pub const dispatcher = @import("dispatcher.zig");
pub const Dispatcher = dispatcher.Dispatcher;

pub const server = @import("server.zig");
pub const Server = server.Server;
pub const ServerInfo = server.ServerInfo;
pub const ToolFn = server.ToolFn;

test {
    std.testing.refAllDecls(@This());
}
