//! Calculator stdio server — demos `mcp_macros.defineTool` so the user
//! never touches JSON Schema by hand.
//!
//! Run with `zig build cookbook` and pipe JSON-RPC frames to it. The
//! `add` tool's input schema is auto-derived from `AddTool.Params`.

const std = @import("std");
const mcp = @import("mcp");
const schema = @import("mcp-schema");
const mcp_async = @import("mcp-async");
const mcp_server = @import("mcp-server");
const mcp_macros = @import("mcp-macros");

const log = std.log.scoped(.calc_server);

const AddTool = struct {
    invocations: u32 = 0,

    pub const Params = struct {
        a: f64,
        b: f64,
    };

    pub const Result = struct { sum: f64 };

    fn invoke(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        arguments: ?schema.RawValue,
    ) !schema.CallToolResult {
        const self: *AddTool = @ptrCast(@alignCast(ctx));
        self.invocations += 1;

        const args_v = (arguments orelse return error.MissingArguments).value;
        const args = try std.json.parseFromValueLeaky(Params, arena, args_v, .{ .ignore_unknown_fields = true });

        const sum = args.a + args.b;
        const text = try std.fmt.allocPrint(arena, "{d}", .{sum});
        const blocks = try arena.alloc(schema.ContentBlock, 1);
        blocks[0] = .{ .text = .{ .text = text } };
        return .{ .content = blocks, .isError = false };
    }
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var server = mcp_server.Server.init(gpa, .{
        .implementation = .{ .name = "mcp-calc-server", .version = "0.1.0" },
        .capabilities = .{ .tools = .{ .listChanged = false } },
    });
    defer server.deinit();
    try server.registerBuiltins();

    var tool_arena = std.heap.ArenaAllocator.init(gpa);
    defer tool_arena.deinit();

    var add = AddTool{};
    const desc = try mcp_macros.defineTool(AddTool, tool_arena.allocator(), .{
        .name = "add",
        .description = "Add two numbers and return the sum",
    });
    try server.registerTool(desc, &add, AddTool.invoke);

    var transport = mcp_async.FileTransport.initStdio(gpa, io);
    defer transport.deinit();

    var correlation = mcp.CorrelationMap.init(gpa);
    defer correlation.deinit();

    var connection = mcp.connection.Connection.init(
        gpa,
        transport.transport(),
        &correlation,
        server.handler(),
    );
    server.bindConnection(&connection);

    log.info("ready, awaiting frames on stdin", .{});

    while (true) {
        connection.pumpOne() catch |err| switch (err) {
            error.TransportClosed => {
                log.info("peer closed, exiting", .{});
                return;
            },
            error.TransportIo => {
                log.err("transport I/O failure, exiting", .{});
                return err;
            },
            error.MalformedJson, error.InvalidEnvelope, error.UnknownResponseId => continue,
            else => return err,
        };
    }
}
