//! High-level client.
//!
//! Wraps a `mcp.Connection` and a `CorrelationMap` so callers can issue
//! typed requests (`initialize`, `listTools`, `callTool`, …) and receive
//! parsed results, blocking on inbound frames until a response arrives.
//!
//! The client is single-threaded: it drives the same connection for both
//! sending and receiving. Issuing a request pumps the transport in a tight
//! loop until the matching id completes. Server-initiated requests that
//! arrive while we're waiting are dispatched through the same `Handler`
//! the caller registered (so a client that supports sampling can answer
//! while waiting for a `tools/call` response).

const std = @import("std");
const mcp = @import("mcp");
const schema = @import("mcp-schema");

const McpError = mcp.McpError;
const RawValue = schema.RawValue;
const ResponseError = schema.ResponseError;

/// One typed request result, paired with the arena that owns its heap data.
/// Callers `defer .deinit()` to free.
pub fn Response(comptime T: type) type {
    return struct {
        arena: std.heap.ArenaAllocator,
        value: T,

        pub fn deinit(self: *@This()) void {
            self.arena.deinit();
        }
    };
}

/// Client error union: McpError plus the wire-level peer errors a typed
/// request can surface.
pub const ClientError = McpError || error{
    PeerError,
    InvalidResponse,
};

/// Captured peer error: the wire `code`, plus a bounded copy of the
/// message. Owned by the `Client` (no heap allocation) so callers don't
/// need lifetime management to read it.
pub const PeerError = struct {
    code: i32,
    message_buf: [256]u8 = undefined,
    message_len: usize = 0,

    pub fn message(self: *const PeerError) []const u8 {
        return self.message_buf[0..self.message_len];
    }
};

