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

pub const version = @import("version.zig");
pub const ProtocolVersion = version.ProtocolVersion;

pub const capabilities = @import("capabilities.zig");
pub const ClientCapabilities = capabilities.ClientCapabilities;
pub const ServerCapabilities = capabilities.ServerCapabilities;

pub const initialize = @import("initialize.zig");
pub const Implementation = initialize.Implementation;
pub const InitializeRequestParams = initialize.InitializeRequestParams;
pub const InitializeResult = initialize.InitializeResult;

test {
    std.testing.refAllDecls(@This());
}
