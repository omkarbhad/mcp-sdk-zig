# mcp-sdk-zig

Native Zig SDK for the Model Context Protocol — wire types, transport-agnostic core, stdio and HTTP transports, server and client runtimes.

## Status

Pre-alpha. Module scaffolding and protocol types in progress. Not yet usable.

## Modules

| Module          | Purpose                                                            |
| --------------- | ------------------------------------------------------------------ |
| `mcp-schema`    | Protocol data types and JSON-RPC envelopes                         |
| `mcp`           | Core runtime: framing, request correlation, peer abstraction       |
| `mcp-async`     | Event loop, task manager, cancellation                             |
| `mcp-server`    | Server builder, capability registration, tool dispatch             |
| `mcp-client`    | Client builder, typed request methods, subscriptions               |
| `mcp-test`      | Fixtures, mock peers, conformance vectors                          |

## Build

```sh
zig build test
```

Requires Zig 0.16.0 or newer.

## License

MIT
