//! Minimal JWT producer.
//!
//! Used for OAuth `private_key_jwt` client authentication (RFC 7523):
//! sign a small claim set with the client's private key and POST it to
//! the token endpoint as `client_assertion`. Only ES256 (P-256 + SHA-256
//! per RFC 7518) is supported in v1; RS256 needs RSA which is heavier.
//!
//! Wire shape (3 dot-separated base64url-no-pad parts):
//!
//!   header.payload.signature
//!
//! Where `header = {"alg":"ES256","typ":"JWT","kid":...}` and the
//! signature is `r||s` (64 raw bytes), exactly how `EcdsaP256Sha256`
//! emits it.

const std = @import("std");

pub const ClientAssertionType: []const u8 =
    "urn:ietf:params:oauth:client-assertion-type:jwt-bearer";

/// Pluggable signer. The built-in `Es256Signer` covers ES256; users
/// who need RS256 / EdDSA / etc. plug in their own (e.g. via OpenSSL
/// FFI). The signer is given the canonical signing input
/// (`base64url(header) + "." + base64url(payload)`) and returns the
/// raw signature bytes — base64url-no-pad encoding is done by the
/// caller of `signCustom`.
pub const Signer = struct {
    ctx: *anyopaque,
    /// Algorithm identifier that goes into the JWT header (`alg`).
    /// Examples: "ES256", "RS256", "EdDSA".
    alg: []const u8,
    /// Optional `kid` for the header.
    kid: ?[]const u8 = null,
    sign_fn: *const fn (
        ctx: *anyopaque,
        allocator: std.mem.Allocator,
        signing_input: []const u8,
    ) anyerror![]u8,

    fn sign(self: Signer, allocator: std.mem.Allocator, signing_input: []const u8) ![]u8 {
        return self.sign_fn(self.ctx, allocator, signing_input);
    }
};

pub const Es256Key = struct {
    /// 32-byte raw private scalar (the standard P-256 secret key
    /// encoding). DER / PKCS#8 wrappers must be unwrapped first.
    secret: [32]u8,
    /// Optional JWK key id; placed in the JWT header so the issuer can
    /// pick the right verifier key.
    kid: ?[]const u8 = null,
};

/// Standard claims used for `private_key_jwt`. Anything else can be
/// added by the caller before serializing.
pub const Claims = struct {
    iss: []const u8,
    sub: []const u8,
    aud: []const u8,
    /// Issued-at — caller-supplied (Unix seconds).
    iat: i64,
    /// Expiry — caller-supplied (Unix seconds). Token endpoints
    /// usually demand <= 60s in the future.
    exp: i64,
    /// Unique-per-token nonce (RFC 7523 §3 SHOULD).
    jti: []const u8,
};

pub const SignError = error{
    OutOfMemory,
    InvalidKey,
    SignatureFailed,
};

/// Sign `claims` with `key`, returning the encoded compact JWT. Caller
/// owns the slice.
pub fn signEs256(
    allocator: std.mem.Allocator,
    key: Es256Key,
    claims: Claims,
) SignError![]u8 {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Header.
    const HeaderJwk = struct {
        alg: []const u8 = "ES256",
        typ: []const u8 = "JWT",
        kid: ?[]const u8 = null,
    };
    const header: HeaderJwk = .{ .kid = key.kid };
    const header_json = std.json.Stringify.valueAlloc(a, header, .{
        .emit_null_optional_fields = false,
    }) catch return error.OutOfMemory;
    const header_b64 = b64Url(a, header_json) catch return error.OutOfMemory;

    // Payload.
    const payload_json = std.json.Stringify.valueAlloc(a, claims, .{
        .emit_null_optional_fields = false,
    }) catch return error.OutOfMemory;
    const payload_b64 = b64Url(a, payload_json) catch return error.OutOfMemory;

    // Signing input is `header.payload`.
    const signing_input = std.fmt.allocPrint(a, "{s}.{s}", .{ header_b64, payload_b64 }) catch
        return error.OutOfMemory;

    const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
    const sk = Ecdsa.SecretKey.fromBytes(key.secret) catch return error.InvalidKey;
    const kp = Ecdsa.KeyPair.fromSecretKey(sk) catch return error.InvalidKey;
    // Deterministic signing (noise = null) so callers don't need an Io
    // instance just to mint a token. Spec-compliant per RFC 6979.
    const sig = kp.sign(signing_input, null) catch return error.SignatureFailed;
    const sig_bytes = sig.toBytes();
    const sig_b64 = b64Url(a, &sig_bytes) catch return error.OutOfMemory;

    return std.fmt.allocPrint(allocator, "{s}.{s}.{s}", .{ header_b64, payload_b64, sig_b64 }) catch
        error.OutOfMemory;
}

fn b64Url(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    const enc = std.base64.url_safe_no_pad.Encoder;
    const out = try allocator.alloc(u8, enc.calcSize(input.len));
    _ = enc.encode(out, input);
    return out;
}

