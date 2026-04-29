# mcp-sdk-zig — implementation status

Snapshot of what's shipped, what's deferred, and where the audit-flagged
correctness items landed. Update this file when surface changes.

## Tests

- `zig build test` — 184 tests across 7 modules, deterministic.
- `zig build cookbook-test` — runs the four self-asserting smoke binaries:
  - `http-smoke` (HTTP request/response over a real loopback socket)
  - `sse-smoke` (multi-frame SSE response with notifications)
  - `echo-server` / `calc-server` (stdin EOF → clean exit)
- `zig build validate-http` — spawns `http-server` and drives it with
  21 curl assertions covering session id, content-type negotiation,
  multi-frame SSE shape, error paths (404 unknown session, 405 bad
  method, 400 empty body, JSON-RPC -32700 on malformed JSON), and GET
  long-poll. Catches wire-format regressions in-process tests can't see.
- `zig build install` — produces
  `zig-out/bin/{echo-server,calc-server,http-smoke,sse-smoke,http-server}`.

## Module surface

| Module        | Files | Highlights                                                    |
| ------------- | ----- | ------------------------------------------------------------- |
| `mcp-schema`  | 13    | rpc envelopes, errors, version, capabilities, initialize, content, tool, resource, prompt, sampling, roots, elicitation, completion, notifications, metadata |
| `mcp`         | 6     | framer, transport vtable + frame encoder, correlation map, Connection pump, cancellation tokens, task manager |
| `mcp-async`   | 11    | FileTransport, Child (subprocess), ServeLoop + SharedConnection, BufferTransport, StreamableHttpClient + StreamableHttpServer, SSE parser + cache, OAuth client-credentials, PKCE + dynamic registration, ES256 JWT |
| `mcp-server`  | 2     | Dispatcher, Server with state machine + tools/resources/prompts/templates/completion registries + cancellation token registry + outbound notification helpers |
| `mcp-client`  | 1     | Typed Client with every standard method                       |
| `mcp-macros`  | 1     | Comptime `defineTool` + JSON-Schema generator                 |
| `mcp-test`    | 8     | Memory pipes, conformance vectors, end-to-end suites          |

## Original 12-step plan

| #  | Item | Status |
|----|------|--------|
| 1  | Cancellation tokens + `notifications/cancelled` | ✅ |
| 2  | Progress + logging notifications + `logging/setLevel` | ✅ |
| 3  | Sampling + roots + elicitation request types | ✅ |
| 4  | Subscriptions + resource templates + completion | ✅ |
| 5  | Annotations + Icons + ToolAnnotations + ToolExecution | ✅ |
| 6  | Child-process transport | ✅ |
| 7  | Comptime tool macros | ✅ |
| 8  | HTTP client + server | ✅ |
| 9  | OAuth (client-credentials + PKCE + dynamic reg + ES256 JWT) | ✅ |
| 10 | Conformance vectors | ✅ (22 tests) |
| 11 | README + STATUS | ✅ |
| 12 | SSE | ✅ (parser, cache, multi-frame responses, GET long-poll) |

## Audit checklist

| Item | Status |
|------|--------|
| §40 cancellation token tree | ✅ atomic-bool tree with parent links |
| §41 drain-on-close | ✅ `ServeLoop.stopWithDrain` waits for task-manager pendingCount → 0 |
| §43 task manager | ✅ fixed worker pool, queue-full → inline fallback, drain on shutdown |
| §90 SSE replay cache | ✅ `LastEventIdBeforeCacheFront` error instead of saturating-sub silent drop |
| §95 decoder error taxonomy | ✅ EOF / Malformed / Oversize distinct |
| §96 unknown method → -32601, not session-fatal | ✅ |
| §102 cancelled-request response invariant | ✅ |
| §104–108 OAuth invariants | ✅ missing `expires_in` treated as already-expired; single critical section around read+check+refresh+save |
| §111 double-timeout race | N/A (single cancellation primitive) |
| §113 ID overflow | ✅ `max_int_id = i64.maxInt` |
| §117 ping during handshake | ✅ |
| §120 CR/LF normalization | ✅ |
| §128 writer side never via borrowed pointer | ✅ all writers go through Connection's Sync hook |
| §132 distinct error taxonomy | ✅ |

## End-to-end coverage

The cancellation/concurrency story is proven by `mcp-test/cancel_in_flight.zig`:

1. Server runs a `Connection` with a `TaskManager` and a `ServeLoop` reader thread.
2. A "slow" tool registers a token under the request id and spins.
3. Client sends `tools/call` then immediately sends `notifications/cancelled`.
4. The reader thread parses the cancel notification while the worker thread
   is still spinning, flips the token, and the handler returns
   `isError=true`.

5/5 deterministic over stress runs.

## Knowingly deferred

