//! Isolated encrypted value framing for the legacy Secret Service protocol.
//! No bus access, secret store access or plaintext fallback. CBC does not
//! authenticate the message; never treat successful decoding as authorization.
const std = @import("std");
const secure = @import("../network/secure_allocator.zig").allocator;
const sessions = @import("session_registry.zig");
const records = @import("vault_records.zig");

pub const block_size = 16;
pub const max_plaintext = records.max_value;

extern "c" fn rediwm_session_encrypt(key: *const [sessions.key_size]u8, plaintext: [*]const u8, length: usize, iv: *[block_size]u8, ciphertext: [*]u8, capacity: usize) c_int;
extern "c" fn rediwm_session_decrypt(key: *const [sessions.key_size]u8, iv: *const [block_size]u8, ciphertext: [*]const u8, length: usize, plaintext: [*]u8, capacity: usize, written: *usize) c_int;

pub const Encrypted = struct {
    iv: [block_size]u8,
    bytes: []u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *Encrypted) void {
        self.allocator.free(self.bytes);
        self.* = undefined;
    }
};

/// Owns a locked allocation. Only the first len bytes are valid; free the
/// complete allocation so padding and library scratch bytes are also wiped.
pub const Plaintext = struct {
    storage: []u8,
    len: usize,

    pub fn value(self: *const Plaintext) []const u8 {
        return self.storage[0..self.len];
    }

    pub fn deinit(self: *Plaintext) void {
        secure.free(self.storage);
        self.* = undefined;
    }
};

pub fn encrypt(allocator: std.mem.Allocator, key: *const [sessions.key_size]u8, plaintext: []const u8) !Encrypted {
    if (plaintext.len > max_plaintext) return error.ValueTooLarge;
    const ciphertext = try allocator.alloc(u8, (plaintext.len / block_size + 1) * block_size);
    errdefer allocator.free(ciphertext);
    var iv: [block_size]u8 = undefined;
    if (rediwm_session_encrypt(key, plaintext.ptr, plaintext.len, &iv, ciphertext.ptr, ciphertext.len) != 1)
        return error.EncryptionFailed;
    return .{ .iv = iv, .bytes = ciphertext, .allocator = allocator };
}

/// No plaintext is returned on malformed input. The daemon must collapse all
/// ciphertext/padding failures to a single error before exposing this API.
pub fn decrypt(key: *const [sessions.key_size]u8, iv: []const u8, ciphertext: []const u8) !Plaintext {
    if (iv.len != block_size or ciphertext.len < block_size or ciphertext.len > max_plaintext + block_size or ciphertext.len % block_size != 0)
        return error.InvalidEncryptedValue;
    const storage = try secure.alloc(u8, ciphertext.len);
    errdefer secure.free(storage);
    var written: usize = 0;
    if (rediwm_session_decrypt(key, iv[0..block_size], ciphertext.ptr, ciphertext.len, storage.ptr, storage.len, &written) != 1 or written > max_plaintext)
        return error.InvalidEncryptedValue;
    return .{ .storage = storage, .len = written };
}

const sample_key: [sessions.key_size]u8 = @splat(0x97);

test "legacy cipher framing round trips empty binary and exact-block synthetic values" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{ "", "synthetic\x00\xff", "0123456789abcdef" }) |value| {
        var packet = try encrypt(allocator, &sample_key, value);
        defer packet.deinit();
        try std.testing.expectEqual((value.len / block_size + 1) * block_size, packet.bytes.len);
        var decoded = try decrypt(&sample_key, &packet.iv, packet.bytes);
        defer decoded.deinit();
        try std.testing.expectEqualSlices(u8, value, decoded.value());
    }
}

test "legacy cipher uses distinct random IVs and accepts maximum bounded value" {
    const allocator = std.testing.allocator;
    const value = try secure.alloc(u8, max_plaintext);
    defer secure.free(value);
    @memset(value, 0x3b);
    var one = try encrypt(allocator, &sample_key, value);
    defer one.deinit();
    var two = try encrypt(allocator, &sample_key, value);
    defer two.deinit();
    try std.testing.expect(!std.mem.eql(u8, &one.iv, &two.iv));
    try std.testing.expect(!std.mem.eql(u8, one.bytes, two.bytes));
    var decoded = try decrypt(&sample_key, &two.iv, two.bytes);
    defer decoded.deinit();
    try std.testing.expectEqualSlices(u8, value, decoded.value());
}

test "legacy cipher refuses malformed sizes and padded data above the value limit" {
    const allocator = std.testing.allocator;
    const oversized = try allocator.alloc(u8, max_plaintext + 1);
    defer allocator.free(oversized);
    try std.testing.expectError(error.ValueTooLarge, encrypt(allocator, &sample_key, oversized));
    var packet = try encrypt(allocator, &sample_key, "synthetic");
    defer packet.deinit();
    try std.testing.expectError(error.InvalidEncryptedValue, decrypt(&sample_key, packet.iv[0..15], packet.bytes));
    try std.testing.expectError(error.InvalidEncryptedValue, decrypt(&sample_key, &packet.iv, &.{}));
    try std.testing.expectError(error.InvalidEncryptedValue, decrypt(&sample_key, &packet.iv, packet.bytes[0..15]));
    const too_large = try allocator.alloc(u8, max_plaintext + 2 * block_size);
    defer allocator.free(too_large);
    try std.testing.expectError(error.InvalidEncryptedValue, decrypt(&sample_key, &packet.iv, too_large));
}

test "legacy cipher agrees with independent AES and rejects invalid padding" {
    const allocator = std.testing.allocator;
    const aes = std.crypto.core.aes.Aes128.initEnc(sample_key);
    var packet = try encrypt(allocator, &sample_key, "x");
    defer packet.deinit();
    var padded: [block_size]u8 = @splat(15);
    padded[0] = 'x';
    for (&padded, packet.iv) |*byte, iv_byte| byte.* ^= iv_byte;
    var expected: [block_size]u8 = undefined;
    aes.encrypt(&expected, &padded);
    try std.testing.expectEqualSlices(u8, &expected, packet.bytes);
    // Independent synthetic ciphertext that does not contain PKCS#7 padding.
    const zero: [block_size]u8 = @splat(0);
    var invalid: [block_size]u8 = undefined;
    aes.encrypt(&invalid, &zero);
    try std.testing.expectError(error.InvalidEncryptedValue, decrypt(&sample_key, &zero, &invalid));
}
