//! Input cursor: theme, named shapes, busy cursor and holds.

const std = @import("std");
const wl = @import("wayland").server.wl;
const Input = @import("../Input.zig");
const wlr = @import("wlroots");
const cursor_theme = @import("../cursor_theme.zig");
const hypr_cursor = @import("hypr_cursor.zig");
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

pub fn hyprcursorThemeName(input: *const Input) []const u8 {
    return hypr_cursor.requested(input);
}

/// Resolve preview handedness from installed runtime state, not saved preferences.
pub fn dragPreviewHand(input: *const Input) @import("../ui/drag_preview.zig").Hand {
    return @import("../drag_preview_handedness.zig").activeHand(
        cursorThemeName(input),
        if (input.hypr.theme != null) hyprcursorThemeName(input) else null,
    );
}

/// Config reload: switch to a changed `cursor_theme`/`cursor_size`, and the
/// Hyprcursor id already stored on the running config.
pub fn applyCursorTheme(input: *Input, theme: []const u8, size: u32) void {
    _ = applyCursorThemeImpl(input, theme, input.server.config.input.hyprcursor_theme, size, false, false);
}

/// An installed pack can replace cursor bytes without changing its name.
pub fn reloadCursorTheme(input: *Input) void {
    const cfg = input.server.config.input;
    _ = applyCursorThemeImpl(input, cfg.cursor_theme, cfg.hyprcursor_theme, cfg.cursor_size, true, false);
}

/// `picker` refuses a replacement that does not fully prepare: a failed
/// Hyprcursor or Xcursor load leaves the running managers, the remembered
/// theme names, the cursor size, the displayed cursor, the animation and
/// Xwayland exactly as they were. A reload keeps the requested Hyprcursor
/// id, drops a native theme that will not load and draws the companion.
pub fn applyCursorThemeImpl(input: *Input, theme: []const u8, hypr_id: []const u8, size: u32, force: bool, picker: bool) bool {
    defer input.server.shell.cursor_preferences.publish();
    const same_xcursor = size == input.cursor_theme_size and std.mem.eql(u8, theme, cursorThemeName(input));
    const same_hypr = std.mem.eql(u8, hypr_id, hypr_cursor.requested(input));
    if (!force and same_xcursor and same_hypr and !input.hypr.failed) return true;
    if (!(force or !same_xcursor)) {
        // The companion keeps drawing; only the Hyprcursor id moves.
        const installed = hypr_cursor.installId(input, if (input.server.greeter_mode) "" else hypr_id, picker, force);
        if (installed and input.hypr.theme == null) redisplayXcursor(input);
        return installed;
    }
    return replaceCursorTheme(input, theme, hypr_id, size, picker);
}

/// Replace the companion, and the Hyprcursor theme with it, as one step:
/// every replacement component is prepared before either side is published,
/// so a refusal retires only prepared-but-unused resources.
fn replaceCursorTheme(input: *Input, theme: []const u8, hypr_id: []const u8, size: u32, picker: bool) bool {
    // Preparation: the replacement companion at every output scale.
    const mgr = createCursorManager(theme, size) orelse {
        log.warn("cursor theme '{s}' at size {d}: could not create manager", .{ theme, size });
        return false;
    };
    mgr.load(1) catch {};
    var iterator = input.server.outputs.iterator(.forward);
    while (iterator.next()) |out| mgr.load(out.wlr_output.scale) catch {};

    // Preparation: the replacement Hyprcursor theme and its initial raster.
    // A companion change moves the cursor size or name, so an unchanged id
    // is re-rendered too; only a refusal below keeps the running theme.
    const id = if (input.server.greeter_mode) "" else hypr_id;
    var staged: ?hypr_cursor.Staged = null;
    if (id.len != 0) {
        staged = hypr_cursor.prepareId(input, id, size) catch |err| blk: {
            hypr_cursor.refuseId(input, id, picker, err);
            if (picker) {
                // Nothing was published: abandon the prepared manager and
                // keep the running theme, displayed cursor and Xwayland
                // untouched.
                mgr.destroy();
                return false;
            }
            // Reload: the id stays requested and the companion draws below.
            break :blk null;
        };
    }

    // Commit: publish the replacement companion. wlr_cursor keeps the
    // manager of its current xcursor image; drop that image before
    // destroying the old manager. Client surface cursors hold no manager
    // and stay.
    if (input.cursor_source == .default or input.cursor_source == .theme) input.cursor.unsetImage();
    input.cursor_mgr.destroy();
    input.cursor_mgr = mgr;
    input.rememberCursorTheme(theme, size);
    if (input.server.xwayland) |xwayland| xwayland.applyCursor();

    // Commit: publish the Hyprcursor side. commitId redisplay()s when a
    // native theme is active; an empty id clears it, and a refused reload
    // cleared it during preparation. Both of those draw the new companion.
    if (staged) |prepared| {
        hypr_cursor.commitId(input, prepared, id);
    } else if (id.len == 0) {
        hypr_cursor.clear(input);
    }
    if (input.hypr.theme == null) redisplayXcursor(input);
    return true;
}