- *(closed)* **HTTP server validation against curl.** `zig build
  validate-http` now spawns `http-server` and drives it with 21 curl
  assertions. The first run found a real bug: `req.respond` panics on
  PUT/DELETE without `Content-Length` because `discardBody` asserts a
  known body length. Fixed by passing `keep_alive = false` on the 405
  / 400 paths so the connection closes cleanly rather than reusing.
  External-SDK cross-testing (mcp-rust-sdk client, wrk) is still TODO.
- *(closed)* **Pluggable JWT signer.** Built-in ES256 still ships; for
  RS256 / EdDSA / etc. callers supply their own `jwt.Signer` (algorithm
  identifier + sign callback). Zig 0.16 stdlib has no RSA, so RS256
  needs an external dep — the signer interface lets users plug one in
  without forking this SDK.
- *(closed)* **Authorization-code flow.** `auth_code_flow.zig` ships
  `AuthorizeUrlBuilder` (URL construction with PKCE), `awaitCallback`
  (one-shot localhost listener that captures `code`/`state` from the
  redirect), `exchangeCode` (POST to token endpoint with verifier),
  and `refreshToken` (refresh-token grant).
- *(closed)* **WebSocket transport.** Server side wraps
  `std.http.Server.WebSocket` from `respondWebSocket`. Client side
  does its own RFC 6455 handshake (Sec-WebSocket-Key/-Accept SHA-1
  validation), sends masked frames per §5.3, and handles fragmented
  messages + auto-pong on inbound pings.
- **GET long-poll uses spin-wait.** A real condvar needs `std.Io`'s
  futex. The bounded spin (50M iterations, ~tens of ms) is correct but
  CPU-busy on idle long-polls; once `std.Thread.Mutex` lands or we
  thread `Io` through, switch to a futex.
- **Reading the bound port back.** When `port = 0` is passed,
  `std.Io.net` doesn't expose the OS-assigned port publicly in 0.16, so
  callers can't ask "what did I bind to?". The cookbook binaries work
  around this with `StreamableHttpServer.initRetryPort(start, max)`
  which retries adjacent ports on `AddressInUse` — robust against TIME_WAIT
  collisions and prior-run leftovers. A direct readback would still be
  cleaner once stdlib exposes it.
- **`std.time.timestamp` placeholder in `auth.zig`.** Production
  binaries must overwrite `now_fn` with a clock backed by their `Io`.
- *(closed)* **Typed `Meta`.** `_meta` carrier is now a typed wrapper
  with `getString` / `getInt` / `has` accessors instead of opaque
  `RawValue`, plus pass-through serde for unknown keys.
- *(closed)* **Full `elicitation_schema` typed surface.** Mirrors
  rmcp's `model/elicitation_schema.rs`: `StringSchema` (with format,
  length), `NumberSchema` / `IntegerSchema` (with min/max/default),
  `BooleanSchema`, single-select + multi-select enums in titled
  (oneOf/anyOf with const+title pairs) and untitled forms, top-level
  `ElicitationSchema` with property entries, plus a `Builder` for
  ergonomic construction.
- **Real condvar long-poll** is BLOCKED: Zig 0.16 stdlib has no
  `std.Thread.Mutex` / `Condition` / `Futex` — they all moved to
  `std.Io`. Pulling `std.Io` into core breaks the layer boundary, and
  the spin-wait we have is correct (just CPU-busy on idle long-polls).
  Wait for stdlib.
- *(closed)* **Tools/resources/prompts list-changed helpers.**
  `Server.notifyToolsListChanged` / `notifyResourcesListChanged` /
  `notifyPromptsListChanged` emit the spec'd no-param notifications;
  callers wire them in after dynamic registry mutations.

## Repo layout

```
build.zig           Module graph + cookbook + cookbook-test + test
build.zig.zon       .mcp package
LICENSE             MIT
README.md           Quick-start + module table
STATUS.md           This file
src/
  mcp-schema/       Wire types
  mcp/              Protocol core
  mcp-async/        I/O, transports, OAuth, SSE
  mcp-server/       Server runtime
  mcp-client/       Client runtime
  mcp-macros/       Comptime helpers
  mcp-test/         Test fixtures + suites
  mcp-cookbook/     Runnable example binaries
```

## How to extend

- **Add a new request method to the server**: write a handler struct
  with `pub const Params`, `pub const Result`, `pub fn handle`, then
  `dispatcher.registerRequest(method, Handler, &instance)`. See
  `Server.registerBuiltins` in `mcp-server/server.zig` for the pattern.
- **Add a new notification**: same shape but `Result` is omitted and
  use `registerNotification`.
- **Add a typed client convenience method**: append to `Client` in
  `mcp-client/client.zig` — one-liner around `self.request(Result, method, params)`.
- **Add a tool with auto-derived schema**: `mcp_macros.defineTool(YourTool, arena, .{ .name = "..." })`. The handler's
  `Params` struct becomes the JSON Schema.
