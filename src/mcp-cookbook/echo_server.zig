//! Reference stdio server.
//!
//! Speaks JSON-RPC over stdin / stdout using `mcp_async.FileTransport`.
//! Exposes one tool — `echo` — which returns its `text` argument verbatim.
//!
//! Run with `zig build cookbook` and connect any MCP client (or pipe in a
//! handcrafted JSON-RPC stream). The loop terminates cleanly on EOF.

const std = @import("std");
const mcp = @import("mcp");
const schema = @import("mcp-schema");
const mcp_async = @import("mcp-async");
const mcp_server = @import("mcp-server");

const log = std.log.scoped(.echo_server);

const EchoTool = struct {
    invocations: u32 = 0,

    fn descriptor(arena: std.mem.Allocator) !schema.Tool {
        const schema_json = try std.json.parseFromSliceLeaky(
            std.json.Value,
            arena,
            \\{"type":"object","properties":{"text":{"type":"string"}},"required":["text"]}
        ,
            .{},
        );
        return .{
            .name = "echo",
            .description = "Echo back the provided text",
            .inputSchema = .{ .value = schema_json },
        };
    }

    fn invoke(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        arguments: ?schema.RawValue,
    ) !schema.CallToolResult {
        const self: *EchoTool = @ptrCast(@alignCast(ctx));
        self.invocations += 1;

        const Args = struct { text: []const u8 };
        const args = if (arguments) |a|
            try std.json.parseFromValueLeaky(Args, arena, a.value, .{ .ignore_unknown_fields = true })
        else
            return error.MissingArguments;

        const blocks = try arena.alloc(schema.ContentBlock, 1);
        blocks[0] = .{ .text = .{ .text = args.text } };
        return .{ .content = blocks, .isError = false };
    }
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    // Server state
    var server = mcp_server.Server.init(gpa, .{
        .implementation = .{ .name = "mcp-echo-server", .version = "0.1.0" },
        .capabilities = .{ .tools = .{ .listChanged = false } },
    });
    defer server.deinit();
    try server.registerBuiltins();

    var tool_arena = std.heap.ArenaAllocator.init(gpa);
    defer tool_arena.deinit();

    var echo_tool = EchoTool{};
    try server.registerTool(
        try EchoTool.descriptor(tool_arena.allocator()),
        &echo_tool,
        EchoTool.invoke,
    );

    // Stdio transport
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

    log.info("ready, awaiting frames on stdin", .{});

    // Pump loop. The audit (§132) wants per-frame errors to be recoverable
    // rather than session-fatal — only TransportClosed / TransportIo end
    // the loop.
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
            error.MalformedJson, error.InvalidEnvelope, error.UnknownResponseId => {
                // Already reported back to the peer; keep running.
                continue;
            },
            else => return err,
        };
    }
}
