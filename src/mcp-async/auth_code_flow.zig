//! OAuth 2.1 Authorization Code flow with PKCE and a localhost
//! callback listener.
//!
//! The full sequence:
//!
//!   1. Generate a PKCE pair (`code_verifier` + `code_challenge`).
//!   2. Build the authorize URL — caller opens it in the user's browser.
//!   3. A localhost listener accepts ONE inbound GET on the redirect URI,
//!      reads the `code` (and optional `state`) from the query string,
//!      replies with a small HTML "you can close this tab" page, then
//!      exits.
//!   4. POST the code + verifier to the token endpoint, receive
//!      `access_token` (and optionally `refresh_token`).
//!   5. Optional: refresh-token grant to keep the session alive without
//!      re-prompting.

const std = @import("std");
const pkce_mod = @import("pkce.zig");

pub const AuthorizeUrlBuilder = struct {
    authorize_endpoint: []const u8,
    client_id: []const u8,
    redirect_uri: []const u8,
    scope: ?[]const u8 = null,
    state: ?[]const u8 = null,
    code_challenge: []const u8,
    /// Always "S256" today; included so a v2 can swap to a future
    /// challenge method without breaking callers.
    code_challenge_method: []const u8 = "S256",

    pub fn build(self: AuthorizeUrlBuilder, allocator: std.mem.Allocator) ![]u8 {
        var buf: std.Io.Writer.Allocating = .init(allocator);
        defer buf.deinit();
        try buf.writer.print(
            "{s}?response_type=code&client_id={s}&redirect_uri={s}&code_challenge={s}&code_challenge_method={s}",
            .{
                self.authorize_endpoint,
                self.client_id,
                self.redirect_uri,
                self.code_challenge,
                self.code_challenge_method,
            },
        );
        if (self.scope) |s| try buf.writer.print("&scope={s}", .{s});
        if (self.state) |st| try buf.writer.print("&state={s}", .{st});
        return allocator.dupe(u8, buf.written());
    }
};

/// Captured callback. `code` is the authorization code; `state` echoes
/// back what we sent (caller validates it matches).
pub const Callback = struct {
    code: []u8,
    state: ?[]u8,

    pub fn deinit(self: *Callback, allocator: std.mem.Allocator) void {
        allocator.free(self.code);
        if (self.state) |s| allocator.free(s);
        self.* = undefined;
    }
};

pub const ListenerError = error{
    BindFailed,
    AcceptFailed,
    ParseFailed,
    Timeout,
    OutOfMemory,
};

/// Listens on `127.0.0.1:port` for exactly one GET, parses
/// `?code=...&state=...` from the query string, and returns. The
/// browser sees a tiny success page so the user knows to come back.
///
/// `port` must match the redirect URI registered with the issuer.
pub fn awaitCallback(
    allocator: std.mem.Allocator,
    io: std.Io,
    port: u16,
) ListenerError!Callback {
    const addr: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(port) };
    var listener = std.Io.net.IpAddress.listen(&addr, io, .{ .mode = .stream }) catch
        return error.BindFailed;
    defer listener.deinit(io);

    var stream = listener.accept(io) catch return error.AcceptFailed;
    defer stream.close(io);

    var read_buf: [16 * 1024]u8 = undefined;
    var write_buf: [4096]u8 = undefined;
    var stream_reader = stream.reader(io, &read_buf);
    var stream_writer = stream.writer(io, &write_buf);
    var http_server = std.http.Server.init(&stream_reader.interface, &stream_writer.interface);

    var req = http_server.receiveHead() catch return error.ParseFailed;

    // Parse `?code=...&state=...` out of the request target.
    const target = req.head.target;
    const q_start = std.mem.indexOfScalar(u8, target, '?') orelse return error.ParseFailed;
    const query = target[q_start + 1 ..];

    var code_value: ?[]u8 = null;
    var state_value: ?[]u8 = null;
    errdefer if (code_value) |c| allocator.free(c);
    errdefer if (state_value) |s| allocator.free(s);

    var pair_iter = std.mem.splitScalar(u8, query, '&');
    while (pair_iter.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        const key = pair[0..eq];
        const raw_value = pair[eq + 1 ..];
        const decoded = urlDecode(allocator, raw_value) catch return error.OutOfMemory;
        if (std.mem.eql(u8, key, "code")) {
            code_value = decoded;
        } else if (std.mem.eql(u8, key, "state")) {
            state_value = decoded;
        } else {
            allocator.free(decoded);
        }
    }

    const code = code_value orelse return error.ParseFailed;

    // Reply with a small HTML page so the user knows it worked.
    const html: []const u8 =
        \\<!DOCTYPE html><html><body><p>Authorization complete. You can close this tab.</p></body></html>
    ;
    req.respond(html, .{
        .status = .ok,
        .keep_alive = false,
        .extra_headers = &.{
            .{ .name = "Content-Type", .value = "text/html; charset=utf-8" },
        },
    }) catch return error.AcceptFailed;

    return .{ .code = code, .state = state_value };
}

