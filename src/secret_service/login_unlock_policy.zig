//! Metadata-only policy for an audited local login integration.
//! This module cannot obtain, store, relay or reuse an authentication secret.
const std = @import("std");

pub const Method = enum { password, biometric, hardware_token, autologin, unknown };
pub const Result = enum { not_attempted, authenticated, rejected, unavailable };
pub const Settings = struct {
    enabled: bool = false,
    normal_user_session: bool = false,
    qualified_local_adapter: bool = false,
    own_provider_verified: bool = false,
    local_login_verified: bool = false,
    method: Method = .unknown,
};
pub const Decision = enum { leave_locked, eligible_for_local_verification };
pub fn decision(settings: Settings) Decision {
    if (settings.enabled and settings.normal_user_session and settings.qualified_local_adapter and
        settings.own_provider_verified and settings.local_login_verified and settings.method == .password)
        return .eligible_for_local_verification;
    return .leave_locked;
}

/// Only an already-authenticated local vault result can report readiness.
/// The policy never causes the unlock or compares password values.
pub fn unlocked(settings: Settings, result: Result) bool {
    return decision(settings) == .eligible_for_local_verification and result == .authenticated;
}

test "only an explicitly enabled verified password login is eligible" {
    var settings: Settings = .{
        .enabled = true,
        .normal_user_session = true,
        .qualified_local_adapter = true,
        .own_provider_verified = true,
        .local_login_verified = true,
        .method = .password,
    };
    try std.testing.expectEqual(Decision.eligible_for_local_verification, decision(settings));
    for (std.enums.values(Method)) |method| {
        settings.method = method;
        try std.testing.expectEqual(method == .password, decision(settings) == .eligible_for_local_verification);
    }
    settings.method = .password;
    settings.enabled = false;
    try std.testing.expectEqual(Decision.leave_locked, decision(settings));
    settings.enabled = true;
    settings.own_provider_verified = false;
    try std.testing.expectEqual(Decision.leave_locked, decision(settings));
    settings.own_provider_verified = true;
    settings.qualified_local_adapter = false;
    try std.testing.expectEqual(Decision.leave_locked, decision(settings));
    settings.qualified_local_adapter = true;
    settings.local_login_verified = false;
    try std.testing.expectEqual(Decision.leave_locked, decision(settings));
}

test "incorrect, absent or untrusted authentication leaves the vault locked" {
    const settings: Settings = .{ .enabled = true, .normal_user_session = true, .qualified_local_adapter = true, .own_provider_verified = true, .local_login_verified = true, .method = .password };
    for (std.enums.values(Result)) |result| {
        try std.testing.expectEqual(result == .authenticated, unlocked(settings, result));
        try std.testing.expect(!unlocked(.{}, result));
    }
}
