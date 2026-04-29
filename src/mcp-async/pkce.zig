//! PKCE (Proof Key for Code Exchange, RFC 7636) and Dynamic Client
//! Registration (RFC 7591) helpers.
//!
//! PKCE: the client mints a high-entropy `code_verifier`, sends
//! `code_challenge = base64url(SHA-256(verifier))` plus
//! `code_challenge_method=S256` on `/authorize`, then proves possession
//! by sending the original verifier on the token exchange.
//!
//! Dynamic registration: POST a small JSON document to a
//! `registration_endpoint` and receive back a `client_id` (and optional
//! `client_secret`) the client can persist locally.
//!
//! Random source is injected because Zig 0.16 puts crypto-quality
//! randomness behind `std.Io`. Production binaries plug in
//! `io.fillRandom` (or similar); tests pass a deterministic stub.

const std = @import("std");

pub const RandomSource = struct {
    ctx: *anyopaque,
    fill_fn: *const fn (ctx: *anyopaque, buf: []u8) void,

    pub fn fill(self: RandomSource, buf: []u8) void {
        self.fill_fn(self.ctx, buf);
    }
};

/// 32 random bytes encoded as base64url-no-pad: produces a 43-byte
/// verifier, comfortably inside RFC 7636's 43..128 range.
pub const verifier_byte_len: usize = 32;

pub const PkcePair = struct {
    /// base64url-no-pad of the random bytes. Owned by `allocator`.
    verifier: []u8,
    /// base64url-no-pad of SHA-256(verifier). Owned by `allocator`.
    challenge: []u8,

    pub fn deinit(self: *PkcePair, allocator: std.mem.Allocator) void {
        allocator.free(self.verifier);
        allocator.free(self.challenge);
        self.* = undefined;
    }
};

/// Generate a fresh verifier + S256 challenge.
pub fn generatePair(
    allocator: std.mem.Allocator,
    rand: RandomSource,
) !PkcePair {
    var raw: [verifier_byte_len]u8 = undefined;
    rand.fill(&raw);

    const enc = std.base64.url_safe_no_pad.Encoder;

    const verifier_buf = try allocator.alloc(u8, enc.calcSize(raw.len));
    errdefer allocator.free(verifier_buf);
    _ = enc.encode(verifier_buf, &raw);

    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(verifier_buf, &digest, .{});

    const challenge_buf = try allocator.alloc(u8, enc.calcSize(digest.len));
    errdefer allocator.free(challenge_buf);
    _ = enc.encode(challenge_buf, &digest);

    return .{ .verifier = verifier_buf, .challenge = challenge_buf };
}

/// Validate a verifier against a known challenge — server-side helper.
/// Returns true iff `base64url(sha256(verifier)) == challenge`.
pub fn verifyChallenge(verifier: []const u8, challenge: []const u8) bool {
    const enc = std.base64.url_safe_no_pad.Encoder;
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(verifier, &digest, .{});

    var expected_buf: [64]u8 = undefined; // 43 bytes for 32-byte digest, with slack.
    const expected = expected_buf[0..enc.calcSize(digest.len)];
    _ = enc.encode(expected, &digest);

    return std.mem.eql(u8, expected, challenge);
}

// ---------------------------------------------------------------------------
// Dynamic client registration (RFC 7591)
// ---------------------------------------------------------------------------

pub const RegistrationRequest = struct {
    /// e.g. `["http://localhost:8080/callback"]`. Required for the
    /// authorization-code grant.
    redirect_uris: ?[]const []const u8 = null,
    /// e.g. `["authorization_code", "refresh_token"]`. Server picks
    /// defaults when null.
    grant_types: ?[]const []const u8 = null,
    /// e.g. `["code"]` for auth-code flow.
    response_types: ?[]const []const u8 = null,
    /// One of `none`, `client_secret_basic`, `client_secret_post`,
    /// `private_key_jwt`. MCP usually wants `none` (public client) or
    /// `client_secret_basic`.
    token_endpoint_auth_method: ?[]const u8 = null,
    /// Space-separated.
    scope: ?[]const u8 = null,
    /// Display name shown to the user during consent.
    client_name: ?[]const u8 = null,
};

pub const RegistrationResponse = struct {
    client_id: []const u8,
    client_secret: ?[]const u8 = null,
    /// Some servers echo back the values they accepted; we ignore
    /// fields we don't care about via `ignore_unknown_fields`.
    redirect_uris: ?[]const []const u8 = null,
    token_endpoint_auth_method: ?[]const u8 = null,
};

