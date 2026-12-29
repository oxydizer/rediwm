//! Pointer and keyboard: motion, buttons, resize edges, the header buttons, cursors, key delivery and repeat.

const std = @import("std");
const wl = @import("wayland").client.wl;
const c = @import("c_gfx");
const key_repeat = @import("ui").key_repeat;
const shell_ui = @import("ui").cairo;
const ui_theme = @import("ui").theme;
const main_mod = @import("main.zig");
const Client = main_mod.Client;
const ClientCursor = @import("ui").client_cursor;
const client_tabs = @import("client_tabs.zig");
const client_kinetic = @import("client_kinetic.zig");
const close = Client.close;

fn geometryCurrent(self: *const Client) bool {
    const painted = self.painted_geometry orelse return false;
    return painted.w == self.app.w and painted.h == self.app.h and painted.tbh == self.titlebarHeight() and painted.strip_in_titlebar == self.app.strip_in_titlebar;
}

pub fn pointerEvent(_: *wl.Pointer, event: wl.Pointer.Event, self: *Client) void {
    switch (event) {
        .enter => |ev| {
            // The seat reports every surface of this connection; only this
            // window's own count (another window of the process has its own client).
            if (ev.surface != self.surface) return;
            client_kinetic.interrupt(self);
            self.cursor.entered(ev.serial);
            self.input_serial = ev.serial;
            self.inside = true;
            self.handlePointerMotion(ev.surface_x.toDouble(), ev.surface_y.toDouble());
        },
        .leave => |ev| {
            if (ev.surface != self.surface) return;
            client_kinetic.interrupt(self);
            self.cursor.reset();
            self.inside = false;
            self.header_primary = .{};
            self.content_primary = false;
            client_tabs.motionLocal(self, null);
            self.app.cancelDrag();
            if (!self.app.closed and self.app.tabs.items.len != 0) self.app.handleMotion(-1, -1);
            self.app.dirty = true;
        },
        .motion => |ev| {
            if (!self.inside) return;
            client_kinetic.interrupt(self);
            self.handlePointerMotion(ev.surface_x.toDouble(), ev.surface_y.toDouble());
        },
        .button => |ev| {
            if (!self.inside) return;
            client_kinetic.interrupt(self);
            self.input_serial = ev.serial;
            self.handlePointerButton(ev.button, ev.state == .pressed);
        },
        .axis => |ev| {
            if (!self.inside) return;
            const raw = ev.value.toDouble();
            const before = if (ev.axis == .vertical_scroll and geometryCurrent(self))
                client_kinetic.beforeAxis(self)
            else
                null;
            // Preserve the existing live axis path, amount and timing.
            if (ev.axis == .vertical_scroll and geometryCurrent(self)) {
                const tbh: f64 = @floatFromInt(self.titlebarHeight());
                if (self.pointer_y >= 0 and self.pointer_y < tbh) {
                    _ = client_tabs.scrollLocal(self, self.pointer_x, self.pointer_y, raw);
                } else if (!self.header_primary.owned) self.app.handleScroll(raw);
            }
            if (self.momentum.enabled()) {
                self.momentum.axisTime(ev.time);
                client_kinetic.afterAxis(self, ev.axis == .horizontal_scroll, raw, before);
            }
        },
        .axis_source => |ev| if (self.inside and self.momentum.enabled()) {
            client_kinetic.axisSource(self, ev.axis_source == .finger);
        },
        .axis_stop => |ev| if (self.inside and self.momentum.enabled()) {
            self.momentum.axisTime(ev.time);
            self.momentum.stop(ev.axis == .horizontal_scroll);
        },
        .frame => if (self.inside and self.momentum.enabled()) client_kinetic.axisFrame(self),
        else => {},
    }
}

// Only the CSD titlebar and its resize border are handled here; anything
// below is forwarded to the App with the titlebar height subtracted so
// its hardcoded content-area layout stays oblivious to decorations.
pub fn updateCursor(self: *Client) void {
    if (self.wantsCsd() and !self.fullscreen) {
        const tbh: f64 = @floatFromInt(self.titlebarHeight());
        if (if (self.maximized) null else ClientCursor.edgeAt(self.pointer_x, self.pointer_y, @floatFromInt(self.app.w), @as(f64, @floatFromInt(self.app.h)) + tbh)) |edge| {
            self.setCursor(ClientCursor.nameForEdge(edge));
            return;
        }
        if (self.pointer_y < tbh) {
            self.setCursor("default");
            return;
        }
    }
    self.setCursor(self.app.cursorName());
}