pub const Client = struct {
    allocator: std.mem.Allocator,
    connection: *mcp.Connection,
    correlation: *mcp.CorrelationMap,
    /// Captured peer error from the most recent typed call, when it
    /// returned `error.PeerError`. Cleared at the start of each call.
    last_peer_error: ?PeerError = null,

    pub fn init(
        allocator: std.mem.Allocator,
        connection: *mcp.Connection,
        correlation: *mcp.CorrelationMap,
    ) Client {
        return .{
            .allocator = allocator,
            .connection = connection,
            .correlation = correlation,
        };
    }

    /// Send a typed request and pump the connection until the matching
    /// response arrives. Inbound requests / notifications during the wait
    /// are dispatched through the connection's handler.
    pub fn request(
        self: *Client,
        comptime Result: type,
        method: []const u8,
        params: anytype,
    ) ClientError!Response(Result) {
        self.last_peer_error = null;

        // Encode params into a RawValue owned by a temporary arena. The
        // RawValue lives only for the duration of `sendRequest`; the
        // connection writes the bytes synchronously before returning.
        var send_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer send_arena.deinit();

        const params_value: ?RawValue = try encodeParams(send_arena.allocator(), params);
        const id = try self.connection.sendRequest(method, params_value);

        // Pump until the slot completes.
        while (true) {
            if (self.correlation.take(id)) |*slot| {
                var owned = slot.*;
                return try parseOutcome(Result, &owned, &self.last_peer_error);
            }
            self.connection.pumpOne() catch |err| {
                // Per audit: parse / invalid envelope are recoverable; we
                // keep pumping so a transient malformed frame doesn't sink
                // the whole call.
                switch (err) {
                    error.MalformedJson, error.InvalidEnvelope, error.UnknownResponseId => continue,
                    else => return err,
                }
            };
        }
    }

    /// Send a notification (no response). Errors propagate from the
    /// transport / correlation layer.
    pub fn notify(
        self: *Client,
        method: []const u8,
        params: anytype,
    ) McpError!void {
        var send_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer send_arena.deinit();

        const params_value: ?RawValue = try encodeParams(send_arena.allocator(), params);
        try self.connection.sendNotification(method, params_value);
    }

    // -----------------------------------------------------------------
    // Typed convenience methods
    // -----------------------------------------------------------------

    pub fn initialize(
        self: *Client,
        client_info: schema.Implementation,
        capabilities: schema.ClientCapabilities,
    ) ClientError!Response(schema.InitializeResult) {
        const params: schema.InitializeRequestParams = .{
            .protocolVersion = schema.ProtocolVersion.latest,
            .capabilities = capabilities,
            .clientInfo = client_info,
        };
        return self.request(schema.InitializeResult, "initialize", params);
    }

    pub fn notifyInitialized(self: *Client) McpError!void {
        return self.notify("notifications/initialized", null);
    }

    pub fn listTools(
        self: *Client,
        cursor: ?[]const u8,
    ) ClientError!Response(schema.ListToolsResult) {
        const Params = struct { cursor: ?[]const u8 = null };
        return self.request(schema.ListToolsResult, "tools/list", Params{ .cursor = cursor });
    }

    pub fn callTool(
        self: *Client,
        name: []const u8,
        arguments: ?RawValue,
    ) ClientError!Response(schema.CallToolResult) {
        const params: schema.CallToolRequestParams = .{
            .name = name,
            .arguments = arguments,
        };
        return self.request(schema.CallToolResult, "tools/call", params);
    }

    pub fn ping(self: *Client) ClientError!Response(struct {}) {
        return self.request(struct {}, "ping", null);
    }

    pub fn listResources(
        self: *Client,
        cursor: ?[]const u8,
    ) ClientError!Response(schema.ListResourcesResult) {
        const Params = struct { cursor: ?[]const u8 = null };
        return self.request(schema.ListResourcesResult, "resources/list", Params{ .cursor = cursor });
    }

    pub fn readResource(
        self: *Client,
        uri: []const u8,
    ) ClientError!Response(schema.ReadResourceResult) {
        const params: schema.ReadResourceRequestParams = .{ .uri = uri };
        return self.request(schema.ReadResourceResult, "resources/read", params);
    }

    pub fn listPrompts(
        self: *Client,
        cursor: ?[]const u8,
    ) ClientError!Response(schema.ListPromptsResult) {
        const Params = struct { cursor: ?[]const u8 = null };
        return self.request(schema.ListPromptsResult, "prompts/list", Params{ .cursor = cursor });
    }

    pub fn getPrompt(
        self: *Client,
        name: []const u8,
        arguments: ?std.json.Value,
    ) ClientError!Response(schema.GetPromptResult) {
        const params: schema.GetPromptRequestParams = .{ .name = name, .arguments = arguments };
        return self.request(schema.GetPromptResult, "prompts/get", params);
    }

    pub fn listResourceTemplates(
        self: *Client,
        cursor: ?[]const u8,
    ) ClientError!Response(schema.ListResourceTemplatesResult) {
        const Params = struct { cursor: ?[]const u8 = null };
        return self.request(schema.ListResourceTemplatesResult, schema.resource.method_templates_list, Params{ .cursor = cursor });
    }

    pub fn subscribeResource(
        self: *Client,
        uri: []const u8,
    ) ClientError!Response(struct {}) {
        const params: schema.SubscribeRequestParams = .{ .uri = uri };
        return self.request(struct {}, schema.resource.method_subscribe, params);
    }

    pub fn unsubscribeResource(
        self: *Client,
        uri: []const u8,
    ) ClientError!Response(struct {}) {
        const params: schema.UnsubscribeRequestParams = .{ .uri = uri };
        return self.request(struct {}, schema.resource.method_unsubscribe, params);
    }

    pub fn complete(
        self: *Client,
        params: schema.CompleteRequestParams,
    ) ClientError!Response(schema.CompleteResult) {
        return self.request(schema.CompleteResult, schema.completion.method_complete, params);
    }

    pub fn setLogLevel(
        self: *Client,
        level: schema.LoggingLevel,
    ) ClientError!Response(struct {}) {
        const params: schema.notifications.SetLevelRequestParams = .{ .level = level };
        return self.request(struct {}, schema.notifications.method_set_level, params);
    }

    /// Server-initiated request: ask the connected client to run an LLM
    /// completion. The client must declare `sampling` in its capabilities.
    pub fn createMessage(
        self: *Client,
        params: schema.CreateMessageRequestParams,
    ) ClientError!Response(schema.CreateMessageResult) {
        return self.request(schema.CreateMessageResult, schema.sampling.method_create_message, params);
    }

    /// Server-initiated request: ask the connected client for the list of
    /// filesystem roots it has exposed.
    pub fn listRoots(
        self: *Client,
    ) ClientError!Response(schema.ListRootsResult) {
        return self.request(schema.ListRootsResult, schema.roots.method_list_roots, null);
    }

    /// Server-initiated request: ask the user (via the client) for input.
    pub fn createElicitation(
        self: *Client,
        params: schema.CreateElicitationRequestParams,
    ) ClientError!Response(schema.CreateElicitationResult) {
        return self.request(schema.CreateElicitationResult, schema.elicitation.method_create_elicitation, params);
    }
};

fn encodeParams(arena: std.mem.Allocator, params: anytype) McpError!?RawValue {
    const T = @TypeOf(params);
    if (T == @TypeOf(null)) return null;
    if (T == ?RawValue) return params;
    if (T == RawValue) return params;

    const bytes = std.json.Stringify.valueAlloc(arena, params, .{ .emit_null_optional_fields = false }) catch
        return error.OutOfMemory;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch
        return error.OutOfMemory;
    return RawValue{ .value = parsed };
}

fn parseOutcome(
    comptime Result: type,
    completed: *mcp.CompletedOutcome,
    last_peer_error: *?PeerError,
) ClientError!Response(Result) {
    switch (completed.outcome) {
        .err => |e| {
            var pe: PeerError = .{ .code = e.code };
            const len = @min(e.message.len, pe.message_buf.len);
            @memcpy(pe.message_buf[0..len], e.message[0..len]);
            pe.message_len = len;
            last_peer_error.* = pe;
            completed.deinit();
            return error.PeerError;
        },
        .result => |r| {
            // For empty-struct expected results, accept any object/null.
            const parsed = std.json.parseFromValueLeaky(
                Result,
                completed.arena.allocator(),
                r.value,
                .{ .ignore_unknown_fields = true },
            ) catch {
                completed.deinit();
                return error.InvalidResponse;
            };
            return .{ .arena = completed.arena, .value = parsed };
        },
    }
}
