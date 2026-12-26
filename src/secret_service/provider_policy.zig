//! Startup policy for the future Control Center toggle and session launcher.
//! This module makes decisions only. It never opens the bus or starts a service.
const std = @import("std");

pub const default_enabled = true;

pub const Availability = enum {
    /// No trustworthy answer yet. An unavailable bus is not a missing provider.
    unknown,
    external_running,
    external_activatable,
    rediwm_running,
    none,
};

pub const Startup = enum {
    disabled,
    wait_for_probe,
    leave_external_provider,
    already_running,
    launch_not_ready,
    start_without_replacing,
};

/// Run on a normal user session only. The launcher must request the service
/// name without queueing or replacing and abandon startup if it loses the race.
pub fn startup(enabled: bool, availability: Availability, launch_ready: bool) Startup {
    if (!enabled) return .disabled;
    return switch (availability) {
        .unknown => .wait_for_probe,
        .external_running, .external_activatable => .leave_external_provider,
        .rediwm_running => .already_running,
        .none => if (launch_ready) .start_without_replacing else .launch_not_ready,
    };
}

test "defaults on, but unknown bus status and incomplete builds never start a provider" {
    try std.testing.expectEqual(Startup.wait_for_probe, startup(default_enabled, .unknown, true));
    try std.testing.expectEqual(Startup.launch_not_ready, startup(default_enabled, .none, false));
    try std.testing.expectEqual(Startup.start_without_replacing, startup(default_enabled, .none, true));
}

test "default on preserves running and activatable providers" {
    try std.testing.expectEqual(Startup.leave_external_provider, startup(default_enabled, .external_running, true));
    try std.testing.expectEqual(Startup.leave_external_provider, startup(default_enabled, .external_activatable, true));
    try std.testing.expectEqual(Startup.already_running, startup(default_enabled, .rediwm_running, true));
}

test "off suppresses startup without ordering any provider stopped" {
    for (std.enums.values(Availability)) |availability| {
        try std.testing.expectEqual(Startup.disabled, startup(false, availability, true));
    }
}
