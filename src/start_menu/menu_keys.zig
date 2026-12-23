//! Keyboard: activating results, key handling, query editing and result navigation.

const i18n = @import("i18n");
const std = @import("std");
const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");
const xkb = @import("xkbcommon");
const gpa = @import("../main.zig").gpa;
const anim = @import("ui").anim;
const Output = @import("../Output.zig");
const ui = @import("ui");
const clipboard = @import("../clipboard.zig");
const launch = @import("launch.zig");
const model_mod = @import("model.zig");
const Category = model_mod.Category;
const log = std.log.scoped(.start_menu);
const StartMenu = @import("StartMenu.zig");
const menu_start = @import("menu_start.zig");
const menu_windows = @import("menu_windows.zig");
const menu_list = @import("menu_list.zig");

pub fn activateSelected(menu: *StartMenu) void {
    if (menu_start.activateTile(menu)) return;
    menu_list.activate(menu, menu.model.selected_index);
}

pub fn activateResult(menu: *StartMenu, index: usize) void {
    // A running app opens to its windows rather than launching another.
    if (!menu.model.launching and menu_windows.open(menu, index)) return;
    menu.launchResult(index);
}

pub fn launchResult(menu: *StartMenu, index: usize) void {
    if (index >= menu.model.results.len or menu.model.launching) return;
    const result = menu.model.results[index];

    if (result.is_loading) return;

    if (result.is_settings) {
        if (Output.fromWlr(menu.wlr_output)) |output| {
            output.closeStartMenu();
            output.toggleControlCenter();
        }
        return;
    }

    if (result.app_entry) |entry| {
        menu.model.launching = true;
        launch.launch(gpa, menu.server, entry) catch |err| {
            menu.model.launching = false;
            log.err("launch failed: {s}", .{@errorName(err)});
            menu.model.error_msg = i18n.tr("Launch failed. The application may have been removed.");
            menu.buildTree();
            menu.requestRepaint();
            return;
        };

        // Spawn successful: close start menu
        if (Output.fromWlr(menu.wlr_output)) |output| {
            output.closeStartMenu();
        }
    }
}

pub fn handleKey(
    menu: *StartMenu,
    keysym: xkb.Keysym,
    state: wl.Keyboard.KeyState,
    utf8: ?[]const u8,
    mods: wlr.Keyboard.ModifierMask,
) bool {
    const edit_mods = ui.input.Mods{ .shift = mods.shift };
    if (state == .released) return true;
    if (menu.mode == .emoji) {
        if (@import("menu_emoji.zig").key(menu, keysym, mods)) return true;
    } else if (menu.mode == .clipboard) {
        if (@import("menu_clipboard.zig").key(menu, keysym, mods)) return true;
    } else if (startKey(menu, keysym, mods)) return true;

    // Pressed:
    switch (keysym) {
        xkb.Keysym.Escape => {
            if (Output.fromWlr(menu.wlr_output)) |output| output.closeStartMenu();
            return true;
        },
        xkb.Keysym.Return => {
            menu.activateSelected();
            return true;
        },
        xkb.Keysym.Up => {
            menu.navigateResults(-1);
            return true;
        },
        xkb.Keysym.Down => {
            menu.navigateResults(1);
            return true;
        },
        xkb.Keysym.Page_Up => {
            menu.navigateResults(-5);
            return true;
        },
        xkb.Keysym.Page_Down => {
            menu.navigateResults(5);
            return true;
        },
        xkb.Keysym.BackSpace => return menu.editKey(.backspace, edit_mods),
        xkb.Keysym.Delete => return menu.editKey(.delete, edit_mods),
        xkb.Keysym.Left => return menu.editKey(.left, edit_mods),
        xkb.Keysym.Right => return menu.editKey(.right, edit_mods),
        xkb.Keysym.Home => return menu.editKey(.home, edit_mods),
        xkb.Keysym.End => return menu.editKey(.end, edit_mods),
        else => {
            if (mods.ctrl) {
                // Match on the *unshifted* keysym so Ctrl+Shift+A is still
                // select-all, and accept both cases for layouts that
                // report them differently.
                switch (keysym) {
                    xkb.Keysym.a, xkb.Keysym.A => return menu.editKey(.select_all, edit_mods),
                    xkb.Keysym.c, xkb.Keysym.C => return menu.editKey(.copy, edit_mods),
                    xkb.Keysym.x, xkb.Keysym.X => return menu.editKey(.cut, edit_mods),
                    xkb.Keysym.v, xkb.Keysym.V => {
                        // Asynchronous: the text arrives from the seat's
                        // selection source down a pipe, and comes back
                        // through `onPasted` as a `.paste` key.
                        clipboard.requestText(menu.server, *StartMenu, onPasted, menu);
                        return true;
                    },
                    else => return false,
                }
            }
            if (utf8) |txt| {
                if (txt.len > 0 and txt[0] >= 32) {
                    return menu.editKey(.{ .char = txt }, edit_mods);
                }
            }
        },
    }
    return false;
}

