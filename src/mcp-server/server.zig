//! High-level server: composes a `Dispatcher` with an initialize state
//! machine and a tool registry.
//!
//! State machine:
//!   uninitialised
//!     -- initialize request --> initialising  (response is still owed)
//!     -- once response written --> initialising (waits for notifications/initialized)
//!     -- notifications/initialized --> ready
//!
//! While `uninitialised`, only `initialize` and `ping` are accepted; every
//! other method returns `-32002` to mirror rmcp's "server not initialized"
//! convention. Audit §117 — pings during handshake are answered.
//!
//! Tool dispatch: tools register with a `Tool` schema descriptor and a
//! callback. `tools/list` and `tools/call` are wired automatically.

const std = @import("std");
const mcp = @import("mcp");
const schema = @import("mcp-schema");
const Dispatcher = @import("dispatcher.zig").Dispatcher;

const Outcome = mcp.Outcome;
const RawValue = schema.RawValue;
const McpError = mcp.McpError;

pub const State = enum { uninitialised, initialising, ready };

/// Callback signature for a tool implementation. The arena lives for the
/// duration of one dispatch; everything in the returned `CallToolResult`
/// must be allocated on it.
pub const ToolFn = *const fn (
    ctx: *anyopaque,
    arena: std.mem.Allocator,
    arguments: ?RawValue,
) anyerror!schema.CallToolResult;

pub const ToolEntry = struct {
    descriptor: schema.Tool,
    ctx: *anyopaque,
    invoke: ToolFn,
};

/// Callback signature for `resources/read`. Returns the contents the server
/// should send for the requested URI.
pub const ResourceReadFn = *const fn (
    ctx: *anyopaque,
    arena: std.mem.Allocator,
    uri: []const u8,
) anyerror!schema.ReadResourceResult;

pub const ResourceEntry = struct {
    descriptor: schema.Resource,
    ctx: *anyopaque,
    read: ResourceReadFn,
};

/// Callback signature for `completion/complete`. Implementations look at
/// `params.ref` (prompt or resource) and `params.argument` to suggest
/// completions.
pub const CompletionFn = *const fn (
    ctx: *anyopaque,
    arena: std.mem.Allocator,
    params: schema.CompleteRequestParams,
) anyerror!schema.CompleteResult;

pub const CompletionEntry = struct {
    ctx: *anyopaque,
    complete: CompletionFn,
};

/// Callback signature for `prompts/get`. Returns the prompt body the server
/// should send back to the client.
pub const PromptGetFn = *const fn (
    ctx: *anyopaque,
    arena: std.mem.Allocator,
    arguments: ?std.json.Value,
) anyerror!schema.GetPromptResult;

pub const PromptEntry = struct {
    descriptor: schema.Prompt,
    ctx: *anyopaque,
    get: PromptGetFn,
};

pub const ServerInfo = struct {
    implementation: schema.Implementation,
    capabilities: schema.ServerCapabilities = .{},
    instructions: ?[]const u8 = null,
};

pub const Outbound = struct {
    ctx: *anyopaque,
    notify_fn: *const fn (
        ctx: *anyopaque,
        method: []const u8,
        params: ?schema.RawValue,
    ) mcp.McpError!void,

    pub fn notify(self: Outbound, method: []const u8, params: ?schema.RawValue) mcp.McpError!void {
        return self.notify_fn(self.ctx, method, params);
    }
};

