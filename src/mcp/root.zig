//! mcp — core protocol runtime: framing, request correlation, peer abstraction.

const std = @import("std");

pub const schema = @import("mcp-schema");

pub const errors = @import("errors.zig");
pub const McpError = errors.McpError;

pub const framer = @import("framer.zig");
pub const LineDecoder = framer.LineDecoder;
pub const Frame = framer.Frame;
pub const parseFrameJson = framer.parseFrameJson;

pub const cancellation = @import("cancellation.zig");
pub const Token = cancellation.Token;

pub const task_manager = @import("task_manager.zig");
pub const TaskManager = task_manager.TaskManager;
pub const TaskManagerOptions = task_manager.Options;
pub const Job = task_manager.Job;

pub const correlation = @import("correlation.zig");
pub const CorrelationMap = correlation.CorrelationMap;
pub const Outcome = correlation.Outcome;
pub const CompletedOutcome = correlation.CompletedOutcome;

pub const transport = @import("transport.zig");
pub const Transport = transport.Transport;
pub const TransportFrame = transport.Frame;
pub const encodeFrame = transport.encodeFrame;

pub const connection = @import("connection.zig");
pub const Connection = connection.Connection;
pub const Handler = connection.Handler;
pub const InboundRequest = connection.InboundRequest;
pub const InboundNotification = connection.InboundNotification;

test {
    std.testing.refAllDecls(@This());
}
