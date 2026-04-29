//! End-to-end resources/list + resources/read + prompts/list + prompts/get
//! against the high-level Server, driven by the high-level Client over a
//! MemoryPipe.

const std = @import("std");
const mcp = @import("mcp");
const schema = @import("mcp-schema");
const mcp_server = @import("mcp-server");
const mcp_client = @import("mcp-client");
const MemoryPipe = @import("memory_pipe.zig").MemoryPipe;

const testing = std.testing;

const StaticResource = struct {
    body: []const u8,

    fn descriptor() schema.Resource {
        return .{
            .uri = "mcp://test/hello.txt",
            .name = "hello",
            .mimeType = "text/plain",
        };
    }

    fn read(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        uri: []const u8,
    ) !schema.ReadResourceResult {
        const self: *StaticResource = @ptrCast(@alignCast(ctx));
        const arr = try arena.alloc(schema.ResourceContents, 1);
        arr[0] = .{ .text = .{ .uri = uri, .text = self.body, .mimeType = "text/plain" } };
        return .{ .contents = arr };
    }
};

const GreetPrompt = struct {
    fn descriptor(arena: std.mem.Allocator) !schema.Prompt {
        const args = try arena.alloc(schema.PromptArgument, 1);
        args[0] = .{ .name = "name", .required = true };
        return .{
            .name = "greet",
            .description = "Greet someone by name",
            .arguments = args,
        };
    }

    fn get(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        arguments: ?std.json.Value,
    ) !schema.GetPromptResult {
        _ = ctx;
        const args = arguments orelse return error.MissingArguments;
        if (args != .object) return error.InvalidArguments;
        const name_v = args.object.get("name") orelse return error.MissingArguments;
        if (name_v != .string) return error.InvalidArguments;

        const text = try std.fmt.allocPrint(arena, "Hello, {s}!", .{name_v.string});
        const messages = try arena.alloc(schema.PromptMessage, 1);
        messages[0] = .{
            .role = .user,
            .content = .{ .text = .{ .text = text } },
        };
        return .{ .messages = messages };
    }
};

const ClientHandler = struct {
    fn h(self: *@This()) mcp.Handler {
        return .{ .ptr = self, .vtable = &v };
    }
    const v = mcp.Handler.VTable{
        .on_request = onReq,
        .on_notification = onNote,
    };
    fn onReq(_: *anyopaque, _: mcp.InboundRequest, _: std.mem.Allocator) mcp.Outcome {
        return .{ .err = .{ .code = schema.@"error".internal_error, .message = "no" } };
    }
    fn onNote(_: *anyopaque, _: mcp.InboundNotification) void {}
};

const Driver = struct {
    server_conn: *mcp.Connection,
    fn step(self: *Driver) !void {
        self.server_conn.pumpOne() catch |err| switch (err) {
            error.TransportClosed => {},
            else => return err,
        };
    }
};

fn driveCall(comptime Result: type, client: *mcp_client.Client, driver: *Driver, method: []const u8, params: anytype) !mcp_client.Response(Result) {
    const id = blk: {
        var send_arena = std.heap.ArenaAllocator.init(client.allocator);
        defer send_arena.deinit();
        const params_value: ?schema.RawValue = if (@TypeOf(params) == @TypeOf(null))
            null
        else inner: {
            const bytes = try std.json.Stringify.valueAlloc(send_arena.allocator(), params, .{ .emit_null_optional_fields = false });
            const parsed = try std.json.parseFromSliceLeaky(std.json.Value, send_arena.allocator(), bytes, .{});
            break :inner schema.RawValue{ .value = parsed };
        };
        break :blk try client.connection.sendRequest(method, params_value);
    };
    while (true) {
        if (client.correlation.take(id)) |*slot| {
            var owned = slot.*;
            switch (owned.outcome) {
                .err => {
                    owned.deinit();
                    return error.PeerError;
                },
                .result => |r| {
                    const v = try std.json.parseFromValueLeaky(Result, owned.arena.allocator(), r.value, .{ .ignore_unknown_fields = true });
                    return mcp_client.Response(Result){ .arena = owned.arena, .value = v };
                },
            }
        }
        try driver.step();
        client.connection.pumpOne() catch |err| switch (err) {
            error.MalformedJson, error.InvalidEnvelope, error.UnknownResponseId => continue,
            else => return err,
        };
    }
}

