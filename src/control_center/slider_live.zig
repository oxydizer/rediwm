//! Settings sliders preview while the pointer is down and write the configuration
//! once on release. A step from the keyboard or a typed value commits immediately
//! (`pointer_down` is false). Window refit waits for that commit: doing it on
//! every step configures every tiled and maximized client.

const save_jobs = @import("../config_runtime/save_jobs.zig");
const std = @import("std");
const theme = @import("ui").theme;
const text = @import("ui").text;
const setting_save = @import("config").setting_save;
const Server = @import("../Server.zig");
const ControlCenter = @import("ControlCenter.zig");
const main = @import("../main.zig");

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

pub const Preview = enum { none, bar, chrome };

pub const Live = struct {
    /// Painted on the next frame. Cleared without painting when the drag commits first.
    preview: Preview = .none,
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
    if (live.preview != .none or live.theme or live.night_light) return true;
    for (live.compositor) |on| if (on) return true;
    return false;
}

/// Record a `[compositor]` key to write on release. False when this change
/// should write now (keyboard, typed value, or a click that has already released).
pub fn hold(cc: *ControlCenter, comptime key: []const u8) bool {
    if (!cc.pointer_down) return false;
    cc.slider_live.compositor[keyIndex(key)] = true;
    return true;
}

pub fn holdNightLight(cc: *ControlCenter) bool {
    if (!cc.pointer_down) return false;
    cc.slider_live.night_light = true;
    return true;
}

/// `theme.global` is already updated. Geometry previews the bar only; other
/// theme fields also repaint window chrome. Neither writes or refits windows.
pub fn holdTheme(cc: *ControlCenter, geometry: bool) void {
    cc.slider_live.theme = true;
    if (geometry) cc.slider_live.theme_geometry = true;
    cc.slider_live.preview = if (geometry) .bar else .chrome;
    cc.server.scheduleFrames();
}

/// Once a frame, before the taskbar paints, so a drag keeps up with the pointer
/// without repeating the work for every motion event.
pub fn applyPreview(cc: *ControlCenter) void {
    const preview = cc.slider_live.preview;
    if (preview == .none) return;
    cc.slider_live.preview = .none;
    switch (preview) {
        .none => {},
        .bar => cc.server.previewTaskbarGeometry(),
        .chrome => previewChrome(cc.server),
    }
}

fn previewChrome(server: *Server) void {
    text.setFontPreferences(theme.global.font, theme.global.mono_font, theme.global.font_rendering);
    // The bar picks up colors and metrics. Windows stay where they are.
    server.previewTaskbarGeometry();
    var tops = server.world.toplevels.iterator(.forward);
    while (tops.next()) |toplevel| toplevel.repaintTheme();
    if (server.input.open_start_menu) |menu| {
        menu.buildTree();
        menu.relayout();
    }
}

/// Snapped windows follow `[compositor] window_gap`.
pub fn refitTiledWindows(server: *Server) void {
    var iterator = server.world.toplevels.iterator(.forward);
    while (iterator.next()) |toplevel| {
        const tile = toplevel.tile orelse continue;
        if (!toplevel.in_world) continue;
        const output = toplevel.currentOutput() orelse continue;
        toplevel.setTiledOn(output, tile);
    }
    server.scheduleFrames();
    server.world.workspaces.tiler.schedule(server);
}

/// Write everything a drag changed and apply what the preview skipped
/// (the file, and window refit when the reserved strip or the gap changed).
pub fn flush(cc: *ControlCenter) void {
    const live = cc.slider_live;
    if (!pending(live)) return;
    cc.slider_live = .{};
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
            if (comptime std.mem.eql(u8, key, "window_gap")) refitTiledWindows(server);
            if (comptime std.mem.eql(u8, key, "dock_height")) {
                if (@import("../Dock.zig").reserves(&server.config.compositor)) server.applyTaskbarPosition();
            }
            saveKey(server, key);
        }
    }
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
