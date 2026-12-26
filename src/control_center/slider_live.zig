//! Settings sliders preview while the pointer is down and write the configuration
//! once on release. A step from the keyboard or a typed value commits immediately
//! (`pointer_down` is false). Window refit waits for that commit: doing it on
//! every step configures every tiled and maximized client.

const save_jobs = @import("../config_runtime/save_jobs.zig");
const std = @import("std");
const theme = @import("ui").theme;
const loader = @import("config").loader;
const setting_save = @import("config").setting_save;
const Server = @import("Host.zig");
const ControlCenter = @import("ControlCenter.zig");
const main = @import("memory");

const compositor_keys = .{
    "window_gap",
    "dock_height",
    "dock_hover_zoom",
    "dock_opacity",
    "inactive_opacity",
    "terminal_opacity",
    "drag_scale",
    "popup_material_intensity",
    "taskbar_material_intensity",
    "projection_surface_opacity",
    "projection_beam_intensity",
    "projection_haze",
    "projection_drift_speed",
    "projection_duration_ms",
    "projection_blur",
    "panorama_angle",
    "panorama_width",
    "panorama_peripheral_height",
    "panorama_height",
    "panorama_zoom",
    "panorama_peripheral_zoom",
};

pub const Live = struct {
    /// A dragged value has not been previewed yet.
    due: bool = false,
    sent_ms: i64 = 0,
    theme: bool = false,
    /// Any deferred theme change that must take the geometry taskbar refresh.
    theme_geometry: bool = false,
    night_light: bool = false,
    compositor: [compositor_keys.len]bool = @splat(false),
};

fn keyIndex(comptime key: []const u8) usize {
    inline for (compositor_keys, 0..) |name, index| {
        if (comptime std.mem.eql(u8, name, key)) return index;
    }
    @compileError("slider live save has no compositor key " ++ key);
}

fn pending(live: Live) bool {
    if (live.due or live.theme or live.night_light) return true;
    for (live.compositor) |on| if (on) return true;
    return false;
}

/// Record a `[compositor]` key to write on release. False when this change
/// should write now (keyboard, typed value, or a click that has already released).
pub fn hold(cc: *ControlCenter, comptime key: []const u8) bool {
    if (!cc.pointer_down) return false;
    cc.slider_live.compositor[keyIndex(key)] = true;
    cc.slider_live.due = true;
    return true;
}

pub fn holdNightLight(cc: *ControlCenter) bool {
    if (!cc.pointer_down) return false;
    cc.slider_live.night_light = true;
    cc.slider_live.due = true;
    return true;
}

/// `theme.global` is already updated; the desktop follows as a preview.
pub fn holdTheme(cc: *ControlCenter, geometry: bool) void {
    cc.slider_live.theme = true;
    if (geometry) cc.slider_live.theme_geometry = true;
    cc.slider_live.due = true;
}

/// A drag previews on the desktop at most this often.
const preview_interval_ms = 60;

pub fn timeoutMs(cc: *const ControlCenter, now_ms: i64) ?i64 {
    if (!cc.slider_live.due) return null;
    return @max(0, cc.slider_live.sent_ms + preview_interval_ms - now_ms);
}

/// Shows the dragged values on the desktop without saving them: the config
/// text as the release would write it. The window gap waits for the release,
/// since every step would resize every tiled window.
pub fn applyPreview(cc: *ControlCenter, now_ms: i64) void {
    const live = &cc.slider_live;
    if (!live.due or now_ms < live.sent_ms + preview_interval_ms) return;
    live.due = false;
    live.sent_ms = now_ms;
    if (!cc.server.link.connected()) return;
    sendPreview(cc) catch |err| std.log.debug("no preview: {}", .{err});
}

fn sendPreview(cc: *ControlCenter) !void {
    const server = cc.server;
    const live = cc.slider_live;
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    if (server.config.path.len == 0) return;
    var text: []const u8 = try std.Io.Dir.cwd().readFileAlloc(server.io, server.config.path, a, .limited(1 << 20));
    if (live.theme) text = try loader.withThemeOverrides(a, text, theme.global, server.config.theme_defaults, server.config.theme_base);
    if (live.night_light) text = try setting_save.withNightLight(a, text, "temperature", server.config.night_light.temperature);
    inline for (compositor_keys, 0..) |key, index| {
        if (live.compositor[index] and comptime !std.mem.eql(u8, key, "window_gap"))
            text = try setting_save.withCompositor(a, text, key, @field(server.config.compositor, key));
    }
    try server.link.preview(text);
}

/// Write everything a drag changed. The preview ends once the file has it.
pub fn flush(cc: *ControlCenter) void {
    const live = cc.slider_live;
    if (!pending(live)) return;
    cc.slider_live = .{ .sent_ms = live.sent_ms };
    const server = cc.server;
    if (live.theme) @import("sections/appearance_themes.zig").saveThemeChange(server, live.theme_geometry);
    var committed = live.night_light;
    if (live.night_light) {
        save_jobs.queue(server, setting_save.saveNightLight, .{ "temperature", server.config.night_light.temperature }, .{}) catch |err| {
            std.log.warn("could not save night_light temperature: {}", .{err});
        };
    }
    inline for (compositor_keys, 0..) |key, index| {
        if (live.compositor[index]) {
            committed = true;
            saveKey(server, key);
        }
    }
    server.endPreviewAfterSaves();
    // Theme commits refresh from saveThemeChange. These writes would otherwise
    // wait for the config watcher before the readout matches the file.
    if (committed) if (server.input.open_control_center) |open| open.refresh();
}

fn saveKey(server: *Server, comptime key: []const u8) void {
    const value = @field(server.config.compositor, key);
    save_jobs.queue(server, setting_save.saveCompositor, .{ key, value }, .{}) catch |err| {
        std.log.warn("could not save {s}: {}", .{ key, err });
    };
}
