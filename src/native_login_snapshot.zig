//! Leaves this account's look for the login screen: colors, wallpaper, and the
//! mode and scale of each display. What is written, and how, is the classic
//! session's (`session/login_appearance.zig`): only into the directory that
//! rediwm-dm has made for this account, and never by the main thread.
//!
//! Only the primary login does it, once its supervisor has accepted it. A
//! nested or second session has its own displays and perhaps another config.
const std = @import("std");
const native = @import("c_native");
const ui = @import("ui");
const appearance = @import("session/login_appearance.zig");
const publication = @import("session/login_appearance_writer.zig");
const display_identity = @import("session/display_identity.zig");
const Host = @import("native_desktop.zig").Host;
const a = std.heap.c_allocator;
const log = std.log.scoped(.login_snapshot);
const max_displays = 16; // As in the display code.

pub const State = struct {
    writer: ?*publication.Writer = null,
    monitors: [max_displays]Monitor = undefined,
    monitor_count: usize = 0,
    /// What was queued last, so that nothing is written twice.
    theme: ?u64 = null,
    outputs: ?u64 = null,
    /// Every display has shown a picture as it is set now.
    shown: bool = false,

    const Monitor = struct { name: [48]u8, identity: ?u64 };

    fn monitor(self: *const State, name: []const u8) ?u64 {
        for (self.monitors[0..self.monitor_count]) |*known| {
            if (std.mem.eql(u8, std.mem.sliceTo(&known.name, 0), name)) return known.identity;
        }
        return null;
    }
};

pub fn start(self: *Host) void {
    const state = &self.login_snapshot;
    if (state.writer != null or !self.verifiedLogin()) return;
    // Null: rediwm-dm did not make one, or it is not only ours to write.
    const directory = appearance.writableDirectory(a) orelse return;
    defer a.free(directory);
    state.writer = publication.Writer.create(self.io, directory) catch |err|
        return log.warn("the login screen will not follow this session: {t}", .{err});
    follow(self);
    wallpaperChanged(self);
}

/// After the event loop. What is queued is still written.
pub fn stop(self: *Host) void {
    if (self.login_snapshot.writer) |writer| writer.destroy();
    self.login_snapshot.writer = null;
}

/// The configuration, or what follows from it, may be another one.
pub fn follow(self: *Host) void {
    if (self.login_snapshot.writer == null) return;
    themeChanged(self) catch |err| log.warn("could not keep the look for the login screen: {t}", .{err});
    outputsChanged(self);
}

/// Whether what is in effect is what the file says, or said before it named a
/// mode that was refused. Nobody saved a preview, nor a display setting that is
/// being tried. The end of either, or a save, comes to `follow` again.
fn saved(self: *const Host) bool {
    return self.config_reload.preview.shown == null and self.output_trial == null;
}

fn themeChanged(self: *Host) !void {
    const state = &self.login_snapshot;
    if (!saved(self) or self.config_reload.look_stale) return;
    const bytes = try appearance.themeBytes(a, ui.theme.global);
    defer a.free(bytes);
    const now = std.hash.Wyhash.hash(0, bytes);
    if (state.theme == now) return;
    try state.writer.?.queueTheme(ui.theme.global);
    state.theme = now;
}

pub fn wallpaperChanged(self: *Host) void {
    const writer = self.login_snapshot.writer orelse return;
    const app = if (self.app) |*value| value else return;
    const image = app.wallpaper orelse return;
    writer.queueWallpaper(.{ .pixels = image.pixels, .width = image.w, .height = image.h, .has_alpha = true }) catch |err|
        log.warn("could not keep the wallpaper for the login screen: {t}", .{err});
}

/// Before the displays are set up: which monitors they are.
pub fn monitorFound(context: ?*anyopaque, name: [*c]const u8, edid: [*c]const u8, edid_size: usize, _: [*c]const native.struct_desktop_output_mode, _: u32) callconv(.c) void {
    const self = Host.from(context);
    if (!self.verifiedLogin()) return;
    const state = &self.login_snapshot;
    const wanted = std.mem.span(name);
    const known = for (state.monitors[0..state.monitor_count]) |*entry| {
        if (std.mem.eql(u8, std.mem.sliceTo(&entry.name, 0), wanted)) break entry;
    } else new: {
        // Names are few, but a dock can bring others.
        if (state.monitor_count == state.monitors.len) state.monitor_count = 0;
        state.monitor_count += 1;
        const entry = &state.monitors[state.monitor_count - 1];
        entry.name = @splat(0);
        const length = @min(wanted.len, entry.name.len - 1);
        @memcpy(entry.name[0..length], wanted[0..length]);
        break :new entry;
    };
    known.identity = if (edid == null) null else display_identity.identity(edid[0..edid_size]);
}

pub fn monitorsShown(context: ?*anyopaque, shown: bool) callconv(.c) void {
    const self = Host.from(context);
    self.login_snapshot.shown = shown;
    if (shown) outputsChanged(self);
}

fn outputsChanged(self: *Host) void {
    // Whichever comes last, the save or the picture, comes here.
    if (self.login_snapshot.writer == null or !self.login_snapshot.shown or !saved(self)) return;
    queueOutputs(self) catch |err| log.warn("could not keep the displays for the login screen: {t}", .{err});
}

fn queueOutputs(self: *Host) !void {
    const state = &self.login_snapshot;
    var shown: [max_displays]native.struct_desktop_output_info = undefined;
    var snapshot: publication.HdrSnapshot = .{};
    var queued = false;
    defer if (!queued) snapshot.deinit();
    var hash = std.hash.Wyhash.init(0);
    for (shown[0..native.desktop_outputs(self.server, &shown, shown.len)]) |*info| {
        const name = std.mem.sliceTo(&info.name, 0);
        // A display that is off, or does not say who it is, proves nothing. What
        // was published for it before stands.
        const identity = if (info.enabled) state.monitor(name) else null;
        try snapshot.addOutput(name, if (identity) |monitor| .{
            .on = info.hdr_active,
            .identity = monitor,
            .width = info.width,
            .height = info.height,
            .refresh_mhz = info.refresh_mhz,
            .scale = @as(f32, @floatFromInt(info.scale)) / 120,
        } else null);
        std.hash.autoHash(&hash, .{ identity, info.hdr_active, info.width, info.height, info.refresh_mhz, info.scale });
        hash.update(name);
    }
    if (self.config_reload.fallback) |*working| {
        try snapshot.setConfigs(working.outputs);
    } else if (self.preferences) |*prefs| try snapshot.setConfigs(prefs.outputs);
    for (snapshot.configs) |output| {
        std.hash.autoHash(&hash, .{ output.hdr, @as(u32, @bitCast(output.sdr_white)) });
        hash.update(output.name);
    }
    const now = hash.final();
    if (state.outputs == now) return;
    try state.writer.?.queueHdr(&snapshot);
    queued = true;
    state.outputs = now;
}
