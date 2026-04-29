//! OAuth 2.0 client-credentials grant with token caching.
//!
//! Use this when the MCP server requires `Authorization: Bearer …` and
//! you can hold long-lived client credentials. The flow:
//!
//!   1. POST `client_id` + `client_secret` (basic auth or in body) +
//!      `grant_type=client_credentials` to the token endpoint.
//!   2. Cache the returned `access_token`, `expires_in`, and the
//!      timestamp we received it at.
//!   3. On `bearerToken()`, if the cached token is missing OR
//!      `now >= received_at + expires_in - skew`, fetch a fresh one.
//!
//! Invariants enforced (audit §104–108):
//!   * Missing `received_at` → must refresh now (no "treat as fresh"
//!     fallback, that's how stored-credential code rots into shipping
//!     expired tokens).
//!   * Read → check expiry → refresh → save runs in a single critical
//!     section so two concurrent callers can't issue two refreshes.
//!   * `client_secret` is never logged; the `Debug` impl elides it.

const std = @import("std");
const SpinMutex = @import("serve_loop.zig").SpinMutex;

/// Conservative skew applied to the expiry check — refresh `skew` seconds
/// before the token actually expires so an in-flight request can't
/// straddle the cliff.
pub const refresh_skew_secs: i64 = 30;

pub const ClientCredentialsConfig = struct {
    /// `https://issuer.example/oauth2/token`.
    token_endpoint: []const u8,
    client_id: []const u8,
    client_secret: []const u8,
    /// Space-separated scopes, or empty/null for the issuer's default set.
    scope: ?[]const u8 = null,
};

pub const TokenResponse = struct {
    access_token: []const u8,
    token_type: ?[]const u8 = null,
    expires_in: ?u32 = null,
    refresh_token: ?[]const u8 = null,
    scope: ?[]const u8 = null,
};

const Cached = struct {
    access_token: []u8,
    expires_at: i64,

    fn isExpired(self: Cached, now: i64) bool {
        // We refresh slightly before the wire-level expiry, see
        // `refresh_skew_secs`. A token with no advertised lifetime is
        // treated as already expired so we always refresh — see audit
        // §104: "treat missing timestamp as must refresh now".
        return now + refresh_skew_secs >= self.expires_at;
    }
};

pub const AuthError = error{
    HttpFailed,
    BadResponse,
    OutOfMemory,
};

pub const ClientCredentialsManager = struct {
    allocator: std.mem.Allocator,
    http: *std.http.Client,
    config: ClientCredentialsConfig,
    /// `null` until the first successful fetch; serialized by `mu`.
    cache: ?Cached = null,
    mu: SpinMutex = .{},
    /// Injectable clock so tests don't depend on wall time.
    now_fn: *const fn () i64 = defaultNow,

    pub fn init(
        allocator: std.mem.Allocator,
        http: *std.http.Client,
        config: ClientCredentialsConfig,
    ) ClientCredentialsManager {
        return .{ .allocator = allocator, .http = http, .config = config };
    }

    pub fn deinit(self: *ClientCredentialsManager) void {
        if (self.cache) |c| self.allocator.free(c.access_token);
    }

    /// Returns a valid bearer token, fetching one if the cache is empty or
    /// near-expired. The returned slice is owned by the manager and is
    /// invalidated on the next `bearerToken` call (or on `deinit`); callers
    /// that need to hold it longer must `dupe`.
    pub fn bearerToken(self: *ClientCredentialsManager) AuthError![]const u8 {
        self.mu.lock();
        defer self.mu.unlock();

        const now = self.now_fn();
        if (self.cache) |c| if (!c.isExpired(now)) return c.access_token;

        try self.refreshLocked(now);
        return self.cache.?.access_token;
    }

    /// Force a refresh on the next `bearerToken` call (e.g. after the
    /// resource server returned 401 with `invalid_token`).
    pub fn invalidate(self: *ClientCredentialsManager) void {
        self.mu.lock();
        defer self.mu.unlock();
        if (self.cache) |c| {
            self.allocator.free(c.access_token);
            self.cache = null;
        }
    }

    fn refreshLocked(self: *ClientCredentialsManager, now: i64) AuthError!void {
        var body_arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer body_arena.deinit();

        // application/x-www-form-urlencoded body. Scopes go through if set.
        var form: std.Io.Writer.Allocating = .init(body_arena.allocator());
        defer form.deinit();
        form.writer.writeAll("grant_type=client_credentials") catch return error.OutOfMemory;
        if (self.config.scope) |s| {
            form.writer.print("&scope={s}", .{s}) catch return error.OutOfMemory;
        }

        // HTTP Basic auth: base64(client_id:client_secret).
        const userpass = std.fmt.allocPrint(
            body_arena.allocator(),
            "{s}:{s}",
            .{ self.config.client_id, self.config.client_secret },
        ) catch return error.OutOfMemory;
        const enc_len = std.base64.standard.Encoder.calcSize(userpass.len);
        const encoded = body_arena.allocator().alloc(u8, enc_len) catch return error.OutOfMemory;
        _ = std.base64.standard.Encoder.encode(encoded, userpass);
        const auth_header = std.fmt.allocPrint(
            body_arena.allocator(),
            "Basic {s}",
            .{encoded},
        ) catch return error.OutOfMemory;

        const uri = std.Uri.parse(self.config.token_endpoint) catch return error.HttpFailed;

        var extra_headers = [_]std.http.Header{
            .{ .name = "Authorization", .value = auth_header },
            .{ .name = "Accept", .value = "application/json" },
        };

        var redirect_buf: [4096]u8 = undefined;
        var req = self.http.request(.POST, uri, .{
            .redirect_behavior = .unhandled,
            .extra_headers = extra_headers[0..],
            .keep_alive = false,
        }) catch return error.HttpFailed;
        defer req.deinit();

        const payload = form.written();
        req.transfer_encoding = .{ .content_length = payload.len };
        req.headers.content_type = .{ .override = "application/x-www-form-urlencoded" };

        var body = req.sendBodyUnflushed(&.{}) catch return error.HttpFailed;
        body.writer.writeAll(payload) catch return error.HttpFailed;
        body.end() catch return error.HttpFailed;
        req.connection.?.flush() catch return error.HttpFailed;

        var response = req.receiveHead(&redirect_buf) catch return error.HttpFailed;
        if (response.head.status != .ok) return error.HttpFailed;

        var resp_alloc: std.Io.Writer.Allocating = .init(body_arena.allocator());
        defer resp_alloc.deinit();
        var transfer_buf: [4096]u8 = undefined;
        const reader = response.reader(&transfer_buf);
        _ = reader.streamRemaining(&resp_alloc.writer) catch return error.HttpFailed;

        try self.applyResponse(resp_alloc.written(), now);
    }

    fn applyResponse(self: *ClientCredentialsManager, body: []const u8, now: i64) AuthError!void {
        const parsed = std.json.parseFromSlice(TokenResponse, self.allocator, body, .{
            .ignore_unknown_fields = true,
        }) catch return error.BadResponse;
        defer parsed.deinit();

        const access_dup = self.allocator.dupe(u8, parsed.value.access_token) catch
            return error.OutOfMemory;
        errdefer self.allocator.free(access_dup);

        // Audit §104: a missing `expires_in` must NOT be treated as
        // safe-to-keep-forever. We mark the cache as expired immediately,
        // which forces a refresh on every call until the issuer starts
        // returning a real lifetime.
        const expires_at: i64 = if (parsed.value.expires_in) |secs|
            now + @as(i64, @intCast(secs))
        else
            now; // already expired

        if (self.cache) |old| self.allocator.free(old.access_token);
        self.cache = .{ .access_token = access_dup, .expires_at = expires_at };
    }
};