pub const Server = struct {
    allocator: std.mem.Allocator,
    info: ServerInfo,
    dispatcher: Dispatcher,
    state: State = .uninitialised,
    negotiated_version: ?schema.ProtocolVersion = null,
    tools: std.ArrayListUnmanaged(ToolEntry) = .empty,
    resources: std.ArrayListUnmanaged(ResourceEntry) = .empty,
    prompts: std.ArrayListUnmanaged(PromptEntry) = .empty,
    resource_templates: std.ArrayListUnmanaged(schema.ResourceTemplate) = .empty,
    /// URIs the peer is currently subscribed to. Each call to
    /// `notifyResourceUpdated` checks the set before emitting.
    subscriptions: std.StringHashMapUnmanaged(void) = .empty,
    completion_provider: ?CompletionEntry = null,
    /// Per-in-flight-request cancellation tokens, keyed by integer
    /// request id. Populated when a long-running handler calls
    /// `acquireToken`; consulted by the `notifications/cancelled` handler.
    request_tokens: std.AutoHashMapUnmanaged(u64, *mcp.Token) = .empty,
    /// Optional outbound channel — set by the runtime so handlers can
    /// emit progress / logging notifications back to the peer. Null on a
    /// server that hasn't been bound to a connection yet.
    outbound: ?Outbound = null,
    /// Current minimum logging level the peer wants to see; defaults to
    /// `info`. Set via `logging/setLevel`.
    min_log_level: schema.LoggingLevel = .info,

    /// Inline handler structs. Their addresses must be stable, so they live
    /// as fields on `Server`.
    builtins: Builtins = .{},

    pub const Builtins = struct {
        initialize: InitializeHandler = .{},
        initialized_note: InitializedNoteHandler = .{},
        ping: PingHandler = .{},
        list_tools: ListToolsHandler = .{},
        call_tool: CallToolHandler = .{},
        list_resources: ListResourcesHandler = .{},
        read_resource: ReadResourceHandler = .{},
        list_prompts: ListPromptsHandler = .{},
        get_prompt: GetPromptHandler = .{},
        cancelled: CancelledHandler = .{},
        set_level: SetLevelHandler = .{},
        list_templates: ListResourceTemplatesHandler = .{},
        subscribe: SubscribeHandler = .{},
        unsubscribe: UnsubscribeHandler = .{},
        complete: CompleteHandler = .{},
    };

    pub fn init(allocator: std.mem.Allocator, info: ServerInfo) Server {
        return .{
            .allocator = allocator,
            .info = info,
            .dispatcher = Dispatcher.init(allocator),
        };
    }

    pub fn deinit(self: *Server) void {
        self.tools.deinit(self.allocator);
        self.resources.deinit(self.allocator);
        self.prompts.deinit(self.allocator);
        self.resource_templates.deinit(self.allocator);
        self.request_tokens.deinit(self.allocator);
        var it = self.subscriptions.keyIterator();
        while (it.next()) |k| self.allocator.free(k.*);
        self.subscriptions.deinit(self.allocator);
        self.dispatcher.deinit();
    }

    /// Register a cancellation token against `id` so a subsequent
    /// `notifications/cancelled` for that id flips it. Long-running
    /// handlers call this at the top, store the token on the stack, and
    /// poll `token.isCancelled()` at yield points. They must call
    /// `releaseToken` before returning.
    pub fn acquireToken(self: *Server, id: schema.RequestId, token: *mcp.Token) McpError!void {
        const key = idKey(id) orelse return;
        try self.request_tokens.put(self.allocator, key, token);
    }

    pub fn releaseToken(self: *Server, id: schema.RequestId) void {
        const key = idKey(id) orelse return;
        _ = self.request_tokens.remove(key);
    }

    fn cancelToken(self: *Server, id: schema.RequestId) void {
        const key = idKey(id) orelse return;
        if (self.request_tokens.get(key)) |t| t.cancel();
    }

    /// Wire the built-in methods. Call once after `init`. Registration of
    /// tools / resources / prompts can happen before or after — registries
    /// are read on each request.
    pub fn registerBuiltins(self: *Server) McpError!void {
        self.builtins.initialize.server = self;
        self.builtins.initialized_note.server = self;
        self.builtins.list_tools.server = self;
        self.builtins.call_tool.server = self;
        self.builtins.list_resources.server = self;
        self.builtins.read_resource.server = self;
        self.builtins.list_prompts.server = self;
        self.builtins.get_prompt.server = self;

        try self.dispatcher.registerRequest("initialize", InitializeHandler, &self.builtins.initialize);
        try self.dispatcher.registerNotification("notifications/initialized", InitializedNoteHandler, &self.builtins.initialized_note);
        try self.dispatcher.registerRequest("ping", PingHandler, &self.builtins.ping);
        try self.dispatcher.registerRequest("tools/list", ListToolsHandler, &self.builtins.list_tools);
        try self.dispatcher.registerRequest("tools/call", CallToolHandler, &self.builtins.call_tool);
        try self.dispatcher.registerRequest("resources/list", ListResourcesHandler, &self.builtins.list_resources);
        try self.dispatcher.registerRequest("resources/read", ReadResourceHandler, &self.builtins.read_resource);
        try self.dispatcher.registerRequest("prompts/list", ListPromptsHandler, &self.builtins.list_prompts);
        try self.dispatcher.registerRequest("prompts/get", GetPromptHandler, &self.builtins.get_prompt);

        self.builtins.cancelled.server = self;
        try self.dispatcher.registerNotification(schema.notifications.method_cancelled, CancelledHandler, &self.builtins.cancelled);

        self.builtins.set_level.server = self;
        try self.dispatcher.registerRequest(schema.notifications.method_set_level, SetLevelHandler, &self.builtins.set_level);

        self.builtins.list_templates.server = self;
        try self.dispatcher.registerRequest(schema.resource.method_templates_list, ListResourceTemplatesHandler, &self.builtins.list_templates);

        self.builtins.subscribe.server = self;
        try self.dispatcher.registerRequest(schema.resource.method_subscribe, SubscribeHandler, &self.builtins.subscribe);

        self.builtins.unsubscribe.server = self;
        try self.dispatcher.registerRequest(schema.resource.method_unsubscribe, UnsubscribeHandler, &self.builtins.unsubscribe);

        self.builtins.complete.server = self;
        try self.dispatcher.registerRequest(schema.completion.method_complete, CompleteHandler, &self.builtins.complete);
    }

    pub fn registerResourceTemplate(
        self: *Server,
        descriptor: schema.ResourceTemplate,
    ) McpError!void {
        try self.resource_templates.append(self.allocator, descriptor);
    }

    pub fn registerCompletionProvider(
        self: *Server,
        ctx: *anyopaque,
        complete: CompletionFn,
    ) void {
        self.completion_provider = .{ .ctx = ctx, .complete = complete };
    }

    /// Emit a `notifications/resources/updated` if the peer is subscribed
    /// to `uri`. No-op otherwise.
    pub fn notifyResourceUpdated(self: *Server, uri: []const u8) mcp.McpError!void {
        if (!self.subscriptions.contains(uri)) return;
        const out = self.outbound orelse return;

        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena.deinit();
        const params: schema.ResourceUpdatedNotificationParams = .{ .uri = uri };
        const bytes = std.json.Stringify.valueAlloc(arena.allocator(), params, .{ .emit_null_optional_fields = false }) catch
            return error.OutOfMemory;
        const v = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), bytes, .{}) catch
            return error.OutOfMemory;
        try out.notify(schema.notifications.method_resources_updated, .{ .value = v });
    }

    /// Bind the server to its outbound connection. After this, handlers
    /// can call `sendProgress` / `sendLog` to emit notifications back to
    /// the peer.
    pub fn bindOutbound(self: *Server, outbound: Outbound) void {
        self.outbound = outbound;
    }

    /// Convenience binder over a `mcp.Connection`. The connection must
    /// outlive the server.
    pub fn bindConnection(self: *Server, connection: *mcp.Connection) void {
        self.outbound = .{
            .ctx = connection,
            .notify_fn = connectionNotify,
        };
    }

    /// Emit a progress notification. No-op if no outbound is bound.
    pub fn sendProgress(self: *Server, params: schema.ProgressNotificationParams) mcp.McpError!void {
        const out = self.outbound orelse return;
        var buf: std.heap.ArenaAllocator = .init(self.allocator);
        defer buf.deinit();
        const bytes = std.json.Stringify.valueAlloc(buf.allocator(), params, .{ .emit_null_optional_fields = false }) catch
            return error.OutOfMemory;
        const v = std.json.parseFromSliceLeaky(std.json.Value, buf.allocator(), bytes, .{}) catch
            return error.OutOfMemory;
        try out.notify(schema.notifications.method_progress, .{ .value = v });
    }

    /// Emit a logging-message notification at `level`. Suppressed if the
    /// peer has set a higher minimum level via `logging/setLevel`.
    pub fn sendLog(self: *Server, params: schema.LoggingMessageNotificationParams) mcp.McpError!void {
        if (@intFromEnum(params.level) < @intFromEnum(self.min_log_level)) return;
        const out = self.outbound orelse return;
        var buf: std.heap.ArenaAllocator = .init(self.allocator);
        defer buf.deinit();
        const bytes = std.json.Stringify.valueAlloc(buf.allocator(), params, .{ .emit_null_optional_fields = false }) catch
            return error.OutOfMemory;
        const v = std.json.parseFromSliceLeaky(std.json.Value, buf.allocator(), bytes, .{}) catch
            return error.OutOfMemory;
        try out.notify(schema.notifications.method_logging_message, .{ .value = v });
    }

    /// Notify the peer that the tool catalog has changed. Spec-defined
    /// trigger for clients to re-issue `tools/list`.
    pub fn notifyToolsListChanged(self: *Server) mcp.McpError!void {
        if (self.outbound) |out| try out.notify(schema.notifications.method_tools_list_changed, null);
    }

    /// Notify the peer that the resource catalog has changed.
    pub fn notifyResourcesListChanged(self: *Server) mcp.McpError!void {
        if (self.outbound) |out| try out.notify(schema.notifications.method_resources_list_changed, null);
    }

    /// Notify the peer that the prompt catalog has changed.
    pub fn notifyPromptsListChanged(self: *Server) mcp.McpError!void {
        if (self.outbound) |out| try out.notify(schema.notifications.method_prompts_list_changed, null);
    }

    pub fn registerTool(
        self: *Server,
        descriptor: schema.Tool,
        ctx: *anyopaque,
        invoke: ToolFn,
    ) McpError!void {
        try self.tools.append(self.allocator, .{
            .descriptor = descriptor,
            .ctx = ctx,
            .invoke = invoke,
        });
    }

    pub fn registerResource(
        self: *Server,
        descriptor: schema.Resource,
        ctx: *anyopaque,
        read: ResourceReadFn,
    ) McpError!void {
        try self.resources.append(self.allocator, .{
            .descriptor = descriptor,
            .ctx = ctx,
            .read = read,
        });
    }

    pub fn registerPrompt(
        self: *Server,
        descriptor: schema.Prompt,
        ctx: *anyopaque,
        get: PromptGetFn,
    ) McpError!void {
        try self.prompts.append(self.allocator, .{
            .descriptor = descriptor,
            .ctx = ctx,
            .get = get,
        });
    }

    pub fn handler(self: *Server) mcp.Handler {
        return self.dispatcher.handler();
    }

    fn requireReady(self: *const Server) ?Outcome {
        return switch (self.state) {
            .ready => null,
            else => .{ .err = .{
                .code = schema.@"error".resource_not_found,
                .message = "Server not initialised",
            } },
        };
    }

    fn pickVersion(_: *const Server, requested: schema.ProtocolVersion) schema.ProtocolVersion {
        // Negotiation policy: accept the requested version if we know it,
        // otherwise advertise our latest. The peer can decide whether to
        // continue.
        if (requested.isKnown()) return requested;
        return schema.ProtocolVersion.latest;
    }
};

