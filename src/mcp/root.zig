//! mcp — core protocol runtime: framing, request correlation, peer abstraction.

const std = @import("std");

pub const schema = @import("mcp-schema");

pub const errors = @import("errors.zig");
pub const McpError = errors.McpError;

pub const framer = @import("framer.zig");
pub const LineDecoder = framer.LineDecoder;
pub const Frame = framer.Frame;
pub const parseFrameJson = framer.parseFrameJson;

pub const correlation = @import("correlation.zig");
pub const CorrelationMap = correlation.CorrelationMap;
pub const Outcome = correlation.Outcome;

pub const transport = @import("transport.zig");
pub const Transport = transport.Transport;
pub const TransportFrame = transport.Frame;
pub const encodeFrame = transport.encodeFrame;

test {
    std.testing.refAllDecls(@This());
}
