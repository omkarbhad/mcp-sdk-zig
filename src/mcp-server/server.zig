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

pub const Server = struct {
    allocator: std.mem.Allocator,
    info: ServerInfo,
    dispatcher: Dispatcher,
    state: State = .uninitialised,
    negotiated_version: ?schema.ProtocolVersion = null,
    tools: std.ArrayListUnmanaged(ToolEntry) = .empty,
    resources: std.ArrayListUnmanaged(ResourceEntry) = .empty,
    prompts: std.ArrayListUnmanaged(PromptEntry) = .empty,
    /// Per-in-flight-request cancellation tokens, keyed by integer
    /// request id. Populated when a long-running handler calls
    /// `acquireToken`; consulted by the `notifications/cancelled` handler.
    request_tokens: std.AutoHashMapUnmanaged(u64, *mcp.Token) = .empty,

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
        self.request_tokens.deinit(self.allocator);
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

// Map a JSON-RPC `RequestId` (string or integer) to the internal u64 key
// space used by `request_tokens`. Returns null for negative integers and
// non-numeric string ids — those simply won't be cancellable.
fn idKey(id: schema.RequestId) ?u64 {
    return switch (id) {
        .integer => |i| if (i < 0) null else @intCast(i),
        .string => |s| std.fmt.parseInt(u64, s, 10) catch null,
    };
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
    try testing.expectEqual(@as(usize, 8), s.dispatcher.request_entries.items.len);
    // notifications/initialized + notifications/cancelled
    try testing.expectEqual(@as(usize, 2), s.dispatcher.notification_entries.items.len);
}
