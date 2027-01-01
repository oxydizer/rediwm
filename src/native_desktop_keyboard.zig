//! Shortcut, IME and keyboard dispatch.

const std = @import("std");
const c = @import("c_gfx");
const native = @import("c_native");
const config = @import("config");
const desktop = @import("desktop/app.zig");
const auth_enabled = @import("native_options").auth;
const Host = @import("native_desktop.zig").Host;
const ui = @import("ui");
const kit = @import("app_kit");
const Bar = @import("taskbar/native.zig");
const from = Host.from;

// Use the existing app-kit XKB, Compose and repeat handling. The desktop
// model also reads its modifiers during pointer dispatch.
pub const KeyTarget = struct {
    model: *desktop.App,
    bar: *Bar,
    host: *Host,
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,

    pub fn handleKey(self: *KeyTarget, sym: u32, text: []const u8) void {
        switch (self.bar.activeMenu()) {
            .none => return self.model.key(sym, text),
            .picker => self.bar.picker.key(sym),
            .emoji => {
                if (self.ctrl and !self.alt and sym == c.XKB_KEY_period) self.bar.emoji.dismiss() else self.bar.emoji.key(sym, if (self.alt or self.ctrl) "" else text, self.ctrl, self.shift);
                self.host.runEmojiSelection();
            },
            .settings => self.bar.settings.key(sym, self.shift),
            .volume => {
                self.bar.volume.key(sym, self.shift);
                self.bar.runMenuRequests();
            },
            .tray => {
                self.bar.tray.authorize(native.desktop_hardware_active(self.host.server));
                self.bar.tray.key(sym);
            },
            .sources => {
                self.host.updateSourceAuthorization();
                self.bar.sources.key(sym, self.shift);
            },
            .network => {
                self.host.updateNetworkAuthorization();
                self.bar.network.key(sym, text, self.ctrl, self.shift, self.alt);
                self.bar.runMenuRequests();
            },
            .battery => {
                self.host.updateNetworkAuthorization();
                self.bar.battery.key(sym, self.shift);
            },
            .calendar => self.bar.calendar.key(sym),
            .power_menu => {
                _ = self.bar.power_menu.key(sym, self.shift);
                self.host.runPowerSelection();
            },
            .window_menu => self.bar.window_menu.key(self.host.server, sym),
            .workspace_menu => {
                self.bar.workspace_selection = self.bar.workspace_menu.key(sym, self.shift);
                self.host.runWorkspaceSelection();
            },
            .transfers => {
                if (self.bar.transfer_model) |model| self.bar.transfer_intent = self.bar.transfers.key(model, sym, self.shift);
                self.host.runTransferIntent();
            },
            .notices => _ = self.bar.notices.key(sym, self.shift),
            .start => {
                if (self.ctrl and !self.alt) switch (sym) {
                    c.XKB_KEY_c, c.XKB_KEY_C => return self.host.copyStart(false),
                    c.XKB_KEY_x, c.XKB_KEY_X => return self.host.copyStart(true),
                    c.XKB_KEY_v, c.XKB_KEY_V => return self.host.pasteStart(),
                    else => {},
                };
                self.bar.start.key(self.model, sym, if (self.alt or self.ctrl) "" else text, self.ctrl, self.shift);
                self.bar.runMenuRequests();
            },
        }
        self.bar.layoutMenu();
        self.bar.dirty = true;
    }

    pub fn keyRepeats(self: *KeyTarget, sym: u32, text: []const u8) bool {
        return switch (self.bar.activeMenu()) {
            .none => self.model.keyRepeats(sym, text),
            .network => self.bar.network.keyRepeats(sym, text, self.ctrl, self.alt),
            .start => !self.ctrl and !self.alt and switch (sym) {
                c.XKB_KEY_BackSpace, c.XKB_KEY_Delete, c.XKB_KEY_Left, c.XKB_KEY_Right, c.XKB_KEY_Up, c.XKB_KEY_Down, c.XKB_KEY_Page_Up, c.XKB_KEY_Page_Down => true,
                else => text.len > 0 and text[0] >= ' ' and text[0] != 127,
            },
            .workspace_menu => !self.ctrl and !self.alt and switch (sym) {
                c.XKB_KEY_Left, c.XKB_KEY_Right, c.XKB_KEY_Up, c.XKB_KEY_Down => true,
                else => false,
            },
            .transfers => !self.ctrl and !self.alt and (sym == c.XKB_KEY_Up or sym == c.XKB_KEY_Down),
            else => false,
        };
    }
};