// ---------------------------------------------------------------------------
// Built-in handlers
// ---------------------------------------------------------------------------

const InitializeHandler = struct {
    server: ?*Server = null,

    pub const Params = schema.InitializeRequestParams;
    pub const Result = schema.InitializeResult;

    pub fn handle(self: *InitializeHandler, _: std.mem.Allocator, params: Params) !Result {
        const srv = self.server.?;
        if (srv.state == .ready) {
            return error.AlreadyInitialised;
        }
        const negotiated = srv.pickVersion(params.protocolVersion);
        srv.state = .initialising;
        srv.negotiated_version = negotiated;
        return .{
            .protocolVersion = negotiated,
            .capabilities = srv.info.capabilities,
            .serverInfo = srv.info.implementation,
            .instructions = srv.info.instructions,
        };
    }
};

const InitializedNoteHandler = struct {
    server: ?*Server = null,

    pub const Params = void;

    pub fn handle(self: *InitializedNoteHandler, _: std.mem.Allocator, _: void) !void {
        const srv = self.server.?;
        if (srv.state == .initialising) srv.state = .ready;
    }
};

const PingHandler = struct {
    pub const Params = void;
    pub const Result = void;

    /// Pings are answered in any state — see audit §117.
    pub fn handle(_: *PingHandler, _: std.mem.Allocator, _: void) !void {}
};

