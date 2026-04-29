//! mcp-async — runtime glue: file-backed transports, event loop, task
//! manager, cancellation. Anything that needs a real `std.Io` lives here so
//! the core `mcp` module stays test-friendly.

const std = @import("std");

pub const mcp = @import("mcp");

pub const file_transport = @import("file_transport.zig");
pub const FileTransport = file_transport.FileTransport;

test {
    std.testing.refAllDecls(@This());
}
