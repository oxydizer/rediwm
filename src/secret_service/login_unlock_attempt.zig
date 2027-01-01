//! One login-time attempt on the unprivileged vault worker.
//! The caller owns a verified, bounded private credential channel and passes
//! only mutable secure storage. This module neither captures PAM tokens nor
//! accepts D-Bus/client requests. It never initializes a vault.
const std = @import("std");
const policy = @import("login_unlock_policy.zig");
const items = @import("vault_items.zig");
const envelope = @import("vault_envelope.zig");

pub const Attempt = struct {
    consumed: bool = false,

    /// The entire credential slice is wiped even when policy refuses it or the
    /// store fails. A lifecycle veto after key derivation retires the key.
    pub fn run(self: *Attempt, store: *items.ItemStore, settings: policy.Settings, credential: []u8, context: *anyopaque, stillCurrent: *const fn (*anyopaque) bool) policy.Result {
        defer std.crypto.secureZero(u8, credential);
        if (self.consumed) return .not_attempted;
        self.consumed = true;
        if (policy.decision(settings) != .eligible_for_local_verification or
            !store.vault.isLocked() or !stillCurrent(context))
            return .not_attempted;
        if (credential.len == 0 or credential.len > envelope.max_password_bytes or
            std.mem.indexOfScalar(u8, credential, 0) != null)
            return .unavailable;
        if ((store.vault.store.presence() catch return .unavailable) != .existing)
            return .unavailable;

        store.unlock(credential) catch |err| return if (err == error.AuthenticationFailed) .rejected else .unavailable;
        if (!stillCurrent(context)) {
            store.lock();
            return .unavailable;
        }
        return .authenticated;
    }
};

const test_settings: policy.Settings = .{
    .enabled = true,
    .normal_user_session = true,
    .qualified_local_adapter = true,
    .own_provider_verified = true,
    .local_login_verified = true,
    .method = .password,
};
const Check = struct {
    calls: usize = 0,
    veto_after: ?usize = null,
    fn current(raw: *anyopaque) bool {
        const self: *Check = @ptrCast(@alignCast(raw));
        self.calls += 1;
        return if (self.veto_after) |limit| self.calls <= limit else true;
    }
};
fn wiped(bytes: []const u8) !void {
    for (bytes) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
}

test "login attempt never sets up a vault and cannot replay after failure" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "vault", .fromMode(0o700));
    const dir = try tmp.dir.openDir(io, "vault", .{ .follow_symlinks = false });
    defer dir.close(io);
    var store = try items.ItemStore.init(dir, io, std.testing.allocator);
    defer store.deinit();
    var check: Check = .{};
    var attempt: Attempt = .{};
    const password = "synthetic login test password";
    var input = password.*;
    try std.testing.expectEqual(policy.Result.unavailable, attempt.run(&store, test_settings, &input, &check, Check.current));
    try wiped(&input);
    try std.testing.expect(store.vault.isLocked());
    try std.testing.expectEqual(.absent, try store.vault.store.presence());
    try store.initialize(password);
    store.lock();
    input = password.*;
    try std.testing.expectEqual(policy.Result.not_attempted, attempt.run(&store, test_settings, &input, &check, Check.current));
    try wiped(&input);
    try std.testing.expect(store.vault.isLocked());
}

test "login unlock is password-only, authenticates encrypted records, and obeys final lifecycle veto" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "vault", .fromMode(0o700));
    const dir = try tmp.dir.openDir(io, "vault", .{ .follow_symlinks = false });
    defer dir.close(io);
    var store = try items.ItemStore.init(dir, io, std.testing.allocator);
    defer store.deinit();
    const password = "synthetic login matching credential";
    try store.initialize(password);
    const id = try store.create(.{ .label = "Fixture", .content_type = "application/octet-stream", .value = "synthetic stored item", .attributes = &.{} });
    store.lock();
    var check: Check = .{};
    var automatic = test_settings;
    automatic.method = .autologin;
    var input = password.*;
    var skipped: Attempt = .{};
    try std.testing.expectEqual(policy.Result.not_attempted, skipped.run(&store, automatic, &input, &check, Check.current));
    try wiped(&input);
    var wrong = "synthetic wrong password".*;
    var rejected: Attempt = .{};
    try std.testing.expectEqual(policy.Result.rejected, rejected.run(&store, test_settings, &wrong, &check, Check.current));
    try wiped(&wrong);
    try std.testing.expect(store.vault.isLocked());
    input = password.*;
    try std.testing.expectEqual(policy.Result.not_attempted, rejected.run(&store, test_settings, &input, &check, Check.current));
    try wiped(&input);
    var veto: Check = .{ .veto_after = 1 };
    var revoked: Attempt = .{};
    input = password.*;
    try std.testing.expectEqual(policy.Result.unavailable, revoked.run(&store, test_settings, &input, &veto, Check.current));
    try wiped(&input);
    try std.testing.expect(store.vault.isLocked());
    var accepted: Attempt = .{};
    input = password.*;
    try std.testing.expectEqual(policy.Result.authenticated, accepted.run(&store, test_settings, &input, &check, Check.current));
    try wiped(&input);
    try std.testing.expectEqualStrings("synthetic stored item", (try store.get(id)).value);
    store.lock();
    input = password.*;
    try std.testing.expectEqual(policy.Result.not_attempted, accepted.run(&store, test_settings, &input, &check, Check.current));
    try wiped(&input);
    try std.testing.expect(store.vault.isLocked());
}
