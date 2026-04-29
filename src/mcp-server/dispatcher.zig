//! Method-name → typed handler dispatch.
//!
//! Wraps `mcp.Handler` so callers can register per-method handlers with
//! concrete `Params`/`Result` types. The wrapper parses the inbound
//! `RawValue` (or `null`) into the declared `Params` type, invokes the
//! typed handler, and serialises the result back into a `RawValue`.
//!
//! Per AUDIT §59 this replaces rmcp's macro chain — comptime generics fold
//! everything that the proc macros generated.
//!
//! Linear scan over the registry is fine for the per-server method count
//! (initialize, tools/list, tools/call, prompts/list, prompts/get,
//! resources/list, resources/read, ping, plus a handful of notifications).
//! When that grows we'll swap in a `StringHashMap`.

const std = @import("std");
const mcp = @import("mcp");
const schema = @import("mcp-schema");

const RawValue = schema.RawValue;
const ResponseError = schema.ResponseError;
const Outcome = mcp.Outcome;
const McpError = mcp.McpError;

pub const Dispatcher = struct {
    allocator: std.mem.Allocator,
    request_entries: std.ArrayListUnmanaged(RequestEntry) = .empty,
    notification_entries: std.ArrayListUnmanaged(NotificationEntry) = .empty,

    pub const RequestEntry = struct {
        method: []const u8,
        ptr: *anyopaque,
        thunk: *const fn (
            ctx: *anyopaque,
            arena: std.mem.Allocator,
            params: ?RawValue,
        ) Outcome,
    };

    pub const NotificationEntry = struct {
        method: []const u8,
        ptr: *anyopaque,
        thunk: *const fn (
            ctx: *anyopaque,
            arena: std.mem.Allocator,
            params: ?RawValue,
        ) void,
    };

    pub fn init(allocator: std.mem.Allocator) Dispatcher {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Dispatcher) void {
        self.request_entries.deinit(self.allocator);
        self.notification_entries.deinit(self.allocator);
    }

    /// Register a typed request handler. `Handler` must define:
    ///
    ///   pub const Params = ...; // any std.json-parseable struct, or `void`
    ///   pub const Result = ...; // any std.json-stringifiable struct
    ///   pub fn handle(self: *Handler, arena: Allocator, params: Params)
    ///       anyerror!Result;
    pub fn registerRequest(
        self: *Dispatcher,
        method: []const u8,
        comptime Handler: type,
        instance: *Handler,
    ) McpError!void {
        const Thunk = struct {
            fn invoke(
                ctx: *anyopaque,
                arena: std.mem.Allocator,
                params: ?RawValue,
            ) Outcome {
                const inst: *Handler = @ptrCast(@alignCast(ctx));

                const parsed: Handler.Params = blk: {
                    if (Handler.Params == void) break :blk {};

                    // Missing-or-null params is acceptable when the type
                    // can default-construct (struct with all defaults). We
                    // try `parseFromValueLeaky({})` in that case so users
                    // don't have to special-case `null`.
                    if (params == null or params.?.value == .null) {
                        const empty_obj = std.json.Value{
                            .object = std.json.ObjectMap.empty,
                        };
                        break :blk std.json.parseFromValueLeaky(
                            Handler.Params,
                            arena,
                            empty_obj,
                            .{ .ignore_unknown_fields = true },
                        ) catch return errorOutcome(
                            schema.@"error".invalid_params,
                            "Invalid params",
                        );
                    }

                    break :blk std.json.parseFromValueLeaky(
                        Handler.Params,
                        arena,
                        params.?.value,
                        .{ .ignore_unknown_fields = true },
                    ) catch return errorOutcome(
                        schema.@"error".invalid_params,
                        "Invalid params",
                    );
                };

                const result = inst.handle(arena, parsed) catch |e| {
                    return errorOutcome(
                        schema.@"error".internal_error,
                        @errorName(e),
                    );
                };

                if (Handler.Result == void) {
                    // No result body — emit `null`.
                    return .{ .result = .{ .value = .null } };
                }

                return marshalResult(arena, result) catch errorOutcome(
                    schema.@"error".internal_error,
                    "Failed to encode result",
                );
            }
        };
        try self.request_entries.append(self.allocator, .{
            .method = method,
            .ptr = instance,
            .thunk = Thunk.invoke,
        });
    }

    /// Register a typed notification handler. `Handler` must define:
    ///
    ///   pub const Params = ...; // or `void`
    ///   pub fn handle(self: *Handler, arena: Allocator, params: Params)
    ///       anyerror!void;
    ///
    /// Errors are intentionally swallowed — notifications have no response.
    pub fn registerNotification(
        self: *Dispatcher,
        method: []const u8,
        comptime Handler: type,
        instance: *Handler,
    ) McpError!void {
        const Thunk = struct {
            fn invoke(
                ctx: *anyopaque,
                arena: std.mem.Allocator,
                params: ?RawValue,
            ) void {
                const inst: *Handler = @ptrCast(@alignCast(ctx));

                const parsed: Handler.Params = blk: {
                    if (Handler.Params == void) break :blk {};

                    const value = if (params) |p| p.value else std.json.Value{ .null = {} };
                    break :blk std.json.parseFromValueLeaky(
                        Handler.Params,
                        arena,
                        value,
                        .{ .ignore_unknown_fields = true },
                    ) catch return;
                };

                inst.handle(arena, parsed) catch return;
            }
        };
        try self.notification_entries.append(self.allocator, .{
            .method = method,
            .ptr = instance,
            .thunk = Thunk.invoke,
        });
    }

    /// View of this dispatcher as the connection's `Handler` vtable.
    pub fn handler(self: *Dispatcher) mcp.Handler {
        return .{ .ptr = self, .vtable = &handler_vtable };
    }

    fn dispatchRequest(
        ctx: *anyopaque,
        request: mcp.InboundRequest,
        arena: std.mem.Allocator,
    ) Outcome {
        const self: *Dispatcher = @ptrCast(@alignCast(ctx));
        for (self.request_entries.items) |entry| {
            if (std.mem.eql(u8, entry.method, request.method)) {
                return entry.thunk(entry.ptr, arena, request.params);
            }
        }
        return errorOutcome(schema.@"error".method_not_found, "Method not found");
    }

    fn dispatchNotification(
        ctx: *anyopaque,
        notification: mcp.InboundNotification,
    ) void {
        const self: *Dispatcher = @ptrCast(@alignCast(ctx));
        // Notifications need their own arena since the handler may parse params
        // and we don't want to leak across calls.
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        for (self.notification_entries.items) |entry| {
            if (std.mem.eql(u8, entry.method, notification.method)) {
                entry.thunk(entry.ptr, arena.allocator(), notification.params);
                return;
            }
        }
        // Unhandled notifications are silently dropped (JSON-RPC contract).
    }
};

