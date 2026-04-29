//! mcp-client — high-level client builder, typed request methods, subscriptions.

const std = @import("std");
pub const mcp = @import("mcp");
pub const schema = @import("mcp-schema");
pub const mcp_async = @import("mcp-async");

pub const client_mod = @import("client.zig");
pub const Client = client_mod.Client;
pub const PeerError = client_mod.PeerError;
pub const Response = client_mod.Response;
pub const ClientError = client_mod.ClientError;

test {
    std.testing.refAllDecls(@This());
}
