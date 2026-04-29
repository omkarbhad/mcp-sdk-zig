//! Synchronous connection: glues a Transport, a LineDecoder-equivalent
//! parser, a CorrelationMap, and a peer-supplied handler together.
//!
//! Each `pumpOne` call reads a single frame, classifies it as request /
//! response / notification, and:
//!   - response  → delivered through the correlation map (or dropped if the
//!                 caller abandoned the slot).
//!   - request   → dispatched to `handler.onRequest`, whose return value
//!                 (Outcome) is written back as a response. Per audit §132
//!                 unknown methods become `-32601 Method not found` rather
//!                 than connection-fatal.
//!   - notification → dispatched to `handler.onNotification`. Errors are
//!                    intentionally not surfaced on the wire (notifications
//!                    have no id).
//!
//! Concurrency: the connection is single-threaded. Phase 4 will compose this
//! with a reader thread + writer queue per the audit recommendations.

const std = @import("std");
const schema = @import("mcp-schema");
const McpError = @import("errors.zig").McpError;
const Transport = @import("transport.zig").Transport;
const TransportFrame = @import("transport.zig").Frame;
const encodeFrame = @import("transport.zig").encodeFrame;
const correlation_mod = @import("correlation.zig");
const CorrelationMap = correlation_mod.CorrelationMap;
const Outcome = correlation_mod.Outcome;

/// Inbound request as delivered to a handler. The handler returns an Outcome
/// which becomes the response body; the connection is responsible for
/// wrapping it in the JSON-RPC envelope.
pub const InboundRequest = struct {
    id: schema.RequestId,
    method: []const u8,
    params: ?schema.RawValue,
};

pub const InboundNotification = struct {
    method: []const u8,
    params: ?schema.RawValue,
};

/// Handler vtable. Concrete implementations live in `mcp-server` /
/// `mcp-client`; this module is transport-agnostic.
pub const Handler = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        on_request: *const fn (
            ctx: *anyopaque,
            request: InboundRequest,
            arena: std.mem.Allocator,
        ) Outcome,
        on_notification: *const fn (
            ctx: *anyopaque,
            notification: InboundNotification,
        ) void,
    };

    pub fn onRequest(
        self: Handler,
        request: InboundRequest,
        arena: std.mem.Allocator,
    ) Outcome {
        return self.vtable.on_request(self.ptr, request, arena);
    }

    pub fn onNotification(self: Handler, notification: InboundNotification) void {
        self.vtable.on_notification(self.ptr, notification);
    }
};

/// One peer-end of a JSON-RPC session.
/// Optional synchronisation hooks. When the connection is shared across
/// threads (one reader thread + N producer threads), supply lock/unlock
/// callbacks so the connection can serialise correlation-map mutations
/// and outbound `writeFrame` calls. The transport's read side is *not*
/// locked — `readFrame` may block, and locking it would deadlock against
/// any writer that needs to make progress before bytes arrive.
pub const Sync = struct {
    ctx: *anyopaque,
    lock_fn: *const fn (*anyopaque) void,
    unlock_fn: *const fn (*anyopaque) void,

    fn lock(self: Sync) void {
        self.lock_fn(self.ctx);
    }
    fn unlock(self: Sync) void {
        self.unlock_fn(self.ctx);
    }
};