pub const Keys = struct {
    app: *KeyTarget,
    locale: []const u8,
    xkb_context: ?*c.xkb_context = null,
    xkb_state: ?*c.xkb_state = null,
    compose: ui.compose.Compose = .{},
    key_repeat: ui.key_repeat.KeyRepeat = .{},
    menu: Bar.Menu = .none,

    pub const keyboard = kit.Keyboard(Keys);
    pub const deliverKey = keyboard.deliverKey;
    pub const appRepeats = keyboard.appRepeats;

    // Services can also close a menu between input events. A held key and
    // an unfinished composition belong to the target that received them.
    pub fn syncMenu(self: *Keys) bool {
        const active = self.app.bar.activeMenu();
        if (active == self.menu) return false;
        self.menu = active;
        self.reset();
        return true;
    }

    pub fn reset(self: *Keys) void {
        self.key_repeat.stop();
        self.compose.reset();
    }

    pub fn deinit(self: *Keys) void {
        if (self.xkb_state) |state| c.xkb_state_unref(state);
        if (self.xkb_context) |context| c.xkb_context_unref(context);
        self.compose.deinit();
        ui.compose.flushTable();
    }
};

pub fn shortcut(context: ?*anyopaque, code: u32) callconv(.c) c_int {
    if (code > std.math.maxInt(u32) - 8) return native.SHORTCUT_NONE;
    const self = from(context);
    const state = self.keys.xkb_state orelse return native.SHORTCUT_NONE;
    const logo = c.xkb_state_mod_name_is_active(state, "Mod4", c.XKB_STATE_MODS_EFFECTIVE) > 0;
    const sym = c.xkb_state_key_get_one_sym(state, code + 8);
    const mods: config.keybinds.ModifierMask = .{ .ctrl = self.target.ctrl, .alt = self.target.alt, .shift = self.target.shift, .logo = logo };
    const mapping = @import("native_shortcut.zig");
    if (mods.ctrl and !mods.alt and !mods.logo and (sym == c.XKB_KEY_Tab or sym == c.XKB_KEY_ISO_Left_Tab) and !self.bar.menuOpen()) {
        const forward = sym == c.XKB_KEY_Tab and !mods.shift;
        if (@import("native_tab_group.zig").cycleKey(@ptrCast(@alignCast(self.server)), forward)) |goes| return switch (goes) {
            .step => if (forward) native.SHORTCUT_TAB_NEXT else native.SHORTCUT_TAB_PREVIOUS,
            .client => native.SHORTCUT_NONE,
        };
    }
    // A loaded configuration is authoritative, including unbound and
    // explicitly disabled shortcuts. Hard-coded defaults are only for
    // the no-configuration recovery path.
    if (self.preferences) |*prefs| return mapping.configured(prefs.lookupKeybind(mods, @fromBackingInt(sym)), auth_enabled, @import("native_options").recorder);
    return mapping.fallback(mods, sym, auth_enabled, @import("native_options").recorder);
}

