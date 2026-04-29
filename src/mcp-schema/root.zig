//! mcp-schema — protocol data types and JSON-RPC envelopes.
//!
//! This module is the single source of truth for the wire format. Higher-
//! level modules (`mcp`, `mcp-server`, `mcp-client`) depend on these types
//! but never define their own envelope shapes.

const std = @import("std");

pub const serde_util = @import("serde_util.zig");
pub const RawValue = serde_util.RawValue;

pub const rpc = @import("rpc.zig");
pub const RequestId = rpc.RequestId;
pub const Request = rpc.Request;
pub const Response = rpc.Response;
pub const ResponseError = rpc.ResponseError;
pub const Notification = rpc.Notification;
pub const JsonRpcMessage = rpc.JsonRpcMessage;
pub const JSONRPC_VERSION = rpc.JSONRPC_VERSION;

pub const @"error" = @import("error.zig");
pub const Error = @"error".Error;
pub const ErrorCode = @"error".Code;

test {
    std.testing.refAllDecls(@This());
}
