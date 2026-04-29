# mcp-sdk-zig

Native Zig SDK for the Model Context Protocol — wire types, transport-agnostic core, stdio + child-process + streamable-HTTP transports, server and client runtimes, comptime tool macros.

Built on Zig 0.16.

## Status

Working surface (150 tests, three runnable cookbook binaries):

- Full schema: JSON-RPC envelopes, initialize handshake, tools, resources, prompts, content blocks, sampling, roots, elicitation, completion, subscriptions, resource templates, annotations, icons.
- Synchronous protocol core with arena-owning correlation and a parse-error / invalid-request taxonomy that reports back to the peer rather than dropping connections.
- Server with state-machine-guarded initialize, registries for tools / resources / prompts / templates / completion provider, server-emitted progress + logging notifications, `notifications/cancelled` handler with token registry, `logging/setLevel`.
- Client with typed methods for every standard request including `sampling/createMessage`, `roots/list`, `elicitation/create`.
- Threaded server runtime with reader thread + spinlock-guarded shared connection.
- Stdio + child-process transports; streamable HTTP client + server with session-id cookie.
- OAuth 2.0 client-credentials manager with token cache + bearer injection.
- Comptime JSON-Schema generator that derives `tools/list` shapes from Zig param structs.
- Wire-format conformance vectors pinning every tricky schema case.

Not yet built: SSE GET stream + replay cache, per-request task manager (handlers run on the I/O thread today), JWT / PKCE / dynamic registration, drain-on-close timeout.

## Modules

| Module          | Purpose                                                            |
| --------------- | ------------------------------------------------------------------ |
| `mcp-schema`    | Wire types and JSON-RPC envelopes                                  |
| `mcp`           | Framing, transport vtable, correlation, Connection pump, tokens    |
| `mcp-async`     | Stdio / child / HTTP transports, ServeLoop, OAuth                  |
| `mcp-server`    | Dispatcher, Server with initialize state and registries            |
| `mcp-client`    | Typed Client wrapper                                               |
| `mcp-macros`    | Comptime `defineTool` + JSON-Schema generator                      |
| `mcp-test`      | Memory pipes, conformance vectors, end-to-end suites               |
| `mcp-cookbook`  | Runnable example binaries                                          |

## Build

```sh
zig build test         # 150 tests across 7 modules
zig build cookbook     # build the example binaries
zig build install      # produce zig-out/bin/{echo-server,calc-server,http-smoke}
```

Requires Zig 0.16.0.

## Quick start — stdio server

```zig
const std = @import("std");
const mcp = @import("mcp");
const schema = @import("mcp-schema");
const mcp_async = @import("mcp-async");
const mcp_server = @import("mcp-server");
const mcp_macros = @import("mcp-macros");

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

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var server = mcp_server.Server.init(gpa, .{
        .implementation = .{ .name = "demo", .version = "0.1.0" },
        .capabilities = .{ .tools = .{ .listChanged = false } },
    });
    defer server.deinit();
    try server.registerBuiltins();

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var tool = AddTool{};
    const desc = try mcp_macros.defineTool(AddTool, arena.allocator(), .{ .name = "add" });
    try server.registerTool(desc, &tool, AddTool.invoke);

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

    while (true) {
        connection.pumpOne() catch |err| switch (err) {
            error.TransportClosed => return,
            error.MalformedJson, error.InvalidEnvelope, error.UnknownResponseId => continue,
            else => return err,
        };
    }
}
```

That binary speaks JSON-RPC over stdin / stdout. Pipe it a frame:

```sh
echo '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"x","version":"0"}}}' | zig-out/bin/calc-server
```

## Quick start — client over a child process

```zig
const child = try mcp_async.Child.spawn(gpa, io, .{
    .argv = &.{"./zig-out/bin/calc-server"},
});
defer child.deinit();

var correlation = mcp.CorrelationMap.init(gpa);
defer correlation.deinit();

const ClientHandler = struct {
    fn h(_: *@This()) mcp.Handler { return .{ .ptr = undefined, .vtable = &v }; }
    const v = mcp.Handler.VTable{ .on_request = onReq, .on_notification = onNote };
    fn onReq(_: *anyopaque, _: mcp.InboundRequest, _: std.mem.Allocator) mcp.Outcome {
        return .{ .err = .{ .code = -32601, .message = "no" } };
    }
    fn onNote(_: *anyopaque, _: mcp.InboundNotification) void {}
};
var ch = ClientHandler{};
var conn = mcp.connection.Connection.init(gpa, child.transport.transport(), &correlation, ch.h());
var client = mcp_client.Client.init(gpa, &conn, &correlation);

var init_resp = try client.initialize(
    .{ .name = "demo-client", .version = "0" },
    .{ .sampling = .{} },
);
defer init_resp.deinit();
try client.notifyInitialized();

var tools_resp = try client.listTools(null);
defer tools_resp.deinit();
// tools_resp.value.tools[0].name == "add"
```

## License

MIT