pub fn handlePointerMotion(self: *Client, x: f64, y: f64) void {
    if (self.app.closed or self.app.tabs.items.len == 0) return;
    const was_title = self.pointer_y < @as(f64, @floatFromInt(self.titlebarHeight()));
    self.pointer_x = x;
    self.pointer_y = y;
    const tbh: f64 = @floatFromInt(self.titlebarHeight());
    if (!geometryCurrent(self) and !self.content_primary) {
        client_tabs.motionLocal(self, null);
        self.app.handleMotion(-1, -1);
        self.setCursor("default");
        return;
    }
    const over_header = y >= 0 and y < tbh;
    client_tabs.motionLocal(self, if (over_header and !self.content_primary) .{ x, y } else null);
    if (over_header and !self.content_primary) {
        // Header coordinates must not hover or scroll hidden editor content.
        self.app.handleMotion(-1, -1);
    } else if (!self.header_primary.owned) {
        // A document selection or scrollbar drag remains with the content.
        self.app.handleMotion(x, y - tbh);
    }
    self.updateCursor();
    if (tbh > 0 and (was_title or y < tbh)) self.app.dirty = true;
}

pub fn handlePointerButton(self: *Client, button: u32, pressed: bool) void {
    if (self.app.closed or self.app.tabs.items.len == 0) return;
    if (button == 0x110 and !pressed and self.header_primary.release()) {
        self.handlePointerMotion(self.pointer_x, self.pointer_y);
        return;
    }
    if (pressed and !geometryCurrent(self)) {
        if (button == 0x110) self.header_primary.claim();
        return;
    }
    if (button == 0x110) self.content_primary = pressed;
    if (button == 0x110 and pressed and self.wantsCsd() and !self.fullscreen) {
        const tbh_f: f64 = @floatFromInt(self.titlebarHeight());
        const w_f: f64 = @floatFromInt(self.app.w);
        const h_f: f64 = @as(f64, @floatFromInt(self.app.h)) + tbh_f;
        if (if (self.maximized) null else ClientCursor.edgeAt(self.pointer_x, self.pointer_y, w_f, h_f)) |edge| {
            self.content_primary = false;
            self.header_primary.claim();
            self.app.cancelDrag();
            if (self.seat) |seat| self.xdg_toplevel.resize(seat, self.input_serial, edge);
            return;
        }
        if (self.pointer_y < tbh_f) {
            self.content_primary = false;
            self.header_primary.claim();
            self.app.cancelDrag();
            self.handleTitlebarClick();
            return;
        }
    }
    self.app.handleButton(button, pressed);
    self.handlePointerMotion(self.pointer_x, self.pointer_y);
}

pub const HeaderControl = enum { close, maximize, minimize, menu };

pub fn headerButton(self: *const Client, control: HeaderControl) shell_ui.Rect {
    const h: f32 = @floatFromInt(self.titlebarHeight());
    const size = @round(34 * h / 55);
    const gap = ui_theme.global.chrome_control_gap;
    const right = @round(12 * h / 55);
    const index: f32 = @floatFromInt(@backingInt(control));
    return .{
        .x = @as(f32, @floatFromInt(self.app.w)) - right - size - index * (size + gap) - @as(f32, if (control == .menu) 12 else 0),
        .y = (h - size) / 2,
        .w = size,
        .h = size,
    };
}

pub fn overHeaderButton(self: *const Client, control: HeaderControl) bool {
    const area = self.headerButton(control);
    return self.inside and self.pointer_x >= area.x and self.pointer_x < area.x + area.w and self.pointer_y >= area.y and self.pointer_y < area.y + area.h;
}

pub fn toggleMaximized(self: *Client) void {
    if (self.maximized) self.xdg_toplevel.unsetMaximized() else self.xdg_toplevel.setMaximized();
}

pub fn handleTitlebarClick(self: *Client) void {
    if (self.overHeaderButton(.close)) {
        self.app.dismissMenu();
        self.last_title_click = 0;
        self.app.requestClose();
    } else if (self.overHeaderButton(.maximize)) {
        self.app.dismissMenu();
        self.last_title_click = 0;
        self.toggleMaximized();
    } else if (self.overHeaderButton(.minimize)) {
        self.app.dismissMenu();
        self.last_title_click = 0;
        self.xdg_toplevel.setMinimized();
    } else if (client_tabs.pressLocal(self, self.pointer_x, self.pointer_y)) {
        self.last_title_click = 0;
    } else {
        self.app.dismissMenu();
        const now = key_repeat.nowMs();
        if (self.last_title_click != 0 and now - self.last_title_click < 400) {
            self.last_title_click = 0;
            self.toggleMaximized();
        } else {
            self.last_title_click = now;
            if (self.seat) |seat| self.xdg_toplevel.move(seat, self.input_serial);
        }
    }
}

