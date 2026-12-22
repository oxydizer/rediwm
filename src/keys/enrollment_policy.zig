//! Plan an optional local-agent enrollment offer from reviewed public metadata.
//! This policy does not read private files, connect to an agent, sign, or load keys.
const std = @import("std");
pub const Agent = enum { unknown, absent, external, own_verified };
pub const Key = struct {
    fingerprint: []const u8,
    private: bool,
    safe: bool,
    encrypted: bool,
    already_loaded: bool,
};
pub const Approval = struct { fingerprint: []const u8 };
pub const Settings = struct {
    enabled: bool = false,
    interactive_session: bool = false,
    agent: Agent = .unknown,
    vault_unlocked: bool = false,
};
pub const Decision = enum {
    disabled,
    leave_agent_alone,
    not_enrolled,
    key_changed_or_unsafe,
    already_loaded,
    vault_locked,
    require_local_confirmation,
    eligible,
};

pub fn decision(settings: Settings, approval: ?Approval, key: Key) Decision {
    if (!settings.enabled or !settings.interactive_session) return .disabled;
    // The existing/external agent is never altered automatically.
    if (settings.agent != .own_verified) return .leave_agent_alone;
    const approved = approval orelse return .not_enrolled;
    if (approved.fingerprint.len == 0 or !std.mem.eql(u8, approved.fingerprint, key.fingerprint) or
        !key.private or !key.safe) return .key_changed_or_unsafe;
    if (key.already_loaded) return .already_loaded;
    if (!settings.vault_unlocked) return .vault_locked;
    // Do not reuse the login or vault passphrase for an encrypted SSH key.
    if (key.encrypted) return .require_local_confirmation;
    return .eligible;
}

test "automatic enrollment is disabled by default and preserves external agents" {
    const key: Key = .{ .fingerprint = "synthetic-public-fingerprint", .private = true, .safe = true, .encrypted = false, .already_loaded = false };
    const approval: Approval = .{ .fingerprint = key.fingerprint };
    try std.testing.expectEqual(Decision.disabled, decision(.{}, approval, key));
    for ([_]Agent{ .unknown, .absent, .external }) |agent| {
        try std.testing.expectEqual(Decision.leave_agent_alone, decision(.{ .enabled = true, .interactive_session = true, .agent = agent, .vault_unlocked = true }, approval, key));
    }
}

test "only an individually enrolled unchanged safe key is eligible" {
    const settings: Settings = .{ .enabled = true, .interactive_session = true, .agent = .own_verified, .vault_unlocked = true };
    var key: Key = .{ .fingerprint = "synthetic-public-fingerprint", .private = true, .safe = true, .encrypted = false, .already_loaded = false };
    const approval: Approval = .{ .fingerprint = key.fingerprint };
    try std.testing.expectEqual(Decision.not_enrolled, decision(settings, null, key));
    try std.testing.expectEqual(Decision.eligible, decision(settings, approval, key));
    key.private = false;
    try std.testing.expectEqual(Decision.key_changed_or_unsafe, decision(settings, approval, key));
    key.private = true;
    key.safe = false;
    try std.testing.expectEqual(Decision.key_changed_or_unsafe, decision(settings, approval, key));
    key.safe = true;
    key.fingerprint = "different-synthetic-fingerprint";
    try std.testing.expectEqual(Decision.key_changed_or_unsafe, decision(settings, approval, key));
    key.fingerprint = approval.fingerprint;
    key.already_loaded = true;
    try std.testing.expectEqual(Decision.already_loaded, decision(settings, approval, key));
    key.already_loaded = false;
    key.encrypted = true;
    try std.testing.expectEqual(Decision.require_local_confirmation, decision(settings, approval, key));
    var locked = settings;
    locked.vault_unlocked = false;
    try std.testing.expectEqual(Decision.vault_locked, decision(locked, approval, key));
}
