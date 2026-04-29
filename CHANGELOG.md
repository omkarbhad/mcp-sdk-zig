# Changelog

## 0.1.0 — 2026-04-29

First release. Functional MCP SDK for Zig 0.16, covering stdio, child-process, streamable HTTP (with SSE + session replay), and WebSocket transports, plus the full server/client surface and OAuth.

### Added

**Wire types** (`mcp-schema`)
- JSON-RPC 2.0 envelopes (request, notification, response, error)
- Initialize handshake (`InitializeRequestParams`, `InitializeResult`, capabilities)
- Tools, resources, prompts, content blocks
- Sampling, roots, elicitation
- Completion (`completion/complete` with `Reference` discriminator)
- Subscriptions, resource templates
- Notifications: `cancelled`, `progress`, `logging/message`, `resources/updated`, list-changed for tools/resources/prompts/roots
- Annotations, icons, tool annotations, tool execution metadata
- Typed `Meta` (`_meta` carrier) with key accessors
- Full typed `elicitation_schema`: string (with format / length), number, integer, boolean, single-select + multi-select enums in titled and untitled forms, top-level `ElicitationSchema` with builder

**Protocol core** (`mcp`)
- Newline-delimited JSON framer with explicit error taxonomy (EOF / malformed / oversize)
- Transport vtable + frame encoder
- Request-id correlation map with arena ownership and abandon/double-complete protection
- `Connection` pump with optional `Sync` hook for thread-safe writers
- Cancellation token tree
- Per-request task manager with worker pool, drain-on-shutdown, queue-full → inline fallback

**Transports** (`mcp-async`)
- File transport (stdio + arbitrary file pairs)
- Child-process transport
- Streamable HTTP client + server with `Mcp-Session-Id` round-tripping
- Multi-frame SSE responses with monotonic event ids
- SSE replay cache with `Last-Event-ID` resume and explicit "before cache front" error (audit §90)
- GET endpoint with long-poll
- WebSocket: server adapter over `std.http.Server.WebSocket`, client with full RFC 6455 handshake, masked frames, fragmented message reassembly, auto-pong
- `StreamableHttpServer.initRetryPort` for robust port acquisition
- `BufferTransport` adapter for HTTP-to-Connection bridging
- `ServeLoop` reader thread with drain timeout, `SharedConnection` thread-safe wrapper, `SpinMutex`

**Auth** (`mcp-async`)
- OAuth 2.0 client-credentials manager with token cache and bearer injection
- PKCE S256 helpers
- Dynamic client registration (RFC 7591)
- ES256 JWT signer with pluggable `Signer` interface for RS256 / EdDSA / external signers
- Authorization-code flow: URL builder, localhost callback listener, token exchange, refresh-token grant

**Server runtime** (`mcp-server`)
- Method dispatcher with typed handlers (`Params` / `Result` types)
- `Server` with state machine, registries for tools / resources / prompts / templates / completion provider
- Cancellation token registry (`acquireToken` / `releaseToken`)
- Outbound notification helpers: `sendProgress`, `sendLog`, `notifyResourceUpdated`, `notifyToolsListChanged`, `notifyResourcesListChanged`, `notifyPromptsListChanged`
- `bindConnection` to wire the server's outbound channel through any `Connection`

**Client runtime** (`mcp-client`)
- Typed methods covering every standard request: `initialize`, `listTools`, `callTool`, `listResources`, `readResource`, `subscribeResource`, `unsubscribeResource`, `listResourceTemplates`, `listPrompts`, `getPrompt`, `complete`, `setLogLevel`, `ping`, `createMessage`, `listRoots`, `createElicitation`, plus generic `request` / `notify`
- `PeerError` capture for typed wire errors

**Macros** (`mcp-macros`)
- Comptime `defineTool` that auto-derives JSON Schema from a Zig `Params` struct (string, number, integer, boolean, slice, optional, enum)

**Cookbook + tests**
- 184 unit tests across 7 modules
- 22 wire-format conformance vectors
- End-to-end tests: handshake, resources, prompts, concurrent serve, in-flight cancellation
- 6 cookbook binaries: `echo-server`, `calc-server`, `http-smoke`, `sse-smoke`, `http-server`, `ws-smoke`
- `zig build cookbook-test` runs the smoke binaries
- `zig build validate-http` runs `scripts/validate_http.sh` (21 curl assertions against a real server)

### Not in 0.1
- Real condvar-backed long-poll (Zig 0.16 stdlib has no `std.Thread.Mutex`/`Condition`/`Futex` outside `std.Io`)
- Unix socket transport
- RS256 JWT (no RSA in 0.16 stdlib; pluggable `Signer` lets users plug their own)
- Optional `zio` backend for high-concurrency HTTP/SSE (defer to consumers)

[0.1.0]: https://github.com/MagnovaAI/mcp-sdk-zig/releases/tag/v0.1.0