/// The start menu's own keys: Tab switches between Pinned & Recent and All,
/// arrows move over the tiles, and Escape clears a search before closing.
fn startKey(menu: *StartMenu, keysym: xkb.Keysym, mods: wlr.Keyboard.ModifierMask) bool {
    if (mods.ctrl or mods.alt or mods.logo) return false;
    if (menu.drill != null and !mods.shift and menu_windows.key(menu, keysym)) return true;
    switch (keysym) {
        xkb.Keysym.Tab, xkb.Keysym.ISO_Left_Tab => {
            menu.syncQueryState();
            menu_start.setView(menu, if (menu.view == .home) .all else .home);
            return true;
        },
        xkb.Keysym.Escape => return menu_start.clearQuery(menu),
        xkb.Keysym.Left, xkb.Keysym.Right => {
            if (mods.shift) return false;
            const right = keysym == xkb.Keysym.Right;
            if (menu_start.moveTile(menu, if (right) .right else .left)) return true;
            // Sideways in the launcher's two-column All list; else the caret.
            if (menu.drill != null or !menu_list.twoColumns(menu)) return false;
            menu_list.move(menu, if (right) 1 else -1);
            return true;
        },
        xkb.Keysym.Up => return menu_start.moveTile(menu, .up),
        xkb.Keysym.Down => return menu_start.moveTile(menu, .down),
        else => return false,
    }
}

/// Which held keys `Keyboard` repeats into the menu: typing and caret
/// keys in the search box, and moving through the results. Home/End are
/// already at the extremes; Return, Escape and Tab are actions.
pub fn keyRepeats(menu: *const StartMenu, keysym: xkb.Keysym, utf8: []const u8) bool {
    if (menu.mode == .clipboard and (keysym == xkb.Keysym.Delete or @import("menu_clipboard.zig").pinKey(menu, keysym))) return false;
    const repeat_keys = @import("../input/repeat_keys.zig");
    return repeat_keys.editing(keysym, utf8) or repeat_keys.navigation(keysym);
}

/// Runs one editing key against the focused field, then does whatever it
/// asked for: put text on the clipboard, rebuild the results if the value
/// changed, or just repaint if only the caret moved.
pub fn editKey(menu: *StartMenu, key: ui.input.Key, mods: ui.input.Mods) bool {
    const allocator = menu.tree_arena.allocator();
    const outcome = menu.dispatcher.keyEvent(allocator, key, mods) catch return true;
    // Before any rebuild: this is arena memory, and `onQueryEdited` is
    // about to reset the arena under it. `copyText` keeps its own copy.
    if (outcome.copy) |text| {
        defer allocator.free(text);
        clipboard.copyText(menu.server, text);
    }
    menu.syncQueryState();
    if (editsValue(key)) menu.onQueryEdited() else menu.requestRepaint();
    return true;
}

pub fn editsValue(key: ui.input.Key) bool {
    return switch (key) {
        .char, .paste, .backspace, .delete, .cut => true,
        else => false,
    };
}

/// Copies the caret and selection out of the widget, which the next
/// `buildTree` will destroy, and into the menu, which outlives it.
pub fn syncQueryState(menu: *StartMenu) void {
    const focused = menu.dispatcher.focused orelse return;
    if (std.meta.activeTag(focused.kind) != .text_input) return;
    menu.query_cursor = focused.kind.text_input.cursor_pos;
    menu.query_anchor = focused.kind.text_input.selection_anchor;
}

/// Clipboard text arriving some frames after the Ctrl+V that asked for
/// it. The menu may be gone by then; `clipboard` drops the request when
/// its owner is destroyed, so reaching here means it is still alive.
pub fn onPasted(menu: *StartMenu, text: []const u8) void {
    if (text.len == 0) return;
    // Newlines would be invisible in a one-line field and a tab would
    // read as a category switch; take the first line, as GTK does.
    const first_line = text[0 .. std.mem.indexOfAny(u8, text, "\r\n") orelse text.len];
    if (first_line.len == 0) return;
    _ = menu.editKey(.{ .paste = first_line }, .{});
}

/// Up/Down (and pages) through the list; the launcher's two-column All list
/// moves a line at a time.
pub fn navigateResults(menu: *StartMenu, delta: isize) void {
    menu_list.move(menu, if (menu_list.twoColumns(menu)) delta * 2 else delta);
}

pub fn ensureSelectedVisible(menu: *StartMenu) void {
    menu_list.ensureSelectedVisible(menu);
}

pub fn onQueryEdited(menu: *StartMenu) void {
    menu.card_selection = null;
    menu.drill = null;
    menu.hover_item = null;
    // Read text input value back into model
    if (menu.dispatcher.focused) |focused| {
        if (std.meta.activeTag(focused.kind) == .text_input) {
            const val = focused.kind.text_input.value;
            if (menu.mode == .emoji) return @import("menu_emoji.zig").search(menu, val);
            if (menu.mode == .clipboard) return @import("menu_clipboard.zig").search(menu, val);
            const snap = menu.server.start_menu_catalog.retainSnapshot();
            defer snap.release();
            menu.model.setQuerySnapshot(val, snap) catch {};
            menu_start.syncCategory(menu);
            menu.buildTree();
            menu.requestRepaint();
        }
    }
}

pub fn onQueryChanged(_: ?*anyopaque, _: usize, _: []const u8) void {}