pub const Connection = struct {
    allocator: std.mem.Allocator,
    transport: Transport,
    correlation: *CorrelationMap,
    handler: Handler,
    /// When set, brackets correlation-map mutations and `writeFrame`
    /// calls. Single-threaded callers leave it null.
    sync: ?Sync = null,
    /// When set, inbound requests are dispatched onto this pool instead
    /// of running on the I/O thread. Required for end-to-end cancellation
    /// of in-flight handlers (audit §43).
    tasks: ?*@import("task_manager.zig").TaskManager = null,

    pub fn init(
        allocator: std.mem.Allocator,
        transport: Transport,
        correlation: *CorrelationMap,
        handler: Handler,
    ) Connection {
        return .{
            .allocator = allocator,
            .transport = transport,
            .correlation = correlation,
            .handler = handler,
        };
    }

    pub fn setSync(self: *Connection, sync: Sync) void {
        self.sync = sync;
    }

    pub fn setTaskManager(self: *Connection, tm: *@import("task_manager.zig").TaskManager) void {
        self.tasks = tm;
    }

    fn lock(self: *Connection) void {
        if (self.sync) |s| s.lock();
    }
    fn unlock(self: *Connection) void {
        if (self.sync) |s| s.unlock();
    }

    /// Send a request envelope. The id is allocated through the correlation
    /// map so the response will be routed back when it arrives.
    pub fn sendRequest(
        self: *Connection,
        method: []const u8,
        params: ?schema.RawValue,
    ) McpError!schema.RequestId {
        self.lock();
        defer self.unlock();

        const id = try self.correlation.register();
        errdefer _ = self.correlation.take(id);

        const req: schema.Request = .{ .id = id, .method = method, .params = params };
        try self.writeFrame(req);
        return id;
    }

    /// Send a notification (no response expected).
    pub fn sendNotification(
        self: *Connection,
        method: []const u8,
        params: ?schema.RawValue,
    ) McpError!void {
        self.lock();
        defer self.unlock();
        const note: schema.Notification = .{ .method = method, .params = params };
        try self.writeFrame(note);
    }

    /// Pump exactly one inbound frame. Returns `error.TransportClosed` when
    /// the peer hangs up cleanly. Frames that fail to parse as JSON or as a
    /// known envelope shape are reported back to the peer where possible —
    /// see audit §132 — and the loop continues. Per-frame errors that the
    /// loop *can* recover from are reported through the return value as
    /// `error.MalformedJson` etc., letting callers decide whether to keep
    /// pumping or close.
    pub fn pumpOne(self: *Connection) McpError!void {
        const bytes = try self.transport.readFrame(self.allocator);
        defer self.allocator.free(bytes);

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        // arena ownership: most code paths free here, but the response path
        // transfers it into the correlation slot — track via a flag.
        var consumed = false;
        defer if (!consumed) arena.deinit();

        const value = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), bytes, .{}) catch {
            self.lock();
            defer self.unlock();
            self.sendParseError(null) catch {};
            return error.MalformedJson;
        };

        const kind = schema.JsonRpcMessage.classify(value) orelse {
            const id = takeIdFromValue(value);
            self.lock();
            defer self.unlock();
            self.sendInvalidRequest(id) catch {};
            return error.InvalidEnvelope;
        };

        switch (kind) {
            .request => {
                if (self.tasks) |_| {
                    // Hand the work to the task pool. The job takes
                    // ownership of the arena.
                    consumed = true;
                    try self.dispatchRequest(value, arena);
                } else {
                    try self.handleRequest(value, &arena);
                }
            },
            .response => {
                consumed = true;
                try self.handleResponse(value, arena);
            },
            .notification => self.handleNotification(value, &arena),
        }
    }

    fn dispatchRequest(
        self: *Connection,
        value: std.json.Value,
        arena: std.heap.ArenaAllocator,
    ) McpError!void {
        var owned = arena;
        const obj = value.object;
        const id_v = obj.get("id") orelse {
            owned.deinit();
            return error.InvalidEnvelope;
        };
        const method_v = obj.get("method") orelse {
            owned.deinit();
            return error.InvalidEnvelope;
        };
        if (method_v != .string) {
            owned.deinit();
            return error.InvalidEnvelope;
        }
        const id = schema.RequestId.jsonParseFromValue(owned.allocator(), id_v, .{}) catch {
            owned.deinit();
            return error.InvalidEnvelope;
        };
        // Method/params strings live in the arena; they survive into the
        // worker as long as we hand the arena over.
        const method = owned.allocator().dupe(u8, method_v.string) catch {
            owned.deinit();
            return error.OutOfMemory;
        };
        const params: ?schema.RawValue = if (obj.get("params")) |p| .{ .value = p } else null;

        const job_ctx = self.allocator.create(RequestJob) catch {
            owned.deinit();
            return error.OutOfMemory;
        };
        errdefer self.allocator.destroy(job_ctx);

        job_ctx.* = .{
            .connection = self,
            .arena = owned,
            .id = id,
            .method = method,
            .params = params,
        };

        self.tasks.?.submit(.{ .run = RequestJob.run, .ctx = job_ctx }) catch {
            // Pool full — fall back to inline execution under the
            // writer lock so we still respond to the peer.
            job_ctx.runInline();
            return;
        };
    }

    fn handleRequest(
        self: *Connection,
        value: std.json.Value,
        arena: *std.heap.ArenaAllocator,
    ) McpError!void {
        const obj = value.object;
        const id_v = obj.get("id").?; // classify guarantees presence
        const method_v = obj.get("method") orelse return error.InvalidEnvelope;
        if (method_v != .string) return error.InvalidEnvelope;

        const id = schema.RequestId.jsonParseFromValue(arena.allocator(), id_v, .{}) catch
            return error.InvalidEnvelope;

        const params: ?schema.RawValue = if (obj.get("params")) |p|
            schema.RawValue{ .value = p }
        else
            null;

        const outcome = self.handler.onRequest(.{
            .id = id,
            .method = method_v.string,
            .params = params,
        }, arena.allocator());

        const response: schema.Response = .{
            .id = id,
            .payload = switch (outcome) {
                .result => |r| .{ .result = r },
                .err => |e| .{ .@"error" = e },
            },
        };
        self.lock();
        defer self.unlock();
        try self.writeFrame(response);
    }

    fn handleResponse(
        self: *Connection,
        value: std.json.Value,
        arena: std.heap.ArenaAllocator,
    ) McpError!void {
        var owned = arena;
        const obj = value.object;
        const id = schema.RequestId.jsonParseFromValue(owned.allocator(), obj.get("id").?, .{}) catch {
            owned.deinit();
            return error.InvalidEnvelope;
        };

        const outcome: Outcome = if (obj.get("result")) |r|
            .{ .result = .{ .value = r } }
        else blk: {
            const err_v = obj.get("error") orelse {
                owned.deinit();
                return error.InvalidEnvelope;
            };
            const err = std.json.parseFromValueLeaky(schema.ResponseError, owned.allocator(), err_v, .{}) catch {
                owned.deinit();
                return error.InvalidEnvelope;
            };
            break :blk .{ .err = err };
        };

        // complete() takes ownership of the arena unconditionally — it frees
        // it on errors and on abandoned slots, transfers it into the slot
        // otherwise.
        self.lock();
        defer self.unlock();
        _ = try self.correlation.complete(id, owned, outcome);
    }

    fn handleNotification(
        self: *Connection,
        value: std.json.Value,
        arena: *std.heap.ArenaAllocator,
    ) void {
        _ = arena;
        const obj = value.object;
        const method_v = obj.get("method") orelse return;
        if (method_v != .string) return;
        const params: ?schema.RawValue = if (obj.get("params")) |p|
            schema.RawValue{ .value = p }
        else
            null;
        self.handler.onNotification(.{
            .method = method_v.string,
            .params = params,
        });
    }

    fn writeFrame(self: *Connection, value: anytype) McpError!void {
        const bytes = try encodeFrame(self.allocator, value);
        defer self.allocator.free(bytes);
        // Strip trailing newline — the transport adds its own framing.
        const payload = if (bytes.len > 0 and bytes[bytes.len - 1] == '\n')
            bytes[0 .. bytes.len - 1]
        else
            bytes;
        try self.transport.writeFrame(.{ .bytes = payload });
    }

    fn sendParseError(self: *Connection, id: ?schema.RequestId) McpError!void {
        const resp: schema.Response = .{
            .id = id orelse .{ .integer = 0 },
            .payload = .{ .@"error" = .{
                .code = schema.@"error".parse_error,
                .message = "Parse error",
            } },
        };
        try self.writeFrame(resp);
    }

    fn sendInvalidRequest(self: *Connection, id: ?schema.RequestId) McpError!void {
        const resp: schema.Response = .{
            .id = id orelse .{ .integer = 0 },
            .payload = .{ .@"error" = .{
                .code = schema.@"error".invalid_request,
                .message = "Invalid Request",
            } },
        };
        try self.writeFrame(resp);
    }
};