const ListToolsHandler = struct {
    server: ?*Server = null,

    pub const Params = struct { cursor: ?[]const u8 = null };
    pub const Result = schema.ListToolsResult;

    pub fn handle(self: *ListToolsHandler, arena: std.mem.Allocator, _: Params) !Result {
        const srv = self.server.?;
        if (srv.requireReady()) |_| return error.NotInitialised;

        const items = try arena.alloc(schema.Tool, srv.tools.items.len);
        for (srv.tools.items, 0..) |entry, i| items[i] = entry.descriptor;
        return .{ .tools = items };
    }
};

const CallToolHandler = struct {
    server: ?*Server = null,

    pub const Params = schema.CallToolRequestParams;
    pub const Result = schema.CallToolResult;

    pub fn handle(self: *CallToolHandler, arena: std.mem.Allocator, params: Params) !Result {
        const srv = self.server.?;
        if (srv.requireReady()) |_| return error.NotInitialised;

        for (srv.tools.items) |entry| {
            if (std.mem.eql(u8, entry.descriptor.name, params.name)) {
                return entry.invoke(entry.ctx, arena, params.arguments) catch |e|
                    return e;
            }
        }
        return error.ToolNotFound;
    }
};

const ListResourcesHandler = struct {
    server: ?*Server = null,

    pub const Params = struct { cursor: ?[]const u8 = null };
    pub const Result = schema.ListResourcesResult;

    pub fn handle(self: *ListResourcesHandler, arena: std.mem.Allocator, _: Params) !Result {
        const srv = self.server.?;
        if (srv.requireReady()) |_| return error.NotInitialised;

        const items = try arena.alloc(schema.Resource, srv.resources.items.len);
        for (srv.resources.items, 0..) |entry, i| items[i] = entry.descriptor;
        return .{ .resources = items };
    }
};