// Standalone Super matches Classic's modifier gesture, not a configured
// chord. The seat establishes the physical press/release lease and delivers
// the ordinary release before calling us to change keyboard ownership.
pub fn superTap(context: ?*anyopaque, code: u32, pressed: bool) callconv(.c) bool {
    const self = from(context);
    if (!native.desktop_hardware_active(self.server) or self.pickerStillValid()) return false;
    const app = if (self.app) |*value| value else return false;
    if (self.bar.activeMenu() != .none and self.bar.activeMenu() != .start) return false;
    if (!self.bar.visible or self.bar.work.width <= 0 or self.bar.work.height <= 0) return false;
    if (pressed) {
        if (code > std.math.maxInt(u32) - 8) return false;
        const state = self.keys.xkb_state orelse return false;
        const sym = c.xkb_state_key_get_one_sym(state, code + 8);
        const start_tap = @import("input/start_tap.zig");
        if (!start_tap.superSymbol(sym)) return false;
        // Respect explicit bindings (including unsupported/no-op actions).
        const mods: config.keybinds.ModifierMask = .{
            .ctrl = self.target.ctrl,
            .alt = self.target.alt,
            .shift = self.target.shift,
            .logo = c.xkb_state_mod_name_is_active(state, "Mod4", c.XKB_STATE_MODS_EFFECTIVE) > 0,
        };
        if (mods.ctrl or mods.alt or mods.shift or mods.logo) return false;
        const bound = if (self.preferences) |*prefs| prefs.lookupKeybind(mods, @fromBackingInt(sym)) != null else false;
        return start_tap.symbolAllowed(sym, false, bound);
    }
    const was_open = self.bar.start.open;
    self.text_paste.cancel();
    self.shell_ime.retire(&self.bar, app);
    self.bar.dismiss();
    if (!was_open) self.bar.start.showMode(app, .start);
    self.bar.layoutMenu();
    self.bar.dirty = true;
    self.keys.reset();
    return true;
}

pub fn launchShortcut(context: ?*anyopaque, code: u32, action: c_int) callconv(.c) bool {
    const self = from(context);
    if (!native.desktop_hardware_active(self.server) or code > std.math.maxInt(u32) - 8) return false;
    const app = if (self.app) |*value| value else return false;
    const prefs = if (self.preferences) |*value| value else null;
    const state = self.keys.xkb_state orelse return false;
    const logo = c.xkb_state_mod_name_is_active(state, "Mod4", c.XKB_STATE_MODS_EFFECTIVE) > 0;
    const mods: config.keybinds.ModifierMask = .{ .ctrl = self.target.ctrl, .alt = self.target.alt, .shift = self.target.shift, .logo = logo };
    const sym = c.xkb_state_key_get_one_sym(state, code + 8);
    const bound = (if (prefs) |cfg| cfg.lookupKeybind(mods, @fromBackingInt(sym)) else @import("native_shortcut.zig").fallbackLaunch(mods, sym)) orelse return false;
    if (@import("native_shortcut.zig").configured(bound, auth_enabled, @import("native_options").recorder) != action) return false;
    const shortcuts = @import("desktop/shortcut_launch.zig");
    const kind: shortcuts.Kind, const command: []const u8 = switch (config.keybinds.routes.resolve(bound)) {
        .launch => |launch| switch (launch) {
            .spawn => |cmd| .{ shortcuts.classify(cmd), cmd },
            .custom => |id| .{ .custom, (prefs orelse return false).shortcut_commands.get(id) orelse return false },
            .monitor => .{ .monitor, "rediwm-monitor" },
        },
        else => return false,
    };
    self.text_paste.cancel();
    self.bar.dismiss();
    self.bar.layoutMenu();
    self.bar.dirty = true;
    if (kind == .monitor) {
        if (native.desktop_activate_app(self.server, command.ptr, command.len)) {
            self.monitor_pending_until = 0;
            return true;
        }
        if (desktop.nowMs() < self.monitor_pending_until) return true;
    }
    const token = app.beginLaunch();
    if (!app.worker.launchShortcut(kind, command, token)) {
        app.endLaunch();
        return true;
    }
    if (kind == .monitor) self.monitor_pending_until = desktop.nowMs() + 3000;
    return true;
}

