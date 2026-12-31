//! Clint switches the displays off when nobody has used the session for as
//! long as the saved settings say, and on again at the first input. Who used
//! it last, and which app keeps it awake, is known in `native_idle.zig`.
//!
//! One timer covers both blanking and suspension. Normal motion only updates
//! the last activity time. After a suspend deadline, the next input rearms it.
//! While an app keeps the session awake there is none.
const std = @import("std");
const wl = @import("wayland").server.wl;
const config = @import("config");
const native = @import("c_native");
const Host = @import("native_desktop.zig").Host;
const ScreenOff = @This();
const ms = std.time.ns_per_ms;
const log = std.log.scoped(.idle);

timer: ?*wl.EventSource = null,
overrides: @FieldType(protocol.Action, "set_idle_config") = .{},
activity: u64 = 0,
offset_ns: u64 = 0,
suspend_sent: bool = false,
requests: u32 = 0,

const protocol = @import("ipc/protocol.zig");
const scene = @import("native_scene");
const Policy = struct { enabled: bool, blank: u32, sleep: u32 };

fn policy(self: *const ScreenOff, host: *Host) Policy {
    const prefs = if (host.preferences) |*value| value else return .{ .enabled = false, .blank = 0, .sleep = 0 };
    const idle = effective(prefs, host.battery.state);
    return .{
        .enabled = self.timer != null and (self.overrides.enabled orelse idle.enabled orelse true),
        .blank = self.overrides.blank_after_seconds orelse idle.blank_after_seconds,
        .sleep = self.overrides.suspend_after_seconds orelse idle.suspend_after_seconds,
    };
}

fn elapsed(self: *ScreenOff, host: *Host, held: *bool) u64 {
    const server: *scene.struct_server = @ptrCast(@alignCast(host.server));
    const seat: *scene.struct_seat = server.seat orelse {
        held.* = true;
        return 0;
    };
    if (self.activity != seat.last_input_ns) {
        self.activity = seat.last_input_ns;
        self.offset_ns = 0;
        self.suspend_sent = false;
    }
    return native.desktop_idle_ns(host.server, held) +| self.offset_ns;
}

pub fn configure(self: *ScreenOff, host: *Host, args: @FieldType(protocol.Action, "set_idle_config")) !void {
    if (self.timer == null) return error.IdleManagerNotAvailable;
    if (args.enabled) |value| self.overrides.enabled = value;
    if (args.blank_after_seconds) |value| self.overrides.blank_after_seconds = value;
    if (args.suspend_after_seconds) |value| self.overrides.suspend_after_seconds = value;
    self.update(host);
}

pub fn advance(self: *ScreenOff, host: *Host, seconds: u32) !void {
    if (self.timer == null) return error.IdleManagerNotAvailable;
    var held = false;
    _ = self.elapsed(host, &held);
    self.offset_ns +|= @as(u64, seconds) * std.time.ns_per_s;
    self.update(host);
}

pub fn query(self: *ScreenOff, host: *Host, a: std.mem.Allocator) !protocol.Response {
    const server: *scene.struct_server = @ptrCast(@alignCast(host.server));
    const limits = self.policy(host);
    var list: std.ArrayList(protocol.InhibitorData) = .empty;
    if (@as(?*scene.struct_seat, server.seat)) |seat| {
        const Inhibitor = @import("native_idle.zig").Inhibitor;
        var it = @import("native_resource.zig").Iterator(Inhibitor, "link").init(&seat.inhibitors);
        while (it.next()) |inhibitor| {
            const surface = inhibitor.surface orelse continue;
            const root = surface.root;
            try list.append(a, .{
                .surface_ptr = 0,
                .window_id = if (root != null and root.*.map_id != 0) root.*.map_id else null,
                .app_id = if (root != null and root.*.app_id != null) std.mem.span(root.*.app_id) else null,
                .title = if (root != null and root.*.title != null) std.mem.span(root.*.title) else null,
                .is_active = inhibitor.effective(),
            });
        }
        if (seat.recorded) try list.append(a, .{ .surface_ptr = 0, .is_active = true, .reason = "capture" });
    }
    for (host.keep_awake.inhibitors.items.items) |item| try list.append(a, .{
        .surface_ptr = 0, .app_id = item.app, .title = item.reason, .is_active = true,
        .reason = try std.fmt.allocPrint(a, "D-Bus ScreenSaver {s}", .{item.owner}),
    });
    var held = false;
    const idle_ns = self.elapsed(host, &held);
    return .{ .ok = .{ .idle_state = .{
        .enabled = limits.enabled, .state = if (self.suspend_sent) "suspend_pending" else if (native.desktop_displays_dark(host.server)) "blanked" else "active",
        .blank_after_seconds = limits.blank, .suspend_after_seconds = limits.sleep,
        .idle_ms = @intCast(idle_ns / ms), .is_inhibited = held and self.timer != null,
        .inhibitor_count = list.items.len, .inhibitors = list.items, .suspend_request_count = self.requests,
    } } };
}