fn takeIdFromValue(value: std.json.Value) ?schema.RequestId {
    if (value != .object) return null;
    const id_v = value.object.get("id") orelse return null;
    return switch (id_v) {
        .integer => |i| .{ .integer = i },
        else => null,
    };
}

/// One unit of work the task manager runs. Owns the arena so the
/// request data outlives the I/O thread's pump call.
const RequestJob = struct {
    connection: *Connection,
    arena: std.heap.ArenaAllocator,
    id: schema.RequestId,
    method: []const u8,
    params: ?schema.RawValue,

    fn run(ctx: *anyopaque) void {
        const self: *RequestJob = @ptrCast(@alignCast(ctx));
        self.execute();
    }

    fn runInline(self: *RequestJob) void {
        // Pool was saturated. Run synchronously on the caller's thread.
        self.execute();
    }

    fn execute(self: *RequestJob) void {
        const conn = self.connection;
        const allocator = conn.allocator;

        const outcome = conn.handler.onRequest(.{
            .id = self.id,
            .method = self.method,
            .params = self.params,
        }, self.arena.allocator());

        const response: schema.Response = .{
            .id = self.id,
            .payload = switch (outcome) {
                .result => |r| .{ .result = r },
                .err => |e| .{ .@"error" = e },
            },
        };

        conn.lock();
        conn.writeFrame(response) catch {
            // The peer is gone or the writer failed — nothing we can do
            // from a worker thread except free our own resources.
        };
        conn.unlock();

        self.arena.deinit();
        allocator.destroy(self);
    }
};