pub const RegistrationError = error{
    HttpFailed,
    BadResponse,
    OutOfMemory,
};

/// POST a `RegistrationRequest` to `registration_endpoint` and return
/// the parsed response. Caller owns the result and frees with the
/// `std.json.Parsed` returned.
pub fn registerClient(
    allocator: std.mem.Allocator,
    http: *std.http.Client,
    registration_endpoint: []const u8,
    request_body: RegistrationRequest,
) RegistrationError!std.json.Parsed(RegistrationResponse) {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();

    const body = std.json.Stringify.valueAlloc(arena.allocator(), request_body, .{
        .emit_null_optional_fields = false,
    }) catch return error.OutOfMemory;

    const uri = std.Uri.parse(registration_endpoint) catch return error.HttpFailed;
    var redirect_buf: [4096]u8 = undefined;

    var req = http.request(.POST, uri, .{
        .redirect_behavior = .unhandled,
        .keep_alive = false,
    }) catch return error.HttpFailed;
    defer req.deinit();

    req.transfer_encoding = .{ .content_length = body.len };
    req.headers.content_type = .{ .override = "application/json" };

    var send_body = req.sendBodyUnflushed(&.{}) catch return error.HttpFailed;
    send_body.writer.writeAll(body) catch return error.HttpFailed;
    send_body.end() catch return error.HttpFailed;
    req.connection.?.flush() catch return error.HttpFailed;

    var response = req.receiveHead(&redirect_buf) catch return error.HttpFailed;
    if (response.head.status != .ok and response.head.status != .created) return error.HttpFailed;

    var resp_alloc: std.Io.Writer.Allocating = .init(arena.allocator());
    defer resp_alloc.deinit();
    var transfer_buf: [4096]u8 = undefined;
    const reader = response.reader(&transfer_buf);
    _ = reader.streamRemaining(&resp_alloc.writer) catch return error.HttpFailed;

    return std.json.parseFromSlice(
        RegistrationResponse,
        allocator,
        resp_alloc.written(),
        .{ .ignore_unknown_fields = true },
    ) catch error.BadResponse;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

/// Deterministic stub: returns the byte `seed`, `seed+1`, `seed+2`, …
const StubRand = struct {
    seed: u8 = 0,

    fn fill(ctx: *anyopaque, buf: []u8) void {
        const self: *StubRand = @ptrCast(@alignCast(ctx));
        for (buf, 0..) |*b, i| b.* = self.seed +% @as(u8, @intCast(i));
    }

    fn source(self: *StubRand) RandomSource {
        return .{ .ctx = self, .fill_fn = fill };
    }
};

test "generatePair produces a 43-byte verifier and matching challenge" {
    var rng = StubRand{ .seed = 0 };
    var pair = try generatePair(testing.allocator, rng.source());
    defer pair.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 43), pair.verifier.len);
    try testing.expect(verifyChallenge(pair.verifier, pair.challenge));
}

test "verifyChallenge rejects mismatched verifier" {
    var rng = StubRand{ .seed = 1 };
    var pair = try generatePair(testing.allocator, rng.source());
    defer pair.deinit(testing.allocator);

    try testing.expect(!verifyChallenge("wrong-verifier", pair.challenge));
}

test "different seeds yield different verifiers" {
    var a = StubRand{ .seed = 0 };
    var b = StubRand{ .seed = 1 };
    var pair_a = try generatePair(testing.allocator, a.source());
    defer pair_a.deinit(testing.allocator);
    var pair_b = try generatePair(testing.allocator, b.source());
    defer pair_b.deinit(testing.allocator);

    try testing.expect(!std.mem.eql(u8, pair_a.verifier, pair_b.verifier));
    try testing.expect(!std.mem.eql(u8, pair_a.challenge, pair_b.challenge));
}

test "verifier uses the URL-safe base64 alphabet (no '+' or '/' or '=')" {
    var rng = StubRand{ .seed = 0xff };
    var pair = try generatePair(testing.allocator, rng.source());
    defer pair.deinit(testing.allocator);

    for (pair.verifier) |c| {
        try testing.expect(c != '+' and c != '/' and c != '=');
    }
    for (pair.challenge) |c| {
        try testing.expect(c != '+' and c != '/' and c != '=');
    }
}
