const std = @import("std");
const records = @import("secret_service/vault_records.zig");
const persistence = @import("secret_service/vault_store.zig");

test {
    _ = @import("secret_service/vault_envelope.zig");
    _ = persistence;
    _ = @import("secret_service/production_path.zig");
    _ = records;
    _ = @import("secret_service/vault_items.zig");
    _ = @import("secret_service/provider_policy.zig");
    _ = @import("secret_service/startup_gate.zig");
    _ = @import("secret_service/session_guard.zig");
    _ = @import("secret_service/lifecycle_channel.zig");
    _ = @import("secret_service/lifecycle_socket.zig");
    _ = @import("secret_service/login_unlock_policy.zig");
    _ = @import("secret_service/login_unlock_attempt.zig");
    _ = @import("secret_service/provider_discovery.zig");
    _ = @import("secret_service/daemon_state_tests.zig");
    _ = @import("secret_service/session_registry_tests.zig");
    _ = @import("secret_service/session_handshake.zig");
    _ = @import("secret_service/session_cipher.zig");
    _ = @import("secret_service/local_prompt.zig");
    _ = @import("secret_service/prompt_channel.zig");
    _ = @import("secret_service/prompt_mask.zig");
    _ = @import("secret_service/prompt_privacy_tests.zig");
    _ = @import("secret_service/prompt_layout.zig");
}

test "encrypted record snapshots reopen with stable IDs and intact binary values" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "vault", .fromMode(0o700));
    const dir = try tmp.dir.openDir(io, "vault", .{ .follow_symlinks = false });
    defer dir.close(io);
    const password = "synthetic records test password";
    const secret = "synthetic\x00\xffrecord";
    {
        var vault = try persistence.LockedVault.init(dir, io, std.testing.allocator);
        defer vault.deinit();
        try vault.initialize(password);
        const payload = try records.encode(8, &.{.{
            .id = 7,
            .label = "Fixture",
            .content_type = "application/octet-stream",
            .value = secret,
            .attributes = &.{.{ .name = "application", .value = "synthetic" }},
        }});
        defer records.free(payload);
        try vault.save(payload);
    }

    const ciphertext = try dir.readFileAlloc(io, "vault.bin", std.testing.allocator, .limited(4096));
    defer std.testing.allocator.free(ciphertext);
    try std.testing.expect(std.mem.indexOf(u8, ciphertext, secret) == null);
    var vault = try persistence.LockedVault.init(dir, io, std.testing.allocator);
    defer vault.deinit();
    try vault.unlock(password);
    const snapshot = try records.decode(try vault.snapshot());
    try std.testing.expectEqual(@as(u64, 8), snapshot.next_id);
    var iterator = snapshot.iterator();
    const first = (try iterator.next()).?;
    try std.testing.expectEqual(@as(u64, 7), first.id);
    try std.testing.expectEqualSlices(u8, secret, first.value);
    try std.testing.expectEqualStrings("synthetic", first.attributes()[0].value);
    try std.testing.expect((try iterator.next()) == null);
    vault.lock();
    try std.testing.expectError(error.VaultLocked, vault.snapshot());
}
