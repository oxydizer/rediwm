//! Night Light and the display gamma of Clint. The table is in the display
//! controller: frames, captures and the cursor plane do not know about it.
const std = @import("std");
const native = @import("c_native");
const wl = @import("app_kit").wayland.server.wl;
const Host = @import("native_desktop.zig").Host;
const color = @import("night_light/color.zig");
const plan = @import("night_light/plan.zig");
const loader = @import("config").loader;
const p = @import("ipc/protocol.zig");
const c_time = @import("c");
const log = std.log.scoped(.night_light);

pub const State = struct {
    timer: ?*wl.EventSource = null,
    now: plan.Plan = .{},
    override_seconds: ?i64 = null,
};

/// The settings changed, time has passed, or the system slept.
pub fn update(self: *Host) void {
    const state = &self.night_light;
    // A window in another desktop has no controller of its own.
    if (!self.managed_seat) return;
    const next = if (self.preferences) |*prefs| next: {
        c_time.tzset();
        const now: c_time.time_t = @intCast(state.override_seconds orelse c_time.time(null));
        var local: c_time.struct_tm = undefined;
        const found = c_time.localtime_r(&now, &local);
        break :next plan.at(prefs.night_light, @intCast(now), if (found) |tm| @intCast(tm.*.tm_gmtoff) else 0);
    } else plan.Plan{};
    state.now = next;
    native.desktop_refresh_gamma(self.server);
    if (state.override_seconds != null) return stop(self);
    if (next.wait_ms) |wait| {
        if (state.timer == null) state.timer = self.loop.addTimer(*Host, expired, self) catch |err|
            return log.warn("the schedule is not followed: {t}", .{err});
        state.timer.?.timerUpdate(@intCast(wait)) catch |err| log.warn("the schedule is not followed: {t}", .{err});
    } else stop(self);
}

pub fn stop(self: *Host) void {
    if (self.night_light.timer) |timer| timer.remove();
    self.night_light.timer = null;
}

fn expired(self: *Host) c_int {
    update(self);
    return 0;
}

/// Always from the saved file. Displays that refuse its mode keep the previous
/// one, but a color cannot be refused together with it.
fn saved(self: *Host, name: []const u8) loader.OutputConfig {
    const outputs = if (self.preferences) |*prefs| prefs.outputs else return .{};
    for (outputs) |output| if (std.mem.eql(u8, output.name, name)) return output;
    return .{};
}

/// Like Classic's `ipc/handlers_queries.zig`. Nested in another desktop there
/// is no schedule to tell of, and no display of its own.
pub fn query(self: *Host, a: std.mem.Allocator) !p.NightLightResult {
    if (!self.managed_seat) return error.Unsupported;
    const prefs = if (self.preferences) |*value| value else return error.Unavailable;
    const now = self.night_light.now;
    const displays = try @import("native_settings.zig").list(self, a);
    const rows = try a.alloc(p.NightLightOutputData, displays.len);
    for (displays, rows) |*info, *row| {
        const name = @import("native_settings.zig").nameOf(info);
        const output = saved(self, name);
        var gamma: native.struct_desktop_gamma = .{};
        if (info.enabled and !native.desktop_gamma_state(self.server, &info.name, &gamma)) return error.Unavailable;
        row.* = .{
            .name = name,
            .gamma_size = gamma.size,
            .night_light = output.night_light,
            .gamma = output.gamma,
            .temperature = if (output.night_light) now.temperature else plan.neutral,
            .status = if (!info.enabled) .disabled else switch (gamma.status) {
                native.GAMMA_NEUTRAL => .neutral,
                native.GAMMA_PENDING => .pending,
                native.GAMMA_APPLIED => .applied,
                native.GAMMA_UNSUPPORTED => .unsupported,
                native.GAMMA_REJECTED => .rejected,
                else => return error.Unavailable,
            },
        };
    }
    return .{
        .enabled = prefs.night_light.enabled,
        .schedule = @tagName(prefs.night_light.schedule),
        .phase = switch (now.phase) {
            inline else => |phase| @field(p.NightLightPhase, @tagName(phase)),
        },
        .temperature = now.temperature,
        .next_change_unix = now.next_change_unix,
        .clock_overridden = self.night_light.override_seconds != null,
        .outputs = rows,
    };
}

/// False: the display is shown as it is.
pub fn table(context: ?*anyopaque, name: [*c]const u8, size: u32, r: [*c]u16, g: [*c]u16, b: [*c]u16) callconv(.c) bool {
    const self = Host.from(context);
    const output = saved(self, std.mem.span(name));
    const temperature = if (output.night_light) self.night_light.now.temperature else plan.neutral;
    if (size < 2 or (temperature == plan.neutral and output.gamma == 1)) return false;
    // Steps nobody can see are not worth a write to the controller.
    const rounded = (temperature + 5) / 10 * 10;
    color.fillLut(r[0..size], g[0..size], b[0..size], color.whitepoint(rounded), output.gamma);
    return true;
}