pub fn shellShortcut(context: ?*anyopaque, action: c_int) callconv(.c) bool {
    const self = from(context);
    if (!native.desktop_hardware_active(self.server)) return false;
    const app = if (self.app) |*value| value else return false;
    switch (action) {
        native.SHORTCUT_START, native.SHORTCUT_OPEN_LAUNCHER, native.SHORTCUT_OPEN_START => {
            // The configured key toggles only the centered launcher, while
            // explicit IPC requests are idempotent. The taskbar still opens Start.
            const mode: @import("taskbar/native_start.zig").Mode = if (action == native.SHORTCUT_OPEN_START) .start else .launcher;
            const same = self.bar.start.open and self.bar.start.mode == mode;
            if (same and action != native.SHORTCUT_START) return true;
            if (!self.bar.visible or self.bar.work.width <= 0 or self.bar.work.height <= 0) return false;
            self.text_paste.cancel();
            self.shell_ime.retire(&self.bar, app);
            self.bar.dismiss();
            if (!same) self.bar.start.showMode(app, mode);
        },
        native.SHORTCUT_LAYOUT_MODE => {
            self.text_paste.cancel();
            const enabled = !native.desktop_layout_enabled(self.server);
            self.bar.dismiss();
            self.shell_ime.retire(&self.bar, &self.app.?);
            self.setNativeLayout(enabled);
        },
        native.SHORTCUT_POWER => {
            self.text_paste.cancel();
            const was_open = self.bar.power_menu.open;
            self.bar.dismiss();
            if (!was_open) self.bar.openPower();
        },
        else => {
            if (!@import("native_shortcut.zig").isWorkspace(action)) return false;
            self.text_paste.cancel();
            self.bar.dismiss();
            self.shell_ime.retire(&self.bar, &self.app.?);
        },
    }
    self.bar.layoutMenu();
    self.bar.dirty = true;
    self.keys.reset();
    // Layout can also refuse a menu (for example if its tree allocation
    // fails). An IPC opener must report that refusal, not a false success.
    if (action == native.SHORTCUT_OPEN_LAUNCHER or action == native.SHORTCUT_OPEN_START) return self.bar.start.open;
    return true;
}

pub fn imeField(context: ?*anyopaque, field: [*c]native.struct_desktop_ime_field) callconv(.c) bool {
    const self = from(context);
    if (!native.desktop_hardware_active(self.server)) return false;
    const app = if (self.app) |*value| value else return false;
    field.* = self.shell_ime.query(&self.bar, app) orelse return false;
    return true;
}

pub fn imeClear(context: ?*anyopaque, token: u64) callconv(.c) void {
    const self = from(context);
    if (self.app) |*app| self.shell_ime.clear(&self.bar, app, token);
}

pub fn imeApply(context: ?*anyopaque, token: u64, pre: [*c]const u8, pre_len: usize, cursor: i32, commit: [*c]const u8, commit_len: usize) callconv(.c) void {
    const self = from(context);
    if (!native.desktop_hardware_active(self.server) or pre_len > 16384 or commit_len > 16384) return;
    const app = if (self.app) |*value| value else return;
    const composing = if (pre == null) "" else pre[0..pre_len];
    const committed = if (commit == null) "" else commit[0..commit_len];
    self.text_paste.cancel();
    _ = self.shell_ime.apply(&self.bar, app, token, composing, cursor, committed);
}