test "resources and prompts round-trip end-to-end" {
    const alloc = testing.allocator;

    var pipe = MemoryPipe.init(alloc);
    defer pipe.deinit();
    var a = pipe.endA();
    var b = pipe.endB();

    var server = mcp_server.Server.init(alloc, .{
        .implementation = .{ .name = "test-server", .version = "0.0.1" },
        .capabilities = .{
            .resources = .{ .listChanged = false },
            .prompts = .{ .listChanged = false },
        },
    });
    defer server.deinit();
    try server.registerBuiltins();

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();

    var resource = StaticResource{ .body = "hi from resource" };
    try server.registerResource(StaticResource.descriptor(), &resource, StaticResource.read);

    var prompt_holder = struct {}{};
    try server.registerPrompt(try GreetPrompt.descriptor(arena.allocator()), &prompt_holder, GreetPrompt.get);

    var server_corr = mcp.CorrelationMap.init(alloc);
    defer server_corr.deinit();
    var server_conn = mcp.connection.Connection.init(alloc, b.transport(), &server_corr, server.handler());

    var client_corr = mcp.CorrelationMap.init(alloc);
    defer client_corr.deinit();
    var client_handler = ClientHandler{};
    var client_conn = mcp.connection.Connection.init(alloc, a.transport(), &client_corr, client_handler.h());
    var client = mcp_client.Client.init(alloc, &client_conn, &client_corr);

    var driver = Driver{ .server_conn = &server_conn };

    // 1. handshake
    var init_resp = try driveCall(schema.InitializeResult, &client, &driver, "initialize",
        schema.InitializeRequestParams{
            .protocolVersion = schema.ProtocolVersion.latest,
            .capabilities = .{},
            .clientInfo = .{ .name = "test-client", .version = "0" },
        });
    defer init_resp.deinit();
    try client.notifyInitialized();
    try driver.step();

    // 2. resources/list returns the static resource
    var list_resp = try driveCall(schema.ListResourcesResult, &client, &driver, "resources/list", null);
    defer list_resp.deinit();
    try testing.expectEqual(@as(usize, 1), list_resp.value.resources.len);
    try testing.expectEqualStrings("mcp://test/hello.txt", list_resp.value.resources[0].uri);

    // 3. resources/read returns the body
    var read_resp = try driveCall(schema.ReadResourceResult, &client, &driver, "resources/read",
        schema.ReadResourceRequestParams{ .uri = "mcp://test/hello.txt" });
    defer read_resp.deinit();
    try testing.expectEqual(@as(usize, 1), read_resp.value.contents.len);
    try testing.expect(read_resp.value.contents[0] == .text);
    try testing.expectEqualStrings("hi from resource", read_resp.value.contents[0].text.text);

    // 4. prompts/list returns the greet prompt
    var lp_resp = try driveCall(schema.ListPromptsResult, &client, &driver, "prompts/list", null);
    defer lp_resp.deinit();
    try testing.expectEqual(@as(usize, 1), lp_resp.value.prompts.len);
    try testing.expectEqualStrings("greet", lp_resp.value.prompts[0].name);

    // 5. prompts/get returns the rendered message
    var args_obj: std.json.ObjectMap = .empty;
    defer args_obj.deinit(arena.allocator());
    try args_obj.put(arena.allocator(), "name", .{ .string = "world" });

    var gp_resp = try driveCall(schema.GetPromptResult, &client, &driver, "prompts/get",
        schema.GetPromptRequestParams{ .name = "greet", .arguments = .{ .object = args_obj } });
    defer gp_resp.deinit();
    try testing.expectEqual(@as(usize, 1), gp_resp.value.messages.len);
    try testing.expect(gp_resp.value.messages[0].content == .text);
    try testing.expectEqualStrings("Hello, world!", gp_resp.value.messages[0].content.text.text);
}