const ReadResourceHandler = struct {
    server: ?*Server = null,

    pub const Params = schema.ReadResourceRequestParams;
    pub const Result = schema.ReadResourceResult;

    pub fn handle(self: *ReadResourceHandler, arena: std.mem.Allocator, params: Params) !Result {
        const srv = self.server.?;
        if (srv.requireReady()) |_| return error.NotInitialised;

        for (srv.resources.items) |entry| {
            if (std.mem.eql(u8, entry.descriptor.uri, params.uri)) {
                return entry.read(entry.ctx, arena, params.uri);
            }
        }
        return error.ResourceNotFound;
    }
};

const ListPromptsHandler = struct {
    server: ?*Server = null,

    pub const Params = struct { cursor: ?[]const u8 = null };
    pub const Result = schema.ListPromptsResult;

    pub fn handle(self: *ListPromptsHandler, arena: std.mem.Allocator, _: Params) !Result {
        const srv = self.server.?;
        if (srv.requireReady()) |_| return error.NotInitialised;

        const items = try arena.alloc(schema.Prompt, srv.prompts.items.len);
        for (srv.prompts.items, 0..) |entry, i| items[i] = entry.descriptor;
        return .{ .prompts = items };
    }
};

const GetPromptHandler = struct {
    server: ?*Server = null,

    pub const Params = schema.GetPromptRequestParams;
    pub const Result = schema.GetPromptResult;

    pub fn handle(self: *GetPromptHandler, arena: std.mem.Allocator, params: Params) !Result {
        const srv = self.server.?;
        if (srv.requireReady()) |_| return error.NotInitialised;

        for (srv.prompts.items) |entry| {
            if (std.mem.eql(u8, entry.descriptor.name, params.name)) {
                return entry.get(entry.ctx, arena, params.arguments);
            }
        }
        return error.PromptNotFound;
    }
};

