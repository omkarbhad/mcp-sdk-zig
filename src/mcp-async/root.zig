//! mcp-async — runtime glue: file-backed transports, event loop, task
//! manager, cancellation. Anything that needs a real `std.Io` lives here so
//! the core `mcp` module stays test-friendly.

const std = @import("std");

pub const mcp = @import("mcp");

pub const file_transport = @import("file_transport.zig");
pub const FileTransport = file_transport.FileTransport;

pub const child = @import("child.zig");
pub const Child = child.Child;
pub const SpawnOptions = child.SpawnOptions;

pub const streamable_http_client = @import("streamable_http_client.zig");
pub const StreamableHttpClient = streamable_http_client.StreamableHttpClient;

pub const buffer_transport = @import("buffer_transport.zig");
pub const BufferTransport = buffer_transport.BufferTransport;

pub const streamable_http_server = @import("streamable_http_server.zig");
pub const StreamableHttpServer = streamable_http_server.StreamableHttpServer;

pub const auth = @import("auth.zig");
pub const ClientCredentialsManager = auth.ClientCredentialsManager;
pub const ClientCredentialsConfig = auth.ClientCredentialsConfig;

pub const pkce = @import("pkce.zig");
pub const PkcePair = pkce.PkcePair;
pub const RandomSource = pkce.RandomSource;
pub const RegistrationRequest = pkce.RegistrationRequest;
pub const RegistrationResponse = pkce.RegistrationResponse;

pub const jwt = @import("jwt.zig");
pub const Es256Key = jwt.Es256Key;
pub const JwtClaims = jwt.Claims;
pub const JwtSigner = jwt.Signer;

pub const auth_code_flow = @import("auth_code_flow.zig");
pub const AuthorizeUrlBuilder = auth_code_flow.AuthorizeUrlBuilder;
pub const Callback = auth_code_flow.Callback;
pub const TokenExchangeRequest = auth_code_flow.TokenExchangeRequest;
pub const RefreshRequest = auth_code_flow.RefreshRequest;
pub const TokenResponse = auth_code_flow.TokenResponse;

pub const websocket = @import("websocket.zig");
pub const WsServerTransport = websocket.ServerTransport;
pub const WsClientTransport = websocket.ClientTransport;

pub const sse = @import("sse.zig");
pub const SseEvent = sse.Event;
pub const SseParser = sse.Parser;

pub const sse_cache = @import("sse_cache.zig");
pub const SseCache = sse_cache.SseCache;

pub const serve_loop = @import("serve_loop.zig");
pub const ServeLoop = serve_loop.ServeLoop;
pub const SharedConnection = serve_loop.SharedConnection;
pub const SpinMutex = serve_loop.SpinMutex;

test {
    std.testing.refAllDecls(@This());
}
