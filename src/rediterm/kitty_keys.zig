//! RediTerm's side of the kitty keyboard protocol: builds the engine's key
//! event from XKB (the unshifted key, its Shift level and the US layout's key
//! at the same keycode), remembers which presses reached a program so only
//! their releases follow, and reports modifier keys to programs that ask for
//! every key. The encoding is `engine_keys.c`.
const std = @import("std");
const c = @import("c_gfx");
const KeyEvent = @import("app_kit").window.KeyEvent;
const App = @import("app.zig").App;
const tc = @import("../files/terminal/model.zig").c;

const event_types = 2;
const all_keys = 8;
const alternate_keys = 4;

/// Per-window protocol state.
pub const State = struct {
    /// The key being handled: `keyEvent` runs right before `handleKey`.
    pending: ?KeyEvent = null,
    /// Keys whose press went to a tab's program, so their release can follow.
    held: [16]Held = undefined,
    held_len: usize = 0,
    us: ?*c.xkb_keymap = null,
    us_context: ?*c.xkb_context = null,
    us_failed: bool = false,

    const Held = struct { keycode: u32, tab: u32 };

    pub fn deinit(self: *State) void {
        if (self.us) |keymap| c.xkb_keymap_unref(keymap);
        if (self.us_context) |context| c.xkb_context_unref(context);
        self.* = .{};
    }

    fn remember(self: *State, keycode: u32, tab: u32) void {
        for (self.held[0..self.held_len]) |*held| if (held.keycode == keycode) {
            held.tab = tab;
            return;
        };
        if (self.held_len == self.held.len) return;
        self.held[self.held_len] = .{ .keycode = keycode, .tab = tab };
        self.held_len += 1;
    }

    fn forget(self: *State, keycode: u32) ?u32 {
        for (self.held[0..self.held_len], 0..) |held, i| if (held.keycode == keycode) {
            self.held[i] = self.held[self.held_len - 1];
            self.held_len -= 1;
            return held.tab;
        };
        return null;
    }

    /// The US layout's keysym at `keycode`, for programs that ask for
    /// alternate keys (shortcuts that follow key positions on any layout).
    fn usKeysym(self: *State, keycode: u32) u32 {
        if (self.us == null and !self.us_failed) {
            self.us_context = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS);
            var names = std.mem.zeroes(c.struct_xkb_rule_names);
            names.layout = "us";
            if (self.us_context) |context| self.us = c.xkb_keymap_new_from_names(context, &names, c.XKB_KEYMAP_COMPILE_NO_FLAGS);
            self.us_failed = self.us == null;
        }
        return levelKeysym(self.us orelse return 0, keycode, 0, 0);
    }
};

fn levelKeysym(keymap: *c.xkb_keymap, keycode: u32, layout: u32, level: u32) u32 {
    var syms: [*c]const c.xkb_keysym_t = undefined;
    if (c.xkb_keymap_key_get_syms_by_level(keymap, keycode, layout, level, &syms) < 1) return 0;
    return syms[0];
}

fn active(state: *c.xkb_state, name: [*:0]const u8) bool {
    return c.xkb_state_mod_name_is_active(state, name, c.XKB_STATE_MODS_EFFECTIVE) > 0;
}

/// Hyper and Meta are left out: most keymaps put them on Alt's or Super's
/// modifier, which would report both.
fn modifiers(state: *c.xkb_state) c_int {
    var mods: c_int = 0;
    if (active(state, "Shift")) mods |= tc.FT_KEY_SHIFT;
    if (active(state, "Mod1")) mods |= tc.FT_KEY_ALT;
    if (active(state, "Control")) mods |= tc.FT_KEY_CTRL;
    if (active(state, "Mod4")) mods |= tc.FT_KEY_SUPER;
    if (active(state, "Lock")) mods |= tc.FT_KEY_CAPS_LOCK;
    if (active(state, "Mod2")) mods |= tc.FT_KEY_NUM_LOCK;
    return mods;
}