pub fn start(self: *ScreenOff, host: *Host) void {
    // The displays are ours only on a seat of our own.
    if (!host.managed_seat) return;
    self.timer = host.loop.addTimer(*Host, due, host) catch |err| return log.warn("displays stay on when idle: {t}", .{err});
    self.update(host);
}

pub fn deinit(self: *ScreenOff) void {
    if (self.timer) |timer| timer.remove();
    self.* = .{};
}

/// The settings, the power source, the session or who keeps it awake changed.
pub fn update(self: *ScreenOff, host: *Host) void {
    const timer = self.timer orelse return;
    var held = false;
    const idle_ns = self.elapsed(host, &held);
    const limits = self.policy(host);
    const blocked = !limits.enabled or held;
    const server: *scene.struct_server = @ptrCast(@alignCast(host.server));
    const blank = delay(@as(u64, limits.blank) * 1000, blocked, idle_ns);
    const sleep = delay(@as(u64, limits.sleep) * 1000, blocked or self.suspend_sent, idle_ns);
    var next: ?c_int = null;
    if (sleep) |wait| {
        if (wait > 0) {
            next = wait;
        } else {
            // Even with blanking disabled the next activity starts a new cycle.
            if (server.seat) |seat| seat.*.idle_rearm_on_input = true;
            // Simulated time never sends a power request to the host machine.
            const simulated = @import("native_options").test_input and @import("native_test_motion.zig").fixtureReads(host);
            if (simulated or (host.power_actions != null and host.power_actions.?.canRequest(.@"suspend"))) {
                self.suspend_sent = true;
                self.requests +|= 1;
                if (!simulated) host.power_actions.?.beginRequest(.{ .kind = .@"suspend", .interactive = false });
            }
        }
    }
    if (native.desktop_displays_dark(host.server)) {
        if (blank == null or (blank.? > 0 and native.desktop_displays_darkening(host.server)))
            native.desktop_set_displays_dark(host.server, false);
    } else if (blank) |wait| {
        if (wait == 0) {
            native.desktop_set_displays_dark(host.server, true);
        } else next = @min(next orelse wait, wait);
    }
    timer.timerUpdate(next orelse 0) catch {};
}

fn due(host: *Host) c_int {
    host.screen_off.update(host);
    return 0;
}

/// Resolve the power-source override before applying live IPC settings.
fn effective(prefs: *const config.loader.Config, battery: @import("taskbar/battery.zig").State) config.loader.IdleConfig {
    var idle = prefs.idle;
    if (prefs.power.enabled != false) {
        const on_battery = battery.valid and battery.present and battery.external_power == false;
        idle = config.power.idle(prefs.power.profile(if (on_battery) .on_battery else .plugged_in), idle);
    }
    if (prefs.power.enabled) |enabled| idle.enabled = enabled;
    return idle;
}

fn limitMs(prefs: *const config.loader.Config, battery: @import("taskbar/battery.zig").State) u64 {
    const idle = effective(prefs, battery);
    if (!(idle.enabled orelse true)) return 0;
    return @as(u64, idle.blank_after_seconds) * std.time.ms_per_s;
}

/// Milliseconds to wait, zero for now, null for nothing to wait for.
fn delay(limit_ms: u64, held: bool, idle_ns: u64) ?c_int {
    if (limit_ms == 0 or held) return null;
    const left = limit_ms *| ms -| idle_ns;
    return @intCast(@min(left / ms + @intFromBool(left % ms != 0), std.math.maxInt(c_int)));
}

test "native screen off waits for the rest of the time, and only when it may" {
    const t = std.testing;
    try t.expectEqual(@as(?c_int, null), delay(0, false, 5 * ms));
    try t.expectEqual(@as(?c_int, null), delay(1000, true, 5000 * ms));
    try t.expectEqual(@as(?c_int, 400), delay(1000, false, 600 * ms));
    try t.expectEqual(@as(?c_int, 1), delay(1000, false, 1000 * ms - 1));
    try t.expectEqual(@as(?c_int, 0), delay(1000, false, 1000 * ms));
    try t.expectEqual(@as(?c_int, std.math.maxInt(c_int)), delay(std.math.maxInt(u64), false, 0));

    var prefs: config.loader.Config = undefined;
    prefs.idle = .{ .blank_after_seconds = 600 };
    prefs.power = .{ .on_battery = .{ .blank_after_seconds = 60 } };
    const battery = @import("taskbar/battery.zig").State{ .valid = true, .present = true, .external_power = false };
    try t.expectEqual(@as(u64, 60_000), limitMs(&prefs, battery));
    // No battery, or not known yet: as with the charger in.
    try t.expectEqual(@as(u64, 600_000), limitMs(&prefs, .{}));
    prefs.idle.enabled = false;
    try t.expectEqual(@as(u64, 0), limitMs(&prefs, battery));
    prefs.power.enabled = true;
    try t.expectEqual(@as(u64, 60_000), limitMs(&prefs, battery));
    prefs.power.enabled = false;
    prefs.idle.enabled = true;
    try t.expectEqual(@as(u64, 0), limitMs(&prefs, battery));
}