/// Sign with a user-supplied `Signer`. Use this for RS256, EdDSA, or
/// any algorithm not built in. The signer's `alg` and `kid` fields go
/// into the header.
pub fn signCustom(
    allocator: std.mem.Allocator,
    signer: Signer,
    claims: Claims,
) ![]u8 {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const Header = struct {
        alg: []const u8,
        typ: []const u8 = "JWT",
        kid: ?[]const u8 = null,
    };
    const header: Header = .{ .alg = signer.alg, .kid = signer.kid };
    const header_json = try std.json.Stringify.valueAlloc(a, header, .{
        .emit_null_optional_fields = false,
    });
    const header_b64 = try b64Url(a, header_json);

    const payload_json = try std.json.Stringify.valueAlloc(a, claims, .{
        .emit_null_optional_fields = false,
    });
    const payload_b64 = try b64Url(a, payload_json);

    const signing_input = try std.fmt.allocPrint(a, "{s}.{s}", .{ header_b64, payload_b64 });
    const sig_bytes = try signer.sign(a, signing_input);
    const sig_b64 = try b64Url(a, sig_bytes);

    return std.fmt.allocPrint(allocator, "{s}.{s}.{s}", .{ header_b64, payload_b64, sig_b64 });
}

// ---------------------------------------------------------------------------
// Tests — sign a token with a fixed key and verify the structure +
// signature with the matching public key.
// ---------------------------------------------------------------------------

const testing = std.testing;

test "signEs256 produces a parseable three-part token" {
    // Fixed secret seed → deterministic key pair → deterministic
    // signature. Picked so the secret-scalar reduction stays canonical.
    var seed: [32]u8 = undefined;
    @memset(&seed, 0x42);
    const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
    const kp = try Ecdsa.KeyPair.generateDeterministic(seed);

    const key = Es256Key{ .secret = kp.secret_key.toBytes(), .kid = "k1" };
    const claims = Claims{
        .iss = "client-id",
        .sub = "client-id",
        .aud = "https://issuer.example/oauth2/token",
        .iat = 1_700_000_000,
        .exp = 1_700_000_300,
        .jti = "abc123",
    };

    const token = try signEs256(testing.allocator, key, claims);
    defer testing.allocator.free(token);

    // Three dot-separated parts.
    var part_count: usize = 0;
    for (token) |c| {
        if (c == '.') part_count += 1;
    }
    try testing.expectEqual(@as(usize, 2), part_count);

    // Header decodes to the expected algorithm + kid.
    const dot1 = std.mem.indexOfScalar(u8, token, '.').?;
    const header_b64 = token[0..dot1];
    var header_buf: [256]u8 = undefined;
    const dec = std.base64.url_safe_no_pad.Decoder;
    const decoded_len = try dec.calcSizeForSlice(header_b64);
    try dec.decode(header_buf[0..decoded_len], header_b64);
    try testing.expect(std.mem.indexOf(u8, header_buf[0..decoded_len], "ES256") != null);
    try testing.expect(std.mem.indexOf(u8, header_buf[0..decoded_len], "k1") != null);
}

test "signEs256 verifies against the matching public key" {
    var seed: [32]u8 = undefined;
    @memset(&seed, 0x07);
    const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
    const kp = try Ecdsa.KeyPair.generateDeterministic(seed);

    const key = Es256Key{ .secret = kp.secret_key.toBytes() };
    const claims = Claims{
        .iss = "x",
        .sub = "x",
        .aud = "y",
        .iat = 1_000,
        .exp = 1_300,
        .jti = "n1",
    };
    const token = try signEs256(testing.allocator, key, claims);
    defer testing.allocator.free(token);

    const dot1 = std.mem.indexOfScalar(u8, token, '.').?;
    const dot2 = dot1 + 1 + std.mem.indexOfScalar(u8, token[dot1 + 1 ..], '.').?;

    const signing_input = token[0..dot2];
    const sig_b64 = token[dot2 + 1 ..];

    var sig_bytes: [Ecdsa.Signature.encoded_length]u8 = undefined;
    const dec = std.base64.url_safe_no_pad.Decoder;
    const decoded_len = try dec.calcSizeForSlice(sig_b64);
    try testing.expectEqual(sig_bytes.len, decoded_len);
    try dec.decode(&sig_bytes, sig_b64);
    const sig = Ecdsa.Signature.fromBytes(sig_bytes);

    var verifier = try sig.verifier(kp.public_key);
    verifier.update(signing_input);
    try verifier.verify();
}

test "signEs256 emits a different token for different claims" {
    var seed: [32]u8 = undefined;
    @memset(&seed, 0x11);
    const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
    const kp = try Ecdsa.KeyPair.generateDeterministic(seed);

    const key = Es256Key{ .secret = kp.secret_key.toBytes() };
    const claims_a = Claims{
        .iss = "a",
        .sub = "a",
        .aud = "z",
        .iat = 1_000,
        .exp = 1_300,
        .jti = "1",
    };
    const claims_b = Claims{
        .iss = "a",
        .sub = "a",
        .aud = "z",
        .iat = 1_000,
        .exp = 1_300,
        .jti = "2", // only the nonce differs
    };

    const t_a = try signEs256(testing.allocator, key, claims_a);
    defer testing.allocator.free(t_a);
    const t_b = try signEs256(testing.allocator, key, claims_b);
    defer testing.allocator.free(t_b);
    try testing.expect(!std.mem.eql(u8, t_a, t_b));
}