fn engineEvent(self: *App, ev: KeyEvent, sym: u32, text: []const u8, flags: c_int) tc.FT_KeyEvent {
    const keymap = c.xkb_state_get_keymap(ev.state);
    const raw_layout = c.xkb_state_key_get_layout(ev.state, ev.keycode);
    const layout: u32 = if (raw_layout == c.XKB_LAYOUT_INVALID) 0 else raw_layout;
    return .{
        .sym = sym,
        .base = levelKeysym(keymap.?, ev.keycode, layout, 0),
        .shifted = levelKeysym(keymap.?, ev.keycode, layout, 1),
        .base_layout = if (flags & alternate_keys != 0) self.kitty.usKeysym(ev.keycode) else 0,
        .text = text.ptr,
        .len = text.len,
        .mods = modifiers(ev.state),
        .kind = switch (ev.kind) {
            .press => tc.FT_KEY_PRESS,
            .repeat => tc.FT_KEY_REPEAT,
            .release => tc.FT_KEY_RELEASE,
        },
    };
}

fn isModifierKey(sym: u32) bool {
    return switch (sym) {
        c.XKB_KEY_Shift_L, c.XKB_KEY_Shift_R, c.XKB_KEY_Control_L, c.XKB_KEY_Control_R,
        c.XKB_KEY_Alt_L, c.XKB_KEY_Alt_R, c.XKB_KEY_Super_L, c.XKB_KEY_Super_R,
        c.XKB_KEY_Hyper_L, c.XKB_KEY_Hyper_R, c.XKB_KEY_Meta_L, c.XKB_KEY_Meta_R,
        c.XKB_KEY_Caps_Lock, c.XKB_KEY_Num_Lock, c.XKB_KEY_ISO_Level3_Shift, c.XKB_KEY_ISO_Level5_Shift,
        => true,
        else => false,
    };
}

/// `App.keyEvent`: keeps a press or repeat for `send`, sends a release whose
/// press reached a program, and sends modifier keys when asked for every key.
pub fn keyEvent(self: *App, ev: KeyEvent) void {
    self.kitty.pending = if (ev.kind == .release) null else ev;
    if (ev.kind == .release) {
        const tab_id = self.kitty.forget(ev.keycode) orelse return;
        const tab = for (self.tabs.items) |*tab| {
            if (tab.id == tab_id) break tab;
        } else return;
        const session = tab.session orelse return;
        const flags = tc.ft_keyboard_flags(session);
        if (flags & event_types == 0) return;
        const sym = c.xkb_state_key_get_one_sym(ev.state, ev.keycode);
        var event = engineEvent(self, ev, sym, "", flags);
        _ = tc.ft_key_event(session, &event);
        return;
    }
    // A new press makes any earlier one stale: its release went elsewhere.
    if (ev.kind == .press) _ = self.kitty.forget(ev.keycode);
    const sym = c.xkb_state_key_get_one_sym(ev.state, ev.keycode);
    if (!isModifierKey(sym) or self.closing or self.find_open or self.hints.active or self.menu.isOpen() or self.close_dialog.target != null) return;
    const tab = self.inputTab() orelse return;
    const session = tab.session orelse return;
    const flags = tc.ft_keyboard_flags(session);
    if (flags & all_keys == 0) return;
    var event = engineEvent(self, ev, sym, "", flags);
    if (tc.ft_key_event(session, &event)) self.kitty.remember(ev.keycode, tab.id);
}

/// Sends a key `handleKey` passes to the program: in the program's kitty
/// encoding when it set one, otherwise (or for keys that keep their legacy
/// form) with `ft_key`.
pub fn send(self: *App, tab_id: u32, session: *tc.FT, sym: u32, text: []const u8, legacy_mods: c_int) void {
    const pending = self.kitty.pending;
    self.kitty.pending = null;
    if (pending) |ev| if (sym != 0) {
        self.kitty.remember(ev.keycode, tab_id);
        const flags = tc.ft_keyboard_flags(session);
        if (flags != 0) {
            var event = engineEvent(self, ev, sym, text, flags);
            if (tc.ft_key_event(session, &event)) return;
        }
    };
    tc.ft_key(session, sym, text.ptr, text.len, legacy_mods);
}
