//! Versioned encrypted envelope. No Secret Service, file or login integration.
//! V1 uses only libsodium's established Argon2id and XChaCha20-Poly1305 APIs.
//! Callers must keep the password and any returned plaintext out of logs and
//! must not publish an update until the current envelope has authenticated.
const std = @import("std");
const secured = @import("../network/secure_allocator.zig").allocator;

const sodium = struct {
    extern "c" fn sodium_init() c_int;
    extern "c" fn randombytes_buf(buffer: [*]u8, size: usize) void;
    extern "c" fn crypto_pwhash_alg_argon2id13() c_int;
    extern "c" fn crypto_pwhash(out: [*]u8, out_len: c_ulonglong, password: [*]const u8, password_len: c_ulonglong, salt: [*]const u8, operations: c_ulonglong, memory: usize, algorithm: c_int) c_int;
    extern "c" fn crypto_aead_xchacha20poly1305_ietf_encrypt(out: [*]u8, out_len: *c_ulonglong, plaintext: [*]const u8, plaintext_len: c_ulonglong, aad: [*]const u8, aad_len: c_ulonglong, secret_nonce: ?[*]const u8, nonce: [*]const u8, key: [*]const u8) c_int;
    extern "c" fn crypto_aead_xchacha20poly1305_ietf_decrypt(out: [*]u8, out_len: *c_ulonglong, secret_nonce: ?[*]u8, ciphertext: [*]const u8, ciphertext_len: c_ulonglong, aad: [*]const u8, aad_len: c_ulonglong, nonce: [*]const u8, key: [*]const u8) c_int;
};

const magic = "REDIVLT\x01";
const key_size = 32;
const salt_size = 16;
const nonce_size = 24;
const tag_size = 16;
// V1 fixes these parameters. Files cannot ask a reader to spend more memory
// or CPU, or substitute a weaker KDF. Parameter changes need a new format.
const kdf_operations = 3;
const kdf_memory = 64 * 1024 * 1024;
pub const max_password_bytes = 1024;
pub const max_payload_bytes = 1024 * 1024;
const salt_start = magic.len;
const wrap_nonce_start = salt_start + salt_size;
const wrapped_key_start = wrap_nonce_start + nonce_size;
const body_nonce_start = wrapped_key_start + key_size + tag_size;
const body_start = body_nonce_start + nonce_size;
const min_envelope_bytes = body_start + tag_size;
pub const max_envelope_bytes = min_envelope_bytes + max_payload_bytes;

fn initSodium() !void {
    if (sodium.sodium_init() < 0) return error.CryptoUnavailable;
}

fn derive(password: []const u8, salt: []const u8) !*[key_size]u8 {
    if (password.len == 0 or password.len > max_password_bytes) return error.InvalidPassphraseLength;
    std.debug.assert(salt.len == salt_size);
    const key = try secured.create([key_size]u8);
    errdefer secured.destroy(key);
    if (sodium.crypto_pwhash(key, key_size, password.ptr, password.len, salt.ptr, kdf_operations, kdf_memory, sodium.crypto_pwhash_alg_argon2id13()) != 0)
        return error.KeyDerivationFailed;
    return key;
}

fn encrypt(out: []u8, plaintext: []const u8, aad: []const u8, nonce: []const u8, key: *const [key_size]u8) !void {
    std.debug.assert(out.len == plaintext.len + tag_size and nonce.len == nonce_size);
    var written: c_ulonglong = 0;
    if (sodium.crypto_aead_xchacha20poly1305_ietf_encrypt(out.ptr, &written, plaintext.ptr, plaintext.len, aad.ptr, aad.len, null, nonce.ptr, key) != 0 or written != out.len)
        return error.EncryptionFailed;
}

fn decrypt(out: []u8, ciphertext: []const u8, aad: []const u8, nonce: []const u8, key: *const [key_size]u8) !void {
    std.debug.assert(ciphertext.len == out.len + tag_size and nonce.len == nonce_size);
    var written: c_ulonglong = 0;
    if (sodium.crypto_aead_xchacha20poly1305_ietf_decrypt(out.ptr, &written, null, ciphertext.ptr, ciphertext.len, aad.ptr, aad.len, nonce.ptr, key) != 0 or written != out.len)
        return error.AuthenticationFailed;
}