fn redisplayXcursor(input: *Input) void {
    switch (input.cursor_source) {
        .theme => if (input.cursor_name) |name| showResolved(input, name),
        .default => {
            input.default_cursor_applied = false;
            input.setDefaultCursor();
        },
        .surface, .hidden => {},
    }
}

/// Load the configured theme at every output scale.
pub fn refreshOutputScales(input: *Input) void {
    var iterator = input.server.outputs.iterator(.forward);
    while (iterator.next()) |out| {
        input.cursor_mgr.load(out.wlr_output.scale) catch |err| {
            log.warn("cursor theme at scale {d}: {}", .{ out.wlr_output.scale, err });
        };
    }
    hypr_cursor.noteScale(input);
}

pub fn setDefaultCursor(input: *Input) void {
    const busy = input.server.launch_feedback.busy() and
        (hypr_cursor.has(input, "progress") or input.cursor_mgr.getXcursor("progress", 1) != null);
    if (input.default_cursor_applied and input.default_cursor_busy == busy) return;
    input.default_cursor_busy = busy;
    input.default_cursor_applied = true;
    input.cursor_source = .default;
    if (busy) {
        // Launch feedback: an app is starting. The theme animates the spinner.
        input.cursor_name = "progress";
        showResolved(input, "progress");
        return;
    }
    input.cursor_name = "default";
    showResolved(input, "default");
}

pub fn showXcursor(input: *Input, name: [*:0]const u8) void {
    input.client_cursor.clear();
    hypr_cursor.disarm(input);
    if (input.cursor_holds.count() == 0) input.cursor.setXcursor(input.cursor_mgr, name);
}

fn showResolved(input: *Input, name: [*:0]const u8) void {
    input.client_cursor.clear();
    if (input.cursor_holds.count() != 0) return;
    if (hypr_cursor.show(input, name)) return;
    hypr_cursor.disarm(input);
    input.cursor.setXcursor(input.cursor_mgr, name);
}

pub const Hold = enum { startup, edge_chevrons, greeter_leave };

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
    hypr_cursor.disarm(input);
    if (input.cursor_holds.count() == 0) input.cursor.setSurface(surface, hotspot_x, hotspot_y);
}

pub fn setCursorHeld(input: *Input, reason: Hold, held: bool) void {
    if (input.cursor_holds.contains(reason) == held) return;
    if (held) {
        input.cursor_holds.insert(reason);
        hypr_cursor.disarm(input);
        input.cursor.unsetImage();
        return;
    }
    input.cursor_holds.remove(reason);
    if (input.cursor_holds.count() != 0) return;
    switch (input.cursor_source) {
        .default, .theme => if (input.cursor_name) |name| showResolved(input, name),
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
    input.cursor_source = .theme;
    input.cursor_name = name;
    if (hypr_cursor.has(input, name) or input.cursor_mgr.getXcursor(name, 1) != null) {
        showResolved(input, name);
        return;
    }
    input.setDefaultCursor();
}