fn urlDecode(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var buf = try allocator.alloc(u8, input.len);
    errdefer allocator.free(buf);
    var write: usize = 0;
    var i: usize = 0;
    while (i < input.len) {
        const c = input[i];
        if (c == '+') {
            buf[write] = ' ';
            write += 1;
            i += 1;
        } else if (c == '%' and i + 2 < input.len) {
            const hi = std.fmt.charToDigit(input[i + 1], 16) catch return error.InvalidUrl;
            const lo = std.fmt.charToDigit(input[i + 2], 16) catch return error.InvalidUrl;
            buf[write] = (hi << 4) | lo;
            write += 1;
            i += 3;
        } else {
            buf[write] = c;
            write += 1;
            i += 1;
        }
    }
    return allocator.realloc(buf, write);
}

pub const TokenExchangeRequest = struct {
    token_endpoint: []const u8,
    client_id: []const u8,
    /// Public clients omit `client_secret`. Confidential clients send
    /// it (HTTP Basic in `auth.zig` style, but the auth-code grant
    /// allows it in the body too — we use the body form for
    /// simplicity).
    client_secret: ?[]const u8 = null,
    code: []const u8,
    redirect_uri: []const u8,
    code_verifier: []const u8,
};

pub const RefreshRequest = struct {
    token_endpoint: []const u8,
    client_id: []const u8,
    client_secret: ?[]const u8 = null,
    refresh_token: []const u8,
};

pub const TokenResponse = struct {
    access_token: []const u8,
    token_type: ?[]const u8 = null,
    expires_in: ?u32 = null,
    refresh_token: ?[]const u8 = null,
    scope: ?[]const u8 = null,
};

pub const ExchangeError = error{
    HttpFailed,
    BadResponse,
    OutOfMemory,
};

pub fn exchangeCode(
    allocator: std.mem.Allocator,
    http: *std.http.Client,
    req: TokenExchangeRequest,
) ExchangeError!std.json.Parsed(TokenResponse) {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();

    var form: std.Io.Writer.Allocating = .init(arena.allocator());
    defer form.deinit();
    form.writer.print(
        "grant_type=authorization_code&code={s}&redirect_uri={s}&client_id={s}&code_verifier={s}",
        .{ req.code, req.redirect_uri, req.client_id, req.code_verifier },
    ) catch return error.OutOfMemory;
    if (req.client_secret) |cs| {
        form.writer.print("&client_secret={s}", .{cs}) catch return error.OutOfMemory;
    }

    return postForm(allocator, http, req.token_endpoint, form.written());
}

pub fn refreshToken(
    allocator: std.mem.Allocator,
    http: *std.http.Client,
    req: RefreshRequest,
) ExchangeError!std.json.Parsed(TokenResponse) {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();

    var form: std.Io.Writer.Allocating = .init(arena.allocator());
    defer form.deinit();
    form.writer.print(
        "grant_type=refresh_token&refresh_token={s}&client_id={s}",
        .{ req.refresh_token, req.client_id },
    ) catch return error.OutOfMemory;
    if (req.client_secret) |cs| {
        form.writer.print("&client_secret={s}", .{cs}) catch return error.OutOfMemory;
    }

    return postForm(allocator, http, req.token_endpoint, form.written());
}

