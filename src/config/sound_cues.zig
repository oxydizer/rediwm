//! Enterprise LCARS desktop event mappings. Durations include the full WAV
//! tails. Voice and peak frequency describe the original synthesizer presets.
const std = @import("std");

pub const Category = enum { system, windows, alerts, interface, hardware };
const Voice = enum { sine, @"warm-fm", triangle, @"filtered-pulse" };

pub const Cue = struct {
    name: []const u8,
    event: []const u8,
    mapping: []const u8,
    category: Category,
    voice: []const u8,
    duration_ms: u16,
    peak_hz: u16,
};

fn preset(name: []const u8, event: []const u8, mapping: []const u8, category: Category, voice: Voice, duration_ms: u16, peak_hz: u16) Cue {
    return .{
        .name = name,
        .event = event,
        .mapping = mapping,
        .category = category,
        .voice = @tagName(voice),
        .duration_ms = duration_ms,
        .peak_hz = peak_hz,
    };
}

pub const cues = [_]Cue{
    preset("Bridge Boot", "desktop-login", "session_login", .system, .@"warm-fm", 1591, 880),
    preset("Standby Powerdown", "desktop-logout", "session_logout", .system, .sine, 1598, 587),
    preset("Console Lock", "screen-lock", "screen_lock", .system, .sine, 657, 988),
    preset("Console Unlock", "screen-unlock", "screen_unlock", .system, .@"warm-fm", 696, 1047),

    preset("Panel Materialize", "window-open", "window_open", .windows, .sine, 510, 1175),
    preset("Panel Dismiss", "window-close", "window_close", .windows, .sine, 462, 880),
    preset("Stow Window", "window-minimize", "window_minimize", .windows, .triangle, 470, 784),
    preset("Sector Switch", "workspace-switch", "workspace_switch", .windows, .sine, 448, 932),

    preset("Incoming Hail", "message-new-instant", "notification_message", .alerts, .@"warm-fm", 963, 1568),
    preset("Advisory Notice", "dialog-information", "notification_info", .alerts, .sine, 685, 1047),
    preset("Yellow Alert", "dialog-warning", "alert_warning", .alerts, .@"filtered-pulse", 1057, 622),
    preset("Red Alert", "dialog-error", "alert_critical", .alerts, .@"filtered-pulse", 1250, 920),

    preset("Panel Keypress", "button-pressed", "ui_click", .interface, .sine, 407, 1568),
    preset("Task Complete", "complete", "task_complete", .interface, .@"warm-fm", 810, 1319),
    preset("Level Step", "audio-volume-change", "volume_tick", .interface, .sine, 400, 1397),
    preset("Purge Buffer", "trash-empty", "trash_empty", .interface, .triangle, 642, 980),

    preset("Peripheral Docked", "device-added", "device_connected", .hardware, .@"warm-fm", 691, 698),
    preset("Peripheral Released", "device-removed", "device_disconnected", .hardware, .sine, 677, 659),
    preset("Reserve Power", "battery-low", "battery_low", .hardware, .sine, 1143, 494),
    preset("Screen Capture", "camera-shutter", "screenshot", .hardware, .sine, 500, 2200),
};

test "sound event names and mappings are unique" {
    for (cues, 0..) |cue, i| {
        for (cues[0..i]) |other| {
            try std.testing.expect(!std.mem.eql(u8, cue.event, other.event));
            try std.testing.expect(!std.mem.eql(u8, cue.mapping, other.mapping));
        }
    }
}
