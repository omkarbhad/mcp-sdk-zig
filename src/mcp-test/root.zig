//! mcp-test — test fixtures, mock peers, conformance vectors.

const std = @import("std");

pub const mcp = @import("mcp");
pub const schema = @import("mcp-schema");
pub const mcp_async = @import("mcp-async");
pub const mcp_server = @import("mcp-server");
pub const mcp_client = @import("mcp-client");

pub const memory_pipe = @import("memory_pipe.zig");
pub const MemoryPipe = memory_pipe.MemoryPipe;

pub const threaded_pipe = @import("threaded_pipe.zig");
pub const ThreadedPipe = threaded_pipe.ThreadedPipe;

pub const connection_roundtrip = @import("connection_roundtrip.zig");
pub const server_handshake = @import("server_handshake.zig");
pub const client_server = @import("client_server.zig");
pub const resources_prompts = @import("resources_prompts.zig");
pub const concurrent_serve = @import("concurrent_serve.zig");
pub const cancellation = @import("cancellation.zig");
pub const cancel_in_flight = @import("cancel_in_flight.zig");
pub const progress_logging = @import("progress_logging.zig");
pub const conformance = @import("conformance.zig");

test {
    std.testing.refAllDecls(@This());
}
