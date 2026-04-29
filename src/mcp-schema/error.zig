//! Protocol-level Error value (a domain type, not a Zig error union).
//!
//! Mirrors the JSON-RPC 2.0 error object plus an optional structured `data`
//! payload. Standard JSON-RPC reserved codes are exposed as constants, along
//! with the protocol's own implementation-defined error space.

const std = @import("std");
const RawValue = @import("serde_util.zig").RawValue;

/// JSON-RPC error code. Negative values in the -32xxx band are reserved.
pub const Code = i32;

// JSON-RPC 2.0 reserved codes.
pub const parse_error: Code = -32700;
pub const invalid_request: Code = -32600;
pub const method_not_found: Code = -32601;
pub const invalid_params: Code = -32602;
pub const internal_error: Code = -32603;

// Implementation-defined server error space (-32000 to -32099). Used for
// protocol-level conditions that don't fit the reserved JSON-RPC codes.
pub const resource_not_found: Code = -32002;

/// Domain-level error value. Distinct from any Zig `error` set because this
/// one is JSON-shaped and crosses the wire.
pub const Error = struct {
    code: Code,
    message: []const u8,
    data: ?RawValue = null,

    pub fn parseError(message: []const u8) Error {
        return .{ .code = parse_error, .message = message };
    }

    pub fn invalidRequest(message: []const u8) Error {
        return .{ .code = invalid_request, .message = message };
    }

    pub fn methodNotFound(method: []const u8) Error {
        _ = method;
        return .{ .code = method_not_found, .message = "Method not found" };
    }

    pub fn invalidParams(message: []const u8) Error {
        return .{ .code = invalid_params, .message = message };
    }

    pub fn internalError(message: []const u8) Error {
        return .{ .code = internal_error, .message = message };
    }
};

test "Error round-trips with data" {
    const src =
        \\{"code":-32602,"message":"bad","data":{"field":"x"}}
    ;
    const parsed = try std.json.parseFromSlice(Error, std.testing.allocator, src, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(invalid_params, parsed.value.code);
    try std.testing.expect(parsed.value.data != null);
}

test "Error stringifies without data when null" {
    const e: Error = .{ .code = method_not_found, .message = "nope" };
    const out = try std.json.Stringify.valueAlloc(std.testing.allocator, e, .{ .emit_null_optional_fields = false });
    defer std.testing.allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "data") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "-32601") != null);
}

test "constructor helpers set canonical codes" {
    try std.testing.expectEqual(parse_error, Error.parseError("x").code);
    try std.testing.expectEqual(invalid_request, Error.invalidRequest("x").code);
    try std.testing.expectEqual(method_not_found, Error.methodNotFound("foo").code);
    try std.testing.expectEqual(invalid_params, Error.invalidParams("x").code);
    try std.testing.expectEqual(internal_error, Error.internalError("x").code);
}