pub fn imeOffer(context: ?*anyopaque, token: u64, code: u32) callconv(.c) bool {
    const self = from(context);
    const app = if (self.app) |*value| value else return false;
    const state = self.keys.xkb_state orelse return false;
    if (code > std.math.maxInt(u32) - 8) return false;
    if (c.xkb_state_mod_name_is_active(state, "Mod4", c.XKB_STATE_MODS_EFFECTIVE) > 0) return false;
    const sym = c.xkb_state_key_get_one_sym(state, code + 8);
    if (sym == c.XKB_KEY_Super_L or sym == c.XKB_KEY_Super_R) return false;
    if (self.target.ctrl and !self.target.alt) switch (sym) {
        c.XKB_KEY_a, c.XKB_KEY_A, c.XKB_KEY_c, c.XKB_KEY_C, c.XKB_KEY_x, c.XKB_KEY_X, c.XKB_KEY_v, c.XKB_KEY_V => return false,
        else => {},
    };
    if (!self.shell_ime.composing(&self.bar, app, token)) switch (sym) {
        c.XKB_KEY_Escape, c.XKB_KEY_Return, c.XKB_KEY_KP_Enter, c.XKB_KEY_Tab, c.XKB_KEY_ISO_Left_Tab, c.XKB_KEY_Up, c.XKB_KEY_Down, c.XKB_KEY_Page_Up, c.XKB_KEY_Page_Down => return false,
        else => {},
    };
    return true;
}

pub fn imeKey(context: ?*anyopaque, token: u64, code: u32, depressed: u32, latched: u32, locked: u32, group: u32) callconv(.c) void {
    const self = from(context);
    if (!native.desktop_hardware_active(self.server) or code > std.math.maxInt(u32) - 8) return;
    const app = if (self.app) |*value| value else return;
    const physical = self.keys.xkb_state orelse return;
    // The virtual keymap is already byte-matched by the direct relay.
    // Use a separate state for its modifiers; do not alter real input.
    const state = c.xkb_state_new(c.xkb_state_get_keymap(physical)) orelse return;
    defer c.xkb_state_unref(state);
    _ = c.xkb_state_update_mask(state, depressed, latched, locked, 0, 0, group);
    const sym = c.xkb_state_key_get_one_sym(state, code + 8);
    var buf: [64]u8 = undefined;
    const len = c.xkb_state_key_get_utf8(state, code + 8, &buf, buf.len);
    const ctrl = c.xkb_state_mod_name_is_active(state, "Control", c.XKB_STATE_MODS_EFFECTIVE) > 0;
    const shift = c.xkb_state_mod_name_is_active(state, "Shift", c.XKB_STATE_MODS_EFFECTIVE) > 0;
    const alt = c.xkb_state_mod_name_is_active(state, "Mod1", c.XKB_STATE_MODS_EFFECTIVE) > 0;
    const logo = c.xkb_state_mod_name_is_active(state, "Mod4", c.XKB_STATE_MODS_EFFECTIVE) > 0;
    self.text_paste.cancel();
    _ = self.shell_ime.editKey(&self.bar, app, token, sym, buf[0..@intCast(std.math.clamp(len, 0, 63))], ctrl, shift, alt, logo);
}

pub fn key(context: ?*anyopaque, code: u32, pressed: bool) callconv(.c) void {
    const self = from(context);
    const keys = &self.keys;
    if (!pressed) return keys.key_repeat.release(code);
    self.text_paste.cancel();
    if (self.app) |*app| self.shell_ime.interrupt(&self.bar, app);
    const state = keys.xkb_state orelse return;
    _ = keys.syncMenu();
    keys.deliverKey(code);
    if (keys.syncMenu() or self.bar.window_menu.grid != null) return;
    Keys.keyboard.armRepeat(keys, state, code);
}

pub fn blur(context: ?*anyopaque) callconv(.c) void {
    const self = from(context);
    self.text_paste.cancel();
    self.keys.reset();
    self.shell_ime.retire(&self.bar, &self.app.?);
    self.bar.dismiss();
    self.app.?.keyboardLeft(false);
}

