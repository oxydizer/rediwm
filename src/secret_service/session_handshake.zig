//! Legacy interoperable Secret Service negotiation, with no plaintext fallback.
//! The vault encryption is independent; this protocol is not post-quantum
//! or authenticated against an active intermediary. No bus endpoint yet.
const std = @import("std");
const secure = @import("../network/secure_allocator.zig").allocator;
const registry = @import("session_registry.zig");

pub const algorithm = "dh-ietf1024-sha256-aes128-cbc-pkcs7";
pub const public_size = 128;
pub const key_size = registry.key_size;

extern "c" fn rediwm_secret_handshake_create(public: *[public_size]u8) ?*anyopaque;
extern "c" fn rediwm_secret_handshake_destroy(private: *anyopaque) void;
extern "c" fn rediwm_secret_handshake_derive(private: *anyopaque, peer: [*]const u8, len: usize, shared: *[public_size]u8, output: *[key_size]u8) c_int;

const Ephemeral = struct {
    private: *anyopaque,
    public: [public_size]u8,

    fn create() !Ephemeral {
        var public: [public_size]u8 = undefined;
        const private = rediwm_secret_handshake_create(&public) orelse return error.CryptoUnavailable;
        return .{ .private = private, .public = public };
    }

    fn deinit(self: *Ephemeral) void {
        rediwm_secret_handshake_destroy(self.private);
        self.* = undefined;
    }

    fn derive(self: *const Ephemeral, peer: []const u8) !*[key_size]u8 {
        if (peer.len == 0 or peer.len > public_size) return error.InvalidPublicKey;
        const shared = try secure.create([public_size]u8);
        defer secure.destroy(shared);
        const key = try secure.create([key_size]u8);
        errdefer secure.destroy(key);
        if (rediwm_secret_handshake_derive(self.private, peer.ptr, peer.len, shared, key) != 1)
            return error.NegotiationFailed;
        return key;
    }
};

/// Move only. Key is stored in a page-locked allocation and must be released.
pub const Negotiated = struct {
    public: [public_size]u8,
    key: *[key_size]u8,

    pub fn deinit(self: *Negotiated) void {
        secure.destroy(self.key);
        self.* = undefined;
    }
};

pub fn normalizePublic(peer: []const u8) ![]const u8 {
    if (peer.len == 0) return error.InvalidPublicKey;
    if (peer.len <= public_size) return peer;
    // GnuTLS raw MPI export uses a single sign octet when the most
    // significant bit is set. It is still the same unsigned 1024-bit key.
    if (peer.len == public_size + 1 and peer[0] == 0 and peer[1] & 0x80 != 0)
        return peer[1..];
    return error.InvalidPublicKey;
}

pub fn negotiate(peer: []const u8) !Negotiated {
    const public = try normalizePublic(peer);
    var local = try Ephemeral.create();
    defer local.deinit();
    return .{ .public = local.public, .key = try local.derive(public) };
}

test "GnuTLS sign-padded public key represents the same validated group member" {
    // 2^1023 is a public, deterministic member of the generator-2 subgroup.
    var padded: [public_size + 1]u8 = @splat(0);
    padded[1] = 0x80;
    try std.testing.expectEqualSlices(u8, padded[1..], try normalizePublic(&padded));
    var result = try negotiate(&padded);
    defer result.deinit();
    var canonical = try negotiate(padded[1..]);
    defer canonical.deinit();
    padded[1] = 0x7f;
    try std.testing.expectError(error.InvalidPublicKey, negotiate(&padded));
    padded[0] = 1;
    padded[1] = 0x80;
    try std.testing.expectError(error.InvalidPublicKey, negotiate(&padded));
}

test "independent ephemeral peers agree on the same session key" {
    var a = try Ephemeral.create();
    defer a.deinit();
    var b = try negotiate(&a.public);
    defer b.deinit();
    const a_key = try a.derive(&b.public);
    defer secure.destroy(a_key);
    try std.testing.expectEqualSlices(u8, a_key, b.key);
    var other = try negotiate(&a.public);
    defer other.deinit();
    try std.testing.expect(!std.mem.eql(u8, &b.public, &other.public));
    try std.testing.expect(!std.mem.eql(u8, b.key, other.key));
}

test "invalid or oversized public values never produce a session key" {
    try std.testing.expectError(error.InvalidPublicKey, negotiate(&.{}));
    const oversized: [public_size + 1]u8 = @splat(0xff);
    try std.testing.expectError(error.InvalidPublicKey, negotiate(&oversized));
    try std.testing.expectError(error.NegotiationFailed, negotiate(&.{0}));
    try std.testing.expectError(error.NegotiationFailed, negotiate(&.{1}));
    // Five is in range, but is not in the RFC2409 group’s prime-order subgroup.
    try std.testing.expectError(error.NegotiationFailed, negotiate(&.{5}));
    const outside_group: [public_size]u8 = @splat(0xff);
    try std.testing.expectError(error.NegotiationFailed, negotiate(&outside_group));
}

test "synthetic generator peer matches independent padded HKDF calculation" {
    // This deliberately non-secret test peer uses exponent one: its shared
    // value is exactly the server's fixed-width public value. This checks
    // padding and HKDF against Zig's independent implementation.
    var result = try negotiate(&.{2});
    defer result.deinit();
    const hkdf = std.crypto.kdf.hkdf.HkdfSha256;
    const salt: [32]u8 = @splat(0);
    const prk = hkdf.extract(&salt, &result.public);
    var expected: [key_size]u8 = undefined;
    hkdf.expand(&expected, "", prk);
    try std.testing.expectEqualSlices(u8, &expected, result.key);
}