const handler_vtable = mcp.Handler.VTable{
    .on_request = Dispatcher.dispatchRequest,
    .on_notification = Dispatcher.dispatchNotification,
};

fn errorOutcome(code: i32, message: []const u8) Outcome {
    return .{ .err = .{ .code = code, .message = message } };
}

/// Encode a typed result into a JSON `Value` whose payload is owned by
/// `arena`.
fn marshalResult(arena: std.mem.Allocator, value: anytype) !Outcome {
    const bytes = try std.json.Stringify.valueAlloc(
        arena,
        value,
        .{ .emit_null_optional_fields = false },
    );
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
    return .{ .result = .{ .value = parsed } };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

const EchoHandler = struct {
    last_seen: ?i64 = null,

    pub const Params = struct { n: i64 };
    pub const Result = struct { n: i64 };

    pub fn handle(self: *EchoHandler, _: std.mem.Allocator, params: Params) !Result {
        self.last_seen = params.n;
        return .{ .n = params.n + 1 };
    }
};

const PingHandler = struct {
    count: u32 = 0,

    pub const Params = void;

    pub fn handle(self: *PingHandler, _: std.mem.Allocator, _: void) !void {
        self.count += 1;
    }
};

const FailingHandler = struct {
    pub const Params = void;
    pub const Result = void;
    pub fn handle(_: *FailingHandler, _: std.mem.Allocator, _: void) !void {
        return error.SomethingBroke;
    }
};

fn dispatch(d: *Dispatcher, arena: std.mem.Allocator, method: []const u8, params: ?RawValue) Outcome {
    return d.handler().onRequest(.{
        .id = .{ .integer = 1 },
        .method = method,
        .params = params,
    }, arena);
}

test "Dispatcher routes typed request and serializes result" {
    var d = Dispatcher.init(testing.allocator);
    defer d.deinit();

    var h: EchoHandler = .{};
    try d.registerRequest("echo", EchoHandler, &h);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const params_v = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), "{\"n\":5}", .{});
    const outcome = dispatch(&d, arena.allocator(), "echo", .{ .value = params_v });

    try testing.expectEqual(@as(i64, 5), h.last_seen.?);
    try testing.expect(outcome == .result);
    try testing.expectEqual(@as(i64, 6), outcome.result.value.object.get("n").?.integer);
}

test "Dispatcher returns method_not_found for unregistered method" {
    var d = Dispatcher.init(testing.allocator);
    defer d.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const outcome = dispatch(&d, arena.allocator(), "missing", null);
    try testing.expect(outcome == .err);
    try testing.expectEqual(schema.@"error".method_not_found, outcome.err.code);
}

test "Dispatcher returns invalid_params for malformed input" {
    var d = Dispatcher.init(testing.allocator);
    defer d.deinit();
    var h: EchoHandler = .{};
    try d.registerRequest("echo", EchoHandler, &h);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const params_v = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), "{}", .{});
    const outcome = dispatch(&d, arena.allocator(), "echo", .{ .value = params_v });

    try testing.expect(outcome == .err);
    try testing.expectEqual(schema.@"error".invalid_params, outcome.err.code);
}

test "Dispatcher surfaces handler error as internal_error" {
    var d = Dispatcher.init(testing.allocator);
    defer d.deinit();
    var h: FailingHandler = .{};
    try d.registerRequest("boom", FailingHandler, &h);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const outcome = dispatch(&d, arena.allocator(), "boom", null);
    try testing.expect(outcome == .err);
    try testing.expectEqual(schema.@"error".internal_error, outcome.err.code);
}

test "Dispatcher routes notification and counts invocations" {
    var d = Dispatcher.init(testing.allocator);
    defer d.deinit();

    var h: PingHandler = .{};
    try d.registerNotification("ping", PingHandler, &h);

    const handler = d.handler();
    handler.onNotification(.{ .method = "ping", .params = null });
    handler.onNotification(.{ .method = "ping", .params = null });
    handler.onNotification(.{ .method = "no/such", .params = null });

    try testing.expectEqual(@as(u32, 2), h.count);
}