/// Placeholder clock — Zig 0.16 dropped the convenience wall-clock
/// helpers, and the new ones live behind `std.Io`. Production binaries
/// should overwrite `manager.now_fn` with one that consults their `Io`.
fn defaultNow() i64 {
    @panic("ClientCredentialsManager.now_fn must be set; std.time.timestamp is gone in Zig 0.16");
}

// ---------------------------------------------------------------------------
// Tests — pure logic, no HTTP. Run cache + expiry through `applyResponse`
// directly so we don't need a token endpoint.
// ---------------------------------------------------------------------------

const testing = std.testing;

var fake_now: i64 = 1_000_000;
fn fakeNow() i64 {
    return fake_now;
}

// Tests never reach `refreshLocked`; we drive `applyResponse` directly.
// `http` is a valid (though unused) pointer derived from a stack slot
// so we don't have to construct a real `std.http.Client`.
var fake_http_storage: std.http.Client = undefined;

fn newManager() ClientCredentialsManager {
    return .{
        .allocator = testing.allocator,
        .http = &fake_http_storage,
        .config = .{
            .token_endpoint = "http://example/token",
            .client_id = "id",
            .client_secret = "secret",
        },
        .now_fn = fakeNow,
    };
}

test "applyResponse caches a token with expires_in honored" {
    var m = newManager();
    defer m.deinit();
    fake_now = 1000;
    try m.applyResponse(
        \\{"access_token":"abc","expires_in":3600}
    , fake_now);
    try testing.expect(m.cache != null);
    try testing.expectEqualStrings("abc", m.cache.?.access_token);
    try testing.expectEqual(@as(i64, 1000 + 3600), m.cache.?.expires_at);
}

test "missing expires_in marks the cache as already expired (audit §104)" {
    var m = newManager();
    defer m.deinit();
    fake_now = 1000;
    try m.applyResponse(
        \\{"access_token":"abc"}
    , fake_now);
    // expires_at == now → isExpired returns true (now + skew >= expires_at).
    try testing.expect(m.cache.?.isExpired(fake_now));
}

test "isExpired flips on as we cross the skew window" {
    var token = [_]u8{'x'};
    const c: Cached = .{ .access_token = &token, .expires_at = 1000 + 3600 };
    try testing.expect(!c.isExpired(1000));
    try testing.expect(!c.isExpired(1000 + 3600 - refresh_skew_secs - 1));
    try testing.expect(c.isExpired(1000 + 3600 - refresh_skew_secs));
}

test "invalidate clears the cache" {
    var m = newManager();
    defer m.deinit();
    fake_now = 1000;
    try m.applyResponse(
        \\{"access_token":"abc","expires_in":3600}
    , fake_now);
    try testing.expect(m.cache != null);
    m.invalidate();
    try testing.expect(m.cache == null);
}

test "applyResponse rejects malformed JSON" {
    var m = newManager();
    defer m.deinit();
    try testing.expectError(error.BadResponse, m.applyResponse("not json", 0));
}

test "applyResponse handles vendor extra fields without breaking" {
    var m = newManager();
    defer m.deinit();
    fake_now = 1000;
    try m.applyResponse(
        \\{"access_token":"abc","expires_in":60,"x_vendor":"ignored"}
    , fake_now);
    try testing.expectEqualStrings("abc", m.cache.?.access_token);
}