fn postForm(
    allocator: std.mem.Allocator,
    http: *std.http.Client,
    endpoint: []const u8,
    body: []const u8,
) ExchangeError!std.json.Parsed(TokenResponse) {
    const uri = std.Uri.parse(endpoint) catch return error.HttpFailed;
    var redirect_buf: [4096]u8 = undefined;

    var http_req = http.request(.POST, uri, .{
        .redirect_behavior = .unhandled,
        .keep_alive = false,
    }) catch return error.HttpFailed;
    defer http_req.deinit();

    http_req.transfer_encoding = .{ .content_length = body.len };
    http_req.headers.content_type = .{ .override = "application/x-www-form-urlencoded" };

    var send_body = http_req.sendBodyUnflushed(&.{}) catch return error.HttpFailed;
    send_body.writer.writeAll(body) catch return error.HttpFailed;
    send_body.end() catch return error.HttpFailed;
    http_req.connection.?.flush() catch return error.HttpFailed;

    var response = http_req.receiveHead(&redirect_buf) catch return error.HttpFailed;
    if (response.head.status != .ok) return error.HttpFailed;

    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var resp_alloc: std.Io.Writer.Allocating = .init(arena.allocator());
    defer resp_alloc.deinit();
    var transfer_buf: [4096]u8 = undefined;
    const reader = response.reader(&transfer_buf);
    _ = reader.streamRemaining(&resp_alloc.writer) catch return error.HttpFailed;

    return std.json.parseFromSlice(
        TokenResponse,
        allocator,
        resp_alloc.written(),
        .{ .ignore_unknown_fields = true },
    ) catch error.BadResponse;
}

// ---------------------------------------------------------------------------
// Tests — pure logic (URL building, query parsing, decode). The
// network paths need a real Io and are exercised by integration code.
// ---------------------------------------------------------------------------

const testing = std.testing;

test "AuthorizeUrlBuilder produces a well-formed URL" {
    const builder: AuthorizeUrlBuilder = .{
        .authorize_endpoint = "https://issuer.example/oauth/authorize",
        .client_id = "client-123",
        .redirect_uri = "http://localhost:8910/callback",
        .scope = "read",
        .state = "xyz",
        .code_challenge = "abc-challenge",
    };
    const url = try builder.build(testing.allocator);
    defer testing.allocator.free(url);

    try testing.expect(std.mem.indexOf(u8, url, "response_type=code") != null);
    try testing.expect(std.mem.indexOf(u8, url, "client_id=client-123") != null);
    try testing.expect(std.mem.indexOf(u8, url, "redirect_uri=http://localhost:8910/callback") != null);
    try testing.expect(std.mem.indexOf(u8, url, "code_challenge=abc-challenge") != null);
    try testing.expect(std.mem.indexOf(u8, url, "code_challenge_method=S256") != null);
    try testing.expect(std.mem.indexOf(u8, url, "scope=read") != null);
    try testing.expect(std.mem.indexOf(u8, url, "state=xyz") != null);
}

test "AuthorizeUrlBuilder omits absent optional params" {
    const builder: AuthorizeUrlBuilder = .{
        .authorize_endpoint = "https://x/auth",
        .client_id = "c",
        .redirect_uri = "http://localhost/cb",
        .code_challenge = "ch",
    };
    const url = try builder.build(testing.allocator);
    defer testing.allocator.free(url);
    try testing.expect(std.mem.indexOf(u8, url, "scope") == null);
    try testing.expect(std.mem.indexOf(u8, url, "state") == null);
}

test "urlDecode handles percent-encoding and plus" {
    const out = try urlDecode(testing.allocator, "hello%20world+%2B");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("hello world +", out);
}

test "urlDecode passes plain text through" {
    const out = try urlDecode(testing.allocator, "abc123");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("abc123", out);
}
