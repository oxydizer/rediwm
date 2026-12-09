//! Input cursor: theme, named shapes, busy cursor and holds.

const std = @import("std");
const wl = @import("wayland").server.wl;
const Input = @import("../Input.zig");
const wlr = @import("wlroots");
const cursor_theme = @import("../cursor_theme.zig");
const log = std.log.scoped(.input);

pub fn createCursorManager(theme: []const u8, size: u32) ?*wlr.XcursorManager {
    var buf: [128]u8 = undefined;
    const name: ?[*:0]const u8 = if (cursor_theme.managerTheme(theme)) |found|
        (std.fmt.bufPrintSentinel(&buf, "{s}", .{found}, 0) catch return null).ptr
    else
        null;
    return wlr.XcursorManager.create(name, size) catch null;
}

pub fn rememberCursorTheme(input: *Input, theme: []const u8, size: u32) void {
    input.cursor_theme_len = @min(theme.len, input.cursor_theme_name.len);
    @memcpy(input.cursor_theme_name[0..input.cursor_theme_len], theme[0..input.cursor_theme_len]);
    input.cursor_theme_size = size;
}

pub fn cursorThemeName(input: *const Input) []const u8 {
    return input.cursor_theme_name[0..input.cursor_theme_len];
}

/// Config reload: switch to a changed `cursor_theme`/`cursor_size`.
pub fn applyCursorTheme(input: *Input, theme: []const u8, size: u32) void {
    applyCursorThemeImpl(input, theme, size, false);
}

/// An installed pack can replace cursor bytes without changing its name.
pub fn reloadCursorTheme(input: *Input) void {
    applyCursorThemeImpl(input, input.server.config.input.cursor_theme, input.server.config.input.cursor_size, true);
}

pub fn applyCursorThemeImpl(input: *Input, theme: []const u8, size: u32, force: bool) void {
    if (!force and size == input.cursor_theme_size and std.mem.eql(u8, theme, input.cursor_theme_name[0..input.cursor_theme_len])) return;
    const mgr = createCursorManager(theme, size) orelse {
        log.warn("cursor theme '{s}' at size {d}: could not create manager", .{ theme, size });
        return;
    };
    // wlr_cursor keeps the manager of its current xcursor image; drop that
    // image before destroying the old manager. Client surface cursors hold
    // no manager and stay.
    if (input.cursor_source == .default or input.cursor_source == .theme) input.cursor.unsetImage();
    input.cursor_mgr.destroy();
    input.cursor_mgr = mgr;
    input.rememberCursorTheme(theme, size);
    mgr.load(1) catch {};
    var iterator = input.server.outputs.iterator(.forward);
    while (iterator.next()) |out| mgr.load(out.wlr_output.scale) catch {};
    if (input.server.xwayland) |xwayland| xwayland.applyCursor();
    switch (input.cursor_source) {
        .theme => if (input.cursor_name) |name| input.showXcursor(name),
        .default => {
            input.default_cursor_applied = false;
            input.setDefaultCursor();
        },
        // A client surface cursor is not ours to replace; the next enter
        // or shape request picks up the new theme.
        .surface, .hidden => {},
    }
}

/// Load the configured theme at every output scale.
pub fn refreshOutputScales(input: *Input) void {
    var it = input.server.outputs.iterator(.forward);
    while (it.next()) |out| loadOutputScale(input, out.wlr_output.scale);
}

pub fn loadOutputScale(input: *Input, scale: f32) void {
    input.cursor_mgr.load(scale) catch |err| log.warn("cursor theme at scale {d}: {}", .{ scale, err });
}

pub fn setDefaultCursor(input: *Input) void {
    const busy = input.server.launch_feedback.busy() and input.cursor_mgr.getXcursor("progress", 1) != null;
    if (input.default_cursor_applied and input.default_cursor_busy == busy) return;
    input.default_cursor_busy = busy;
    input.default_cursor_applied = true;
    input.cursor_source = .default;
    if (busy) {
        // Launch feedback: an app is starting. wlroots animates the spinner.
        input.showXcursor("progress");
        input.cursor_name = "progress";
        return;
    }
    input.showXcursor("default");
    input.cursor_name = "default";
}

pub fn showXcursor(input: *Input, name: [*:0]const u8) void {
    input.client_cursor.clear();
    if (input.cursor_holds.count() == 0) input.cursor.setXcursor(input.cursor_mgr, name);
}

pub const Hold = enum { startup, edge_chevrons };

pub fn cursorImageHidden(input: *const Input) bool {
    return input.cursor_holds.count() != 0 or input.cursor_source == .hidden or
        (input.cursor_source == .surface and input.client_cursor.surface == null);
}

/// Keep client images and hotspots current even while a shell cue owns the pointer image.
pub const ClientCursor = struct {
    surface: ?*wlr.Surface = null,
    hotspot_x: i32 = 0,
    hotspot_y: i32 = 0,
    destroy: wl.Listener(*wlr.Surface) = .init(destroyed),

    pub fn clear(self: *ClientCursor) void {
        if (self.surface != null) self.destroy.link.remove();
        self.surface = null;
    }

    fn destroyed(listener: *wl.Listener(*wlr.Surface), _: *wlr.Surface) void {
        const self: *ClientCursor = @fieldParentPtr("destroy", listener);
        self.clear();
    }
};

pub fn setClientCursor(input: *Input, surface: ?*wlr.Surface, hotspot_x: i32, hotspot_y: i32) void {
    const client = &input.client_cursor;
    client.clear();
    client.surface = surface;
    client.hotspot_x = hotspot_x;
    client.hotspot_y = hotspot_y;
    if (surface) |image| image.events.destroy.add(&client.destroy);
    input.default_cursor_applied = false;
    input.cursor_source = if (surface != null) .surface else .hidden;
    input.cursor_name = null;
    if (input.cursor_holds.count() == 0) input.cursor.setSurface(surface, hotspot_x, hotspot_y);
}

pub fn setCursorHeld(input: *Input, reason: Hold, held: bool) void {
    if (input.cursor_holds.contains(reason) == held) return;
    if (held) {
        input.cursor_holds.insert(reason);
        input.cursor.unsetImage();
        return;
    }
    input.cursor_holds.remove(reason);
    if (input.cursor_holds.count() != 0) return;
    switch (input.cursor_source) {
        .default, .theme => if (input.cursor_name) |name| input.showXcursor(name),
        .surface => {
            const client = &input.client_cursor;
            input.cursor.setSurface(client.surface, client.hotspot_x, client.hotspot_y);
        },
        .hidden => {},
    }
}

/// Launch feedback started or ended: swap the arrow for the progress cursor
/// (or back) wherever the default cursor is showing.
pub fn refreshBusyCursor(input: *Input) void {
    if (input.cursor_source == .default) input.setDefaultCursor();
}

/// Cursor over compositor-drawn UI: the text cursor over editable fields,
/// otherwise the arrow (buttons and menus keep the arrow, as on other desktops).
pub fn setShellCursor(input: *Input, over_text: bool) void {
    if (over_text) input.setNamedCursor("text") else input.setDefaultCursor();
}

pub fn setNamedCursor(input: *Input, name: [*:0]const u8) void {
    input.default_cursor_applied = false;
    input.showXcursor(name);
    input.cursor_source = .theme;
    input.cursor_name = name;
}
