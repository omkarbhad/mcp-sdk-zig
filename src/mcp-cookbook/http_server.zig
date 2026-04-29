//! Long-running HTTP MCP server.
//!
//! Listens on the first free port at or above `--port` (default 47730),
//! prints the bound port to stdout, then serves until killed. Used by
//! `scripts/validate_http.sh` to drive curl tests against a real
//! process.
//!
//! Tools exposed:
//!   * `add` — sums two numbers (auto-derived schema via `defineTool`)
//!   * `noisy` — emits two log notifications + one progress notification
//!     before returning, exercising the SSE multi-frame path

const std = @import("std");
const mcp = @import("mcp");
const schema = @import("mcp-schema");
const mcp_async = @import("mcp-async");
const mcp_server = @import("mcp-server");
const mcp_macros = @import("mcp-macros");

const log = std.log.scoped(.http_server);

const AddTool = struct {
    pub const Params = struct { a: f64, b: f64 };
    pub const Result = struct { sum: f64 };

    fn invoke(_: *anyopaque, arena: std.mem.Allocator, args: ?schema.RawValue) !schema.CallToolResult {
        const a = (args orelse return error.MissingArguments).value;
        const p = try std.json.parseFromValueLeaky(Params, arena, a, .{ .ignore_unknown_fields = true });
        const text = try std.fmt.allocPrint(arena, "{d}", .{p.a + p.b});
        const blocks = try arena.alloc(schema.ContentBlock, 1);
        blocks[0] = .{ .text = .{ .text = text } };
        return .{ .content = blocks, .isError = false };
    }
};

const NoisyTool = struct {
    server: *mcp_server.Server,

    pub const Params = struct {};
    pub const Result = struct {};

    fn invoke(ctx: *anyopaque, arena: std.mem.Allocator, _: ?schema.RawValue) !schema.CallToolResult {
        const self: *NoisyTool = @ptrCast(@alignCast(ctx));
        try self.server.sendLog(.{
            .level = .info,
            .data = .{ .value = .{ .string = "step 1" } },
        });
        try self.server.sendLog(.{
            .level = .info,
            .data = .{ .value = .{ .string = "step 2" } },
        });
        try self.server.sendProgress(.{
            .progressToken = .{ .integer = 1 },
            .progress = 1.0,
            .total = 1.0,
        });
        const blocks = try arena.alloc(schema.ContentBlock, 1);
        blocks[0] = .{ .text = .{ .text = "done" } };
        return .{ .content = blocks, .isError = false };
    }
};

const SharedState = struct { server: *mcp_server.Server };

fn factory(ctx: *anyopaque, _: std.mem.Allocator, session_conn: *mcp.Connection) !mcp.Handler {
    const shared: *SharedState = @ptrCast(@alignCast(ctx));
    shared.server.bindConnection(session_conn);
    return shared.server.handler();
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var server = mcp_server.Server.init(gpa, .{
        .implementation = .{ .name = "mcp-http-server", .version = "0.1.0" },
        .capabilities = .{
            .tools = .{ .listChanged = false },
            .logging = .{ .value = .{ .object = .empty } },
        },
    });
    defer server.deinit();
    try server.registerBuiltins();

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var add_tool = AddTool{};
    try server.registerTool(
        try mcp_macros.defineTool(AddTool, arena.allocator(), .{
            .name = "add",
            .description = "Sum two numbers",
        }),
        &add_tool,
        AddTool.invoke,
    );

    var noisy_tool = NoisyTool{ .server = &server };
    try server.registerTool(
        try mcp_macros.defineTool(NoisyTool, arena.allocator(), .{
            .name = "noisy",
            .description = "Emits notifications then returns",
        }),
        &noisy_tool,
        NoisyTool.invoke,
    );

    var shared = SharedState{ .server = &server };
    const start_port: u16 = 47730;
    const initd = try mcp_async.StreamableHttpServer.initRetryPort(gpa, io, start_port, 64, &shared, factory);
    var http_server = initd.server;
    defer http_server.deinit();

    // Stdout: machine-readable port. Stderr: human log.
    var out = std.Io.File.stdout().writer(io, &.{});
    out.interface.print("{d}\n", .{initd.port}) catch {};
    out.interface.flush() catch {};

    log.info("listening on 127.0.0.1:{d}", .{initd.port});
    try http_server.serve();
}