pub fn emojiOpen(context: ?*anyopaque, target: [*c]const native.struct_emoji_target) callconv(.c) bool {
    const self = from(context);
    if (self.bar.menuOpen() or target == null or !native.desktop_emoji_valid(self.server, target)) return false;
    self.emoji_target = target.*;
    self.emoji_note = null;
    const app = &self.app.?;
    if (target.*.desktop and app.notes.focus != null and app.notes.items.items.len != 0 and !app.menu and app.edit == .none)
        self.emoji_note = app.notes.front().id;
    self.text_paste.cancel();
    self.bar.emoji.show();
    self.bar.layoutMenu();
    self.bar.dirty = true;
    self.keys.reset();
    return true;
}

pub const PasteKeys = struct { code: u32, modifiers: u32, group: u32 };

pub fn pasteCode(map: *c.xkb_keymap, group: u32) ?u32 {
    var keycode = @max(@as(u32, 8), c.xkb_keymap_min_keycode(map));
    const end = c.xkb_keymap_max_keycode(map);
    while (keycode <= end) : (keycode += 1) {
        var syms: [*c]const c.xkb_keysym_t = null;
        const count = c.xkb_keymap_key_get_syms_by_level(map, keycode, group, 0, &syms);
        if (count > 0) for (syms[0..@intCast(count)]) |sym| {
            if (c.xkb_keysym_to_lower(sym) == c.XKB_KEY_v) return keycode - 8;
        };
    }
    return null;
}

pub fn pasteKeys(self: *Host, terminal: bool) ?PasteKeys {
    const state = self.keys.xkb_state orelse return null;
    const map = c.xkb_state_get_keymap(state) orelse return null;
    const ctrl = c.xkb_keymap_mod_get_index(map, "Control");
    const shift = c.xkb_keymap_mod_get_index(map, "Shift");
    if (ctrl >= 32 or (terminal and shift >= 32)) return null;
    const mods = (@as(u32, 1) << @intCast(ctrl)) | (if (terminal) @as(u32, 1) << @intCast(shift) else 0);
    var group = c.xkb_state_serialize_layout(state, c.XKB_STATE_LAYOUT_EFFECTIVE);
    const code = pasteCode(map, group) orelse blk: {
        group = 0;
        break :blk pasteCode(map, 0) orelse return null;
    };
    return .{ .code = code, .modifiers = mods, .group = group };
}

pub fn runEmojiSelection(self: *Host) void {
    const choice = self.bar.emoji.take() orelse return;
    const entry = @import("emoji/model.zig").get(choice.id) orelse return;
    const target = self.emoji_target;
    if (!native.desktop_emoji_valid(self.server, &target)) {
        self.bar.emoji.dismiss();
        self.bar.layoutMenu();
        self.bar.dirty = true;
        return;
    }
    if (choice.insert and self.emoji_note != null) {
        const app = &self.app.?;
        if (target.desktop and app.notes.focus != null and app.notes.items.items.len != 0 and app.notes.front().id == self.emoji_note.? and !app.menu and app.edit == .none) {
            if (@import("desktop/note_input.zig").tryPaste(app, entry.glyph)) {
                self.bar.emoji.accepted(entry.id);
                app.invalidate();
            } else self.bar.emoji.dismiss();
        } else self.bar.emoji.dismiss();
    } else {
        // Publish while the picker has authorized keyboard focus. The
        // seat then validates the original window and selection epoch
        // again after the modal has closed, before sending any keys.
        if (!native.desktop_clipboard_text(self.server, entry.glyph.ptr, entry.glyph.len)) {
            self.bar.emoji.dismiss();
        } else {
            self.bar.emoji.accepted(entry.id);
            if (choice.insert and target.map_id != 0) if (self.pasteKeys(target.terminal)) |keys| {
                _ = native.desktop_emoji_paste(self.server, &target, keys.code, keys.modifiers, keys.group);
            };
        }
    }
    self.emoji_note = null;
    self.bar.layoutMenu();
    self.bar.dirty = true;
}

