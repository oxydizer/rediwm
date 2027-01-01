//! Shared notification rule precedence and lifetime.
const config = @import("config");
const window_rules = config.window_rules;

pub const Decision = struct { urgency: u8, show: bool };

pub fn decide(rules: []const config.loader.NotificationRule, app_name: []const u8, desktop_entry: []const u8, urgency_arg: u8, dnd: bool) Decision {
    var urgency = urgency_arg;
    var muted = false;
    var dnd_bypass = false;

    // Apply notification rules from config
    for (rules) |rule| {
        var matched = false;
        if (rule.app_name) |pats| {
            for (pats) |pat| {
                if (window_rules.matchGlob(pat, app_name)) {
                    matched = true;
                    break;
                }
            }
        }
        if (!matched and rule.desktop_entry != null and desktop_entry.len > 0) {
            for (rule.desktop_entry.?) |pat| {
                if (window_rules.matchGlob(pat, desktop_entry)) {
                    matched = true;
                    break;
                }
            }
        }
        if (matched) {
            if (rule.mute) |mute| muted = mute;
            if (rule.urgency) |urgency_value| urgency = urgency_value;
            if (rule.dnd_bypass) |dnd_bypass_value| dnd_bypass = dnd_bypass_value;
        }
    }

    // DND policy: if DND is enabled, suppress toast unless critical (urgency=2) or bypassed.
    // A game where toasts appear counts as DND.
    const suppressed_by_dnd = dnd and !dnd_bypass and urgency != 2;
    const should_show_toast = !muted and !suppressed_by_dnd;

    return .{ .urgency = urgency, .show = should_show_toast };
}

/// Default-timeout actionable notices outlive the temporary preview. Explicit
/// timeouts and transient notices retain the existing expiry policy.
pub fn retainActions(timeout_ms: i32, transient: bool, actions: []const @import("toast.zig").ActionPair) bool {
    return timeout_ms == -1 and !transient and actions.len != 0;
}

/// The owner's notification-center policy retains ordinary default actions
/// beyond the toast's presentation timer. Named-only explicitly timed
/// actions and transient notices keep their requested lifetimes. Extend only
/// when the D-Bus sender can be tracked, so a dead sender cannot leave a
/// reusable action ID behind.
pub const Delivery = struct { timeout_ms: i32, tracked: bool };

pub fn delivery(timeout_ms: i32, transient: bool, actions: []const @import("toast.zig").ActionPair, owner_ready: bool) Delivery {
    const std = @import("std");
    var retain = retainActions(timeout_ms, transient, actions);
    if (!transient and timeout_ms > 0) for (actions) |action| {
        if (std.mem.eql(u8, action.key, "default")) {
            retain = true;
            break;
        }
    };
    const tracked = retain and owner_ready;
    return .{
        .tracked = tracked,
        .timeout_ms = if (tracked) -1 else if (retain and timeout_ms == -1) 5000 else timeout_ms,
    };
}

test "ordinary tracked default actions survive presentation timeout without reviving transient or unowned actions" {
    const expect = @import("std").testing.expectEqual;
    const Action = @import("toast.zig").ActionPair;
    const default = [_]Action{.{ .key = "default", .label = "Open" }};
    const named = [_]Action{.{ .key = "review", .label = "Review" }};
    try expect(Delivery{ .timeout_ms = -1, .tracked = true }, delivery(650, false, &default, true));
    try expect(Delivery{ .timeout_ms = 0, .tracked = false }, delivery(0, false, &default, true));
    try expect(Delivery{ .timeout_ms = 650, .tracked = false }, delivery(650, false, &default, false));
    try expect(Delivery{ .timeout_ms = 5000, .tracked = false }, delivery(-1, false, &default, false));
    try expect(Delivery{ .timeout_ms = 650, .tracked = false }, delivery(650, true, &default, true));
    try expect(Delivery{ .timeout_ms = 650, .tracked = false }, delivery(650, false, &named, true));
    try expect(Delivery{ .timeout_ms = -1, .tracked = true }, delivery(-1, false, &named, true));
    try expect(Delivery{ .timeout_ms = 650, .tracked = false }, delivery(650, false, &.{}, true));
}

pub fn actionExpiry(urgency: u8, timeout_ms: i32, transient: bool, actions: []const @import("toast.zig").ActionPair, now_ms: i64) ?i64 {
    return if (retainActions(timeout_ms, transient, actions)) null else expiry(urgency, timeout_ms, now_ms);
}

pub fn expiryDuration(timeout_ms: i32) i64 {
    return if (timeout_ms > 0) timeout_ms else 5000;
}

pub fn expiry(urgency: u8, timeout_ms: i32, now_ms: i64) ?i64 {
    if (urgency == 2 or timeout_ms == 0) return null;
    return now_ms + expiryDuration(timeout_ms);
}

test "native notification model shares ordered rules, critical bypass and expiry" {
    const std = @import("std");
    const rules: []const config.loader.NotificationRule = &.{
        .{ .app_name = &.{"Mail*"}, .mute = true },
        .{ .desktop_entry = &.{"mail-important"}, .mute = false, .urgency = 2 },
        .{ .app_name = &.{"Files"}, .dnd_bypass = true },
    };
    try std.testing.expect(!decide(rules, "Mailbox", "", 1, false).show);
    const critical = decide(rules, "Mailbox", "mail-important", 1, true);
    try std.testing.expect(critical.show and critical.urgency == 2);
    try std.testing.expect(decide(rules, "Files", "", 1, true).show);
    try std.testing.expect(!decide(rules, "Other", "", 1, true).show);
    try std.testing.expectEqual(@as(?i64, null), expiry(2, 100, 0));
    try std.testing.expectEqual(@as(?i64, 5010), expiry(1, -1, 10));
}