/// Owns a page-locked data key. Move only; do not copy.
pub const Vault = struct {
    wrapped_header: [body_nonce_start]u8,
    key: *[key_size]u8,

    pub fn create(password: []const u8) !Vault {
        try initSodium();
        var header: [body_nonce_start]u8 = undefined;
        @memcpy(header[0..magic.len], magic);
        sodium.randombytes_buf(header[salt_start..wrapped_key_start], salt_size + nonce_size);
        const wrap_key = try derive(password, header[salt_start..wrap_nonce_start]);
        defer secured.destroy(wrap_key);
        const key = try secured.create([key_size]u8);
        errdefer secured.destroy(key);
        sodium.randombytes_buf(key, key_size);
        try encrypt(header[wrapped_key_start..], key, header[0..wrapped_key_start], header[wrap_nonce_start..wrapped_key_start], wrap_key);
        return .{ .wrapped_header = header, .key = key };
    }

    pub fn deinit(self: *Vault) void {
        secured.destroy(self.key);
        self.* = undefined;
    }

    /// Seals a new snapshot with a fresh body nonce. The caller owns only
    /// ciphertext; this operates without retaining or reusing the password.
    pub fn seal(self: *const Vault, allocator: std.mem.Allocator, plaintext: []const u8) ![]u8 {
        if (plaintext.len > max_payload_bytes) return error.PayloadTooLarge;
        const out = try allocator.alloc(u8, min_envelope_bytes + plaintext.len);
        errdefer allocator.free(out);
        @memcpy(out[0..body_nonce_start], &self.wrapped_header);
        sodium.randombytes_buf(out[body_nonce_start..body_start], nonce_size);
        try encrypt(out[body_start..], plaintext, out[0..body_start], out[body_nonce_start..body_start], self.key);
        return out;
    }
};

pub const Opened = struct {
    vault: Vault,
    plaintext: []u8,

    pub fn deinit(self: *Opened) void {
        secured.free(self.plaintext);
        self.vault.deinit();
        self.* = undefined;
    }
};

/// Does not return the unlocked key until both tags have been verified.
pub fn open(envelope: []const u8, password: []const u8) !Opened {
    if (envelope.len < min_envelope_bytes or envelope.len > max_envelope_bytes) return error.InvalidEnvelope;
    if (!std.mem.eql(u8, envelope[0..magic.len], magic)) return error.UnsupportedEnvelope;
    try initSodium();
    const wrap_key = try derive(password, envelope[salt_start..wrap_nonce_start]);
    defer secured.destroy(wrap_key);
    const key = try secured.create([key_size]u8);
    errdefer secured.destroy(key);
    try decrypt(key, envelope[wrapped_key_start..body_nonce_start], envelope[0..wrapped_key_start], envelope[wrap_nonce_start..wrapped_key_start], wrap_key);
    const plaintext = try secured.alloc(u8, envelope.len - min_envelope_bytes);
    errdefer secured.free(plaintext);
    try decrypt(plaintext, envelope[body_start..], envelope[0..body_start], envelope[body_nonce_start..body_start], key);
    return .{ .vault = .{ .wrapped_header = envelope[0..body_nonce_start].*, .key = key }, .plaintext = plaintext };
}

test "snapshot can be unlocked and updated without keeping passphrase" {
    const a = std.testing.allocator;
    const password = "synthetic passphrase only";
    const first = "fixture\x00record";
    var created = try Vault.create(password);
    defer created.deinit();
    const sealed = try created.seal(a, first);
    defer a.free(sealed);
    try std.testing.expect(std.mem.indexOf(u8, sealed, first) == null);
    var opened = try open(sealed, password);
    defer opened.deinit();
    try std.testing.expectEqualStrings(first, opened.plaintext);
    const update = try opened.vault.seal(a, first);
    defer a.free(update);
    try std.testing.expect(!std.mem.eql(u8, sealed[body_nonce_start..body_start], update[body_nonce_start..body_start]));
    var reopened = try open(update, password);
    defer reopened.deinit();
    try std.testing.expectEqualStrings(first, reopened.plaintext);
}

test "wrong passphrase and changed authenticated bytes return no plaintext" {
    const a = std.testing.allocator;
    const password = "synthetic passphrase only";
    var vault = try Vault.create(password);
    defer vault.deinit();
    const sealed = try vault.seal(a, "fixture");
    defer a.free(sealed);
    try std.testing.expectError(error.AuthenticationFailed, open(sealed, "wrong fixture passphrase"));
    for ([_]usize{ salt_start, wrapped_key_start, body_nonce_start, body_start, sealed.len - 1 }) |offset| {
        sealed[offset] ^= 1;
        try std.testing.expectError(error.AuthenticationFailed, open(sealed, password));
        sealed[offset] ^= 1;
    }
}

test "invalid envelopes are rejected before expensive work" {
    try std.testing.expectError(error.InvalidEnvelope, open("truncated", "fixture"));
    var header: [min_envelope_bytes]u8 = @splat(0);
    @memcpy(header[0..magic.len], magic);
    header[magic.len - 1] = 2;
    try std.testing.expectError(error.UnsupportedEnvelope, open(&header, "fixture"));
    try std.testing.expectError(error.InvalidPassphraseLength, Vault.create(""));
}

test "empty vault can be sealed and opened" {
    const a = std.testing.allocator;
    var vault = try Vault.create("synthetic empty vault");
    defer vault.deinit();
    const sealed = try vault.seal(a, "");
    defer a.free(sealed);
    try std.testing.expectEqual(min_envelope_bytes, sealed.len);
    var opened = try open(sealed, "synthetic empty vault");
    defer opened.deinit();
    try std.testing.expectEqual(@as(usize, 0), opened.plaintext.len);
}