const CancelledHandler = struct {
    server: ?*Server = null,

    pub const Params = schema.CancelledNotificationParams;

    pub fn handle(self: *CancelledHandler, _: std.mem.Allocator, params: Params) !void {
        const srv = self.server.?;
        srv.cancelToken(params.requestId);
    }
};

const SetLevelHandler = struct {
    server: ?*Server = null,

    pub const Params = schema.notifications.SetLevelRequestParams;
    pub const Result = void;

    pub fn handle(self: *SetLevelHandler, _: std.mem.Allocator, params: Params) !void {
        const srv = self.server.?;
        srv.min_log_level = params.level;
    }
};

const ListResourceTemplatesHandler = struct {
    server: ?*Server = null,

    pub const Params = struct { cursor: ?[]const u8 = null };
    pub const Result = schema.ListResourceTemplatesResult;

    pub fn handle(self: *ListResourceTemplatesHandler, arena: std.mem.Allocator, _: Params) !Result {
        const srv = self.server.?;
        if (srv.requireReady()) |_| return error.NotInitialised;
        const items = try arena.alloc(schema.ResourceTemplate, srv.resource_templates.items.len);
        for (srv.resource_templates.items, 0..) |t, i| items[i] = t;
        return .{ .resourceTemplates = items };
    }
};

const SubscribeHandler = struct {
    server: ?*Server = null,

    pub const Params = schema.SubscribeRequestParams;
    pub const Result = void;

    pub fn handle(self: *SubscribeHandler, _: std.mem.Allocator, params: Params) !void {
        const srv = self.server.?;
        if (srv.requireReady()) |_| return error.NotInitialised;
        if (srv.subscriptions.contains(params.uri)) return;
        const owned = try srv.allocator.dupe(u8, params.uri);
        errdefer srv.allocator.free(owned);
        try srv.subscriptions.put(srv.allocator, owned, {});
    }
};

const UnsubscribeHandler = struct {
    server: ?*Server = null,

    pub const Params = schema.UnsubscribeRequestParams;
    pub const Result = void;

    pub fn handle(self: *UnsubscribeHandler, _: std.mem.Allocator, params: Params) !void {
        const srv = self.server.?;
        if (srv.requireReady()) |_| return error.NotInitialised;
        if (srv.subscriptions.fetchRemove(params.uri)) |kv| {
            srv.allocator.free(kv.key);
        }
    }
};

const CompleteHandler = struct {
    server: ?*Server = null,

    pub const Params = schema.CompleteRequestParams;
    pub const Result = schema.CompleteResult;

    pub fn handle(self: *CompleteHandler, arena: std.mem.Allocator, params: Params) !Result {
        const srv = self.server.?;
        if (srv.requireReady()) |_| return error.NotInitialised;
        const provider = srv.completion_provider orelse {
            // No provider — return an empty completion list rather than
            // an error, mirroring rmcp's behaviour.
            return .{ .completion = .{ .values = &.{}, .hasMore = false } };
        };
        return provider.complete(provider.ctx, arena, params);
    }
};