/// One press of evdev `key` through the current XKB state.
pub fn deliverKey(self: *Client, key: u32) void {
    const state = self.xkb_state orelse return;
    const sym = c.xkb_state_key_get_one_sym(state, key + 8);
    var buf: [64]u8 = undefined;
    const length = c.xkb_state_key_get_utf8(state, key + 8, &buf, buf.len);
    if (!self.app.ctrl and !self.app.alt and !self.app.menu_open) {
        var composed: [128]u8 = undefined;
        if (self.compose.feed(self.locale, sym, &composed)) |value| {
            if (value.len > 0) self.app.pasteText(value);
            return;
        }
    } else self.compose.reset();
    self.app.handleKey(sym, buf[0..@intCast(std.math.clamp(length, 0, 63))]);
}

pub fn appRepeats(self: *Client, key: u32) bool {
    if (self.compose.consumed) return false;
    const state = self.xkb_state orelse return false;
    var buf: [64]u8 = undefined;
    const length = c.xkb_state_key_get_utf8(state, key + 8, &buf, buf.len);
    return self.app.keyRepeats(c.xkb_state_key_get_one_sym(state, key + 8), buf[0..@intCast(std.math.clamp(length, 0, 63))]);
}

/// A due repeat of the held key, if the app still takes it where its
/// focus is now (a repeat may have opened a dialog or left a field).
pub fn repeatDue(self: *Client) void {
    const key = self.key_repeat.due(key_repeat.nowMs()) orelse return;
    if (!self.appRepeats(key)) return self.key_repeat.stop();
    client_kinetic.interrupt(self);
    self.deliverKey(key);
}

pub fn keyboardEvent(_: *wl.Keyboard, event: wl.Keyboard.Event, self: *Client) void {
    switch (event) {
        .enter => |ev| {
            if (ev.surface != self.surface) return;
            client_kinetic.interrupt(self);
            self.app.focused = true;
            self.app.dirty = true;
        },
        .leave => |ev| {
            if (ev.surface != self.surface) return;
            client_kinetic.interrupt(self);
            self.app.focused = false;
            self.app.dismissMenu();
            self.compose.reset();
            self.key_repeat.stop();
            self.app.cancelDrag();
            self.app.ctrl = false;
            self.app.shift = false;
            self.app.alt = false;
            self.app.dirty = true;
        },
        .keymap => |ev| {
            defer _ = c.close(ev.fd);
            client_kinetic.interrupt(self);
            self.key_repeat.stop();
            if (ev.format != .xkb_v1 or ev.size == 0) return;
            const memory = c.mmap(null, ev.size, c.PROT_READ, c.MAP_PRIVATE, ev.fd, 0);
            if (memory == c.MAP_FAILED) return;
            defer _ = c.munmap(memory, ev.size);

            const bytes: [*]const u8 = @ptrCast(memory);
            if (bytes[ev.size - 1] != 0) return;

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
        },
        .modifiers => |ev| {
            client_kinetic.interrupt(self);
            if (self.xkb_state) |state| {
                _ = c.xkb_state_update_mask(state, ev.mods_depressed, ev.mods_latched, ev.mods_locked, 0, 0, ev.group);
                self.app.ctrl = c.xkb_state_mod_name_is_active(state, "Control", c.XKB_STATE_MODS_EFFECTIVE) > 0;
                self.app.shift = c.xkb_state_mod_name_is_active(state, "Shift", c.XKB_STATE_MODS_EFFECTIVE) > 0;
                self.app.alt = c.xkb_state_mod_name_is_active(state, "Mod1", c.XKB_STATE_MODS_EFFECTIVE) > 0 or
                    c.xkb_state_mod_name_is_active(state, "Alt", c.XKB_STATE_MODS_EFFECTIVE) > 0;
            }
        },
        .key => |ev| {
            // Keys arrive at every window's keyboard object; the focused one takes them.
            if (!self.app.focused) return;
            client_kinetic.interrupt(self);
            self.input_serial = ev.serial;
            if (ev.state == .pressed) {
                const state = self.xkb_state orelse return;
                self.deliverKey(ev.key);
                // Asked after the key, of the state it left: the repeats
                // go wherever this press put focus.
                const keymap_repeats = c.xkb_keymap_key_repeats(c.xkb_state_get_keymap(state), ev.key + 8) != 0;
                self.key_repeat.press(ev.key, keymap_repeats, self.appRepeats(ev.key), key_repeat.nowMs());
            } else self.key_repeat.release(ev.key);
        },
        .repeat_info => |ev| self.key_repeat.setInfo(ev.rate, ev.delay),
    }
}

pub fn setCursor(self: *Client, name: [*:0]const u8) void {
    if (!self.inside) return;
    if (self.pointer) |pointer| self.cursor.show(pointer, name);
}
