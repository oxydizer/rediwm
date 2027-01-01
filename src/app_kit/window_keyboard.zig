//! Keyboard input for the app-kit window host (`window.zig`): the XKB keymap
//! and modifiers, dead-key compose, and key repeat that follows the App's
//! focus. Methods of `Host(App)`, aliased there.
const std = @import("std");
const ui = @import("ui");
const wl = @import("wayland").client.wl;
const c = @import("c_gfx");
const key_repeat = ui.key_repeat;

/// What the optional `App.keyEvent` receives for each press, repeat and
/// release, before `handleKey` sees a press or repeat: what a terminal needs
/// to report keys by their keycode (the kitty keyboard protocol). `state` is
/// the XKB state from before the key, since Wayland sends modifiers after it.
pub const KeyEvent = struct {
    kind: Kind,
    /// The XKB keycode (evdev + 8).
    keycode: u32,
    state: *c.xkb_state,
    /// The clipboard offers an image but no text the host can paste.
    clipboard_image_only: bool = false,

    pub const Kind = enum { press, repeat, release };
};

pub fn Keyboard(comptime Client: type) type {
    return struct {
        fn notifyKey(self: *Client, key: u32, kind: KeyEvent.Kind) void {
            if (!@hasDecl(@TypeOf(self.app.*), "keyEvent")) return;
            const state = self.xkb_state orelse return;
            self.app.keyEvent(.{
                .kind = kind,
                .keycode = key + 8,
                .state = state,
                .clipboard_image_only = self.selections.clipboard.imageWithoutText(),
            });
        }

        fn keysym(self: *Client, state: *c.xkb_state, keycode: u32) u32 {
            const sym = c.xkb_state_key_get_one_sym(state, keycode);
            if (@hasDecl(@TypeOf(self.app.*), "translateKeysym"))
                return self.app.translateKeysym(state, keycode, sym);
            return sym;
        }

        /// One press of evdev `key` through the current XKB state.
        pub fn deliverKey(self: *Client, key: u32) void {
            const state = self.xkb_state orelse return;
            // A private prompt consumes XKB directly into its own locked
            // scratch. Do not construct ordinary text/compose buffers.
            if (@hasDecl(@TypeOf(self.app.*), "privateKey")) {
                self.app.privateKey(state, key + 8);
                return;
            }
            const sym = keysym(self, state, key + 8);
            var buf: [64]u8 = undefined;
            const length = c.xkb_state_key_get_utf8(state, key + 8, &buf, buf.len);
            // Dead keys have no text of their own: sequences resolve here, and a
            // shortcut modifier abandons a half-typed one.
            if (!self.app.ctrl and !self.app.alt) {
                var composed: [64]u8 = undefined;
                if (self.compose.feed(self.locale, sym, &composed)) |text| {
                    if (text.len > 0) self.app.handleKey(0, text);
                    return;
                }
            } else self.compose.reset();
            self.app.handleKey(sym, buf[0..@intCast(std.math.clamp(length, 0, 63))]);
        }

        pub fn appRepeats(self: *Client, key: u32) bool {
            if (@hasDecl(@TypeOf(self.app.*), "privateKey")) {
                // Optional symbol-only repeat policy. Never construct normal
                // UTF-8 or compose buffers for a private input application.
                if (@hasDecl(@TypeOf(self.app.*), "privateKeyRepeats")) {
                    const state = self.xkb_state orelse return false;
                    return self.app.privateKeyRepeats(state, key + 8);
                }
                return false;
            }
            if (self.compose.consumed) return false;
            const state = self.xkb_state orelse return false;
            var buf: [64]u8 = undefined;
            const length = c.xkb_state_key_get_utf8(state, key + 8, &buf, buf.len);
            return self.app.keyRepeats(keysym(self, state, key + 8), buf[0..@intCast(std.math.clamp(length, 0, 63))]);
        }

        /// A due repeat of the held key, if the app still takes it where its
        /// focus is now (a repeat may have opened a dialog or left a field).
        pub fn repeatDue(self: *Client) void {
            const key = self.key_repeat.due(key_repeat.nowMs()) orelse return;
            if (!self.appRepeats(key)) return self.key_repeat.stop();
            notifyKey(self, key, .repeat);
            self.deliverKey(key);
        }

        /// The caller owns the keymap fd and may keep it for other seats.
        pub fn loadKeymap(self: *Client, fd: c_int, size: u32) void {
            if (size == 0) return;
            const memory = c.mmap(null, size, c.PROT_READ, c.MAP_PRIVATE, fd, 0);
            if (memory == c.MAP_FAILED) return;
            defer _ = c.munmap(memory, size);

            const bytes: [*]const u8 = @ptrCast(memory);
            if (bytes[size - 1] != 0) return;

            if (self.xkb_context == null) self.xkb_context = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS);
            const keymap = c.xkb_keymap_new_from_string(
                self.xkb_context,
                @ptrCast(memory),
                c.XKB_KEYMAP_FORMAT_TEXT_V1,
                c.XKB_KEYMAP_COMPILE_NO_FLAGS,
            ) orelse return;
            defer c.xkb_keymap_unref(keymap);

            if (self.xkb_state) |state| c.xkb_state_unref(state);
            self.xkb_state = c.xkb_state_new(keymap);
        }

        pub fn readModifiers(self: *Client, state: *c.xkb_state) void {
            self.app.ctrl = c.xkb_state_mod_name_is_active(state, "Control", c.XKB_STATE_MODS_EFFECTIVE) > 0;
            self.app.shift = c.xkb_state_mod_name_is_active(state, "Shift", c.XKB_STATE_MODS_EFFECTIVE) > 0;
            self.app.alt = c.xkb_state_mod_name_is_active(state, "Mod1", c.XKB_STATE_MODS_EFFECTIVE) > 0 or
                c.xkb_state_mod_name_is_active(state, "Alt", c.XKB_STATE_MODS_EFFECTIVE) > 0;
        }

        pub fn armRepeat(self: *Client, state: *c.xkb_state, key: u32) void {
            const keymap_repeats = c.xkb_keymap_key_repeats(c.xkb_state_get_keymap(state), key + 8) != 0;
            self.key_repeat.press(key, keymap_repeats, self.appRepeats(key), key_repeat.nowMs());
        }

        pub fn keyboardEvent(_: *wl.Keyboard, event: wl.Keyboard.Event, self: *Client) void {
            switch (event) {
                .enter => |ev| {
                    if (!self.configured or ev.surface != self.surface) return;
                    self.input_serial = ev.serial;
                    self.app.focused = true;
                    self.app.dirty = true;
                },
                .leave => |ev| {
                    if (!self.configured or ev.surface != self.surface) return;
                    if (@hasDecl(@TypeOf(self.app.*), "invalidateComposition")) self.app.invalidateComposition();
                    self.app.focused = false;
                    if (@hasDecl(@TypeOf(self.app.*), "keyboardLeave")) self.app.keyboardLeave();
                    self.cancelPrimaryPaste();
                    self.key_repeat.stop();
                    self.compose.reset();
                    self.app.cancelDrag();
                    self.app.ctrl = false;
                    self.app.shift = false;
                    self.app.alt = false;
                    self.app.dirty = true;
                },
                .keymap => |ev| {
                    defer _ = c.close(ev.fd);
                    self.key_repeat.stop();
                    if (ev.format != .xkb_v1 or ev.size == 0) return;
                    loadKeymap(self, ev.fd, ev.size);
                },
                .modifiers => |ev| {
                    if (self.xkb_state) |state| {
                        _ = c.xkb_state_update_mask(state, ev.mods_depressed, ev.mods_latched, ev.mods_locked, 0, 0, ev.group);
                        if (!self.app.focused) return;
                        readModifiers(self, state);
                        self.updateCursor();
                        if (@hasDecl(@TypeOf(self.app.*), "modifiersChanged")) self.app.modifiersChanged(state);
                    }
                },
                .key => |ev| {
                    if (!self.app.focused) return;
                    self.input_serial = ev.serial;
                    if (@hasDecl(@TypeOf(self.app.*), "interruptAxisGesture")) self.app.interruptAxisGesture();
                    if (ev.state == .pressed) {
                        const state = self.xkb_state orelse return;
                        notifyKey(self, ev.key, .press);
                        if (@hasDecl(@TypeOf(self.app.*), "setActionSerial")) self.app.setActionSerial(ev.serial);
                        self.deliverKey(ev.key);
                        if (@hasDecl(@TypeOf(self.app.*), "setActionSerial")) self.app.setActionSerial(0);
                        // An in-process paste can finish before the next key,
                        // even if both presses arrived in this Wayland batch.
                        self.syncClipboard();
                        // Asked after the key, of the state it left: the repeats
                        // go wherever this press put focus.
                        armRepeat(self, state, ev.key);
                    } else {
                        notifyKey(self, ev.key, .release);
                        self.key_repeat.release(ev.key);
                    }
                },
                .repeat_info => |ev| self.key_repeat.setInfo(ev.rate, ev.delay),
            }
        }
    };
}