// Map a JSON-RPC `RequestId` (string or integer) to the internal u64 key
// space used by `request_tokens`. Returns null for negative integers and
// non-numeric string ids — those simply won't be cancellable.
fn idKey(id: schema.RequestId) ?u64 {
    return switch (id) {
        .integer => |i| if (i < 0) null else @intCast(i),
        .string => |s| std.fmt.parseInt(u64, s, 10) catch null,
    };
}

fn connectionNotify(
    ctx: *anyopaque,
    method: []const u8,
    params: ?schema.RawValue,
) mcp.McpError!void {
    const conn: *mcp.Connection = @ptrCast(@alignCast(ctx));
    return conn.sendNotification(method, params);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "fresh server is uninitialised" {
    var s = Server.init(testing.allocator, .{
        .implementation = .{ .name = "x", .version = "0.0.1" },
    });
    defer s.deinit();
    try testing.expectEqual(State.uninitialised, s.state);
}

test "registerBuiltins wires the core request and notification methods" {
    var s = Server.init(testing.allocator, .{
        .implementation = .{ .name = "x", .version = "0.0.1" },
    });
    defer s.deinit();
    try s.registerBuiltins();
    // initialize, ping, tools/list, tools/call, resources/list,
    // resources/read, prompts/list, prompts/get
    // initialize, ping, tools/list, tools/call, resources/list,
    // resources/read, prompts/list, prompts/get, logging/setLevel,
    // resources/templates/list, resources/subscribe, resources/unsubscribe,
    // completion/complete
    try testing.expectEqual(@as(usize, 13), s.dispatcher.request_entries.items.len);
    // notifications/initialized + notifications/cancelled
    try testing.expectEqual(@as(usize, 2), s.dispatcher.notification_entries.items.len);
}

const RecordingOutbound = struct {
    methods: std.ArrayListUnmanaged([]const u8) = .empty,

    fn deinit(self: *RecordingOutbound, allocator: std.mem.Allocator) void {
        self.methods.deinit(allocator);
    }

    fn outbound(self: *RecordingOutbound) Outbound {
        return .{ .ctx = self, .notify_fn = onNotify };
    }

    fn onNotify(
        ctx: *anyopaque,
        method: []const u8,
        params: ?schema.RawValue,
    ) mcp.McpError!void {
        _ = params;
        const self: *RecordingOutbound = @ptrCast(@alignCast(ctx));
        try self.methods.append(testing.allocator, method);
    }
};

test "list-changed notify helpers emit the spec'd methods" {
    var s = Server.init(testing.allocator, .{
        .implementation = .{ .name = "x", .version = "0.0.1" },
    });
    defer s.deinit();

    var rec = RecordingOutbound{};
    defer rec.deinit(testing.allocator);
    s.bindOutbound(rec.outbound());

    try s.notifyToolsListChanged();
    try s.notifyResourcesListChanged();
    try s.notifyPromptsListChanged();

    try testing.expectEqual(@as(usize, 3), rec.methods.items.len);
    try testing.expectEqualStrings(schema.notifications.method_tools_list_changed, rec.methods.items[0]);
    try testing.expectEqualStrings(schema.notifications.method_resources_list_changed, rec.methods.items[1]);
    try testing.expectEqualStrings(schema.notifications.method_prompts_list_changed, rec.methods.items[2]);
}

test "list-changed notify helpers no-op when no outbound is bound" {
    var s = Server.init(testing.allocator, .{
        .implementation = .{ .name = "x", .version = "0.0.1" },
    });
    defer s.deinit();
    // No bindOutbound — calls should silently succeed.
    try s.notifyToolsListChanged();
    try s.notifyResourcesListChanged();
    try s.notifyPromptsListChanged();
}
