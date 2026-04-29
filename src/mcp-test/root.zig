//! mcp-test — test fixtures, mock peers, conformance vectors.

const std = @import("std");

pub const mcp = @import("mcp");
pub const schema = @import("mcp-schema");
pub const mcp_server = @import("mcp-server");
pub const mcp_client = @import("mcp-client");

pub const memory_pipe = @import("memory_pipe.zig");
pub const MemoryPipe = memory_pipe.MemoryPipe;

pub const connection_roundtrip = @import("connection_roundtrip.zig");
pub const server_handshake = @import("server_handshake.zig");
pub const client_server = @import("client_server.zig");
pub const resources_prompts = @import("resources_prompts.zig");

test {
    std.testing.refAllDecls(@This());
}