pub fn moveModifier(context: ?*anyopaque) callconv(.c) bool {
    const state = from(context).keys.xkb_state orelse return false;
    return c.xkb_state_mod_name_is_active(state, "Mod4", c.XKB_STATE_MODS_EFFECTIVE) > 0;
}

// Only the open linear row uses this route. Classic's above-Tab and
// Up/Down actions belong to circular groups, never to the flat MRU list.
fn linearNavigation(symbol: u32, code: u32, shift: bool) c_int {
    return navigationAction(symbol, code, shift, false);
}

fn navigationAction(symbol: u32, code: u32, shift: bool, groups: bool) c_int {
    const Sym = enum(u32) {
        Escape = c.XKB_KEY_Escape,
        Return = c.XKB_KEY_Return,
        Left = c.XKB_KEY_Left,
        Right = c.XKB_KEY_Right,
        Up = c.XKB_KEY_Up,
        Down = c.XKB_KEY_Down,
        _,
    };
    const sym: Sym = if (symbol == c.XKB_KEY_KP_Enter) .Return else @fromBackingInt(@intCast(symbol));
    const nav = @import("desktop_model").switcher_keys.navigation(Sym, sym, code, shift);
    if (nav.dismiss) return native.SWITCHER_DISMISS;
    if (nav.accept) return native.SWITCHER_ACCEPT;
    var action: c_int = native.SWITCHER_STAY;
    if (nav.row) |reverse| action = if (reverse) native.SWITCHER_LEFT else native.SWITCHER_RIGHT;
    if (groups) {
        if (nav.window) |reverse| action = if (reverse) native.SWITCHER_UP else native.SWITCHER_DOWN;
        if (nav.above_tab) |reverse| action |= if (reverse) @as(c_int, native.SWITCHER_ABOVE_REVERSE) else native.SWITCHER_ABOVE;
    }
    return action;
}

pub fn switcherNavigation(context: ?*anyopaque, code: u32) callconv(.c) c_int {
    if (code > std.math.maxInt(u32) - 8) return native.SWITCHER_STAY;
    const self = from(context);
    const state = self.keys.xkb_state orelse return native.SWITCHER_STAY;
    const sym = c.xkb_state_key_get_one_sym(state, code + 8);
    return navigationAction(sym, code, self.target.shift, true);
}

test "native visual switcher follows the translated symbol rather than the hardware position" {
    try std.testing.expectEqual(native.SWITCHER_ABOVE_REVERSE | native.SWITCHER_DOWN, navigationAction(c.XKB_KEY_Down, 41, true, true));
    try std.testing.expectEqual(native.SWITCHER_STAY, linearNavigation(c.XKB_KEY_a, 105, false));
    try std.testing.expectEqual(native.SWITCHER_LEFT, linearNavigation(c.XKB_KEY_Left, 30, false));
    try std.testing.expectEqual(native.SWITCHER_RIGHT, linearNavigation(c.XKB_KEY_Right, 41, true));
    try std.testing.expectEqual(native.SWITCHER_STAY, linearNavigation(c.XKB_KEY_Down, 41, false));
    try std.testing.expectEqual(native.SWITCHER_ACCEPT, linearNavigation(c.XKB_KEY_KP_Enter, 96, false));
    try std.testing.expectEqual(native.SWITCHER_DISMISS, linearNavigation(c.XKB_KEY_Escape, 31, false));
}

pub fn switcherModifiers(context: ?*anyopaque) callconv(.c) u32 {
    const state = from(context).keys.xkb_state orelse return 0;
    var result: u32 = 0;
    if (c.xkb_state_mod_name_is_active(state, "Mod1", c.XKB_STATE_MODS_DEPRESSED) > 0) result |= native.SWITCHER_ALT;
    if (c.xkb_state_mod_name_is_active(state, "Control", c.XKB_STATE_MODS_DEPRESSED) > 0) result |= native.SWITCHER_CTRL;
    return result;
}
