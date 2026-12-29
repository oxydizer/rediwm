//! Pointer and keyboard: motion, buttons, resize edges, the titlebar, cursors, key delivery and repeat.

const std = @import("std");
const wl = @import("wayland").client.wl;
const c = @import("c_gfx");
const app_mod = @import("app.zig");
const key_repeat_mod = @import("ui").key_repeat;
const ClientCursor = @import("ui").client_cursor;
const Client = @import("Client.zig");
const tabs = @import("client_tabs.zig");

pub fn pointerEvent(_: *wl.Pointer, event: wl.Pointer.Event, self: *Client) void {
    switch (event) {
        .enter => |ev| {
            // The seat reports every surface of this connection; only this
            // window's own count (another window of the process has its own client).
            if (ev.surface != self.surface) return;
            self.cursor.entered(ev.serial);
            self.input_serial = ev.serial;
            self.inside = true;
            self.handlePointerMotion(ev.surface_x.toDouble(), ev.surface_y.toDouble());
        },
        .leave => |ev| {
            if (ev.surface != self.surface) return;
            self.momentum.interrupt();
            self.cursor.reset();
            self.inside = false;
            self.left_button_held = false;
            self.csd_primary = .{};
            tabs.motionLocal(self, null);
            self.cancelPendingArchiveDrag();
            self.finger_navigation.reset();
            self.app.filename.interruptClicks();
            if (self.app.dialog) |*dlg| dlg.edit.interruptClicks();
            self.app.text_dragging = false;
            self.app.cancelDrag();
            self.app.handleMotion(-1, -1);
        },
        .motion => |ev| {
            if (!self.inside) return;
            self.handlePointerMotion(ev.surface_x.toDouble(), ev.surface_y.toDouble());
        },
        .button => |ev| {
            if (!self.inside) return;
            self.momentum.interrupt();
            self.input_serial = ev.serial;
            if (ev.button == 0x110) {
                self.left_button_held = ev.state == .pressed;
                if (ev.state == .pressed) {
                    self.drag_serial = ev.serial;
                } else {
                    self.cancelPendingArchiveDrag();
                }
            }
            self.handlePointerButton(ev.button, ev.state == .pressed);
            self.syncPrimary();
        },
        .axis => |ev| {
            if (!self.inside) return;
            self.momentum.axis(ev.time, ev.axis == .horizontal_scroll, ev.value.toDouble(), self.axis_source == .finger);
            if (self.axis_source == .finger) {
                self.finger_navigation.add(
                    ev.axis == .horizontal_scroll,
                    ev.value.toDouble(),
                );
                if (ev.axis == .vertical_scroll) self.axis_delta += ev.value.toDouble();
            } else if (ev.axis == .vertical_scroll) {
                self.axis_delta += ev.value.toDouble();
            } else {
                self.horizontal_delta += ev.value.toDouble();
            }
            if (self.pointer.?.getVersion() < 5) self.flushScroll();
        },
        .axis_source => |ev| {
            self.momentum.axisSource(self.inside and ev.axis_source == .finger);
            if (self.axis_source != ev.axis_source) self.finger_navigation.reset();
            self.axis_source = ev.axis_source;
        },
        .axis_stop => |ev| {
            if (!self.inside) return;
            self.momentum.stop(ev.time, ev.axis == .horizontal_scroll);
            if (self.axis_source == .finger) {
                if (ev.axis == .horizontal_scroll) {
                    self.flushScroll();
                    if (@import("app_chooser_completion.zig").covers(&self.app, self.app.mouse_x, self.app.mouse_y)) {
                        self.finger_navigation.reset();
                        return;
                    }
                    if (self.finger_navigation.stop(true)) |gesture| {
                        if (gesture.direction) |direction| {
                            switch (direction) {
                                .back => self.app.back(),
                                .forward => self.app.forward(),
                            }
                        } else {
                            self.app.handleHorizontalScroll(gesture.horizontal_delta);
                        }
                    }
                } else {
                    _ = self.finger_navigation.stop(false);
                }
            }
        },
        .axis_discrete => |ev| {
            if (!self.inside) return;
            self.momentum.interrupt();
            if (ev.axis == .vertical_scroll) self.axis_notches = (self.axis_notches orelse 0) + @as(f64, @floatFromInt(ev.discrete)) else self.horizontal_notches = (self.horizontal_notches orelse 0) + @as(f64, @floatFromInt(ev.discrete));
        },
        .axis_value120 => |ev| {
            if (!self.inside) return;
            self.momentum.interrupt();
            if (ev.axis == .vertical_scroll) self.axis_notches = (self.axis_notches orelse 0) + @as(f64, @floatFromInt(ev.value120)) / 120.0 else self.horizontal_notches = (self.horizontal_notches orelse 0) + @as(f64, @floatFromInt(ev.value120)) / 120.0;
        },
        .frame => if (self.inside) {
            self.flushScroll();
            self.momentum.frame(self);
        },
    }
}

pub fn flushScroll(self: *Client) void {
    if (self.axis_source == .finger) {
        self.momentum.flushVertical(self, self.axis_delta);
    } else if (self.axis_source == .wheel or self.axis_source == .wheel_tilt) {
        const pixels_per_notch = 100.0;
        const pixels = if (self.axis_notches) |notches| notches * pixels_per_notch else self.axis_delta * (pixels_per_notch / 15.0);
        self.app.handleWheel(pixels, app_mod.nowMs());
        self.app.handleHorizontalScroll(if (self.horizontal_notches) |notches| notches * pixels_per_notch else self.horizontal_delta * (pixels_per_notch / 15.0));
    } else {
        if (self.axis_delta != 0) self.app.handleScroll(self.axis_delta);
        self.app.handleHorizontalScroll(self.horizontal_delta);
    }
    self.horizontal_delta = 0;
    self.horizontal_notches = null;
    self.axis_delta = 0;
    self.axis_notches = null;
}

// Only the CSD titlebar and its resize border are handled here; anything
// below is forwarded to the App with the titlebar height subtracted so
// its hardcoded content-area layout stays oblivious to decorations.
pub fn handlePointerMotion(self: *Client, x: f64, y: f64) void {
    self.momentum.interrupt();
    const old_close_hover = self.pointer_y < @as(f64, @floatFromInt(self.titlebarHeight())) and self.pointer_x >= @as(f64, @floatFromInt(self.app.w - self.titlebarHeight()));
    self.pointer_x = x;
    self.pointer_y = y;
    defer {
        if (self.app.drag_ready) {
            self.app.drag_ready = false;
            self.startFileDrag() catch self.app.setStatusNotice(@import("i18n").tr("Could not start file drag"), true);
        }
    }

    const tbh: f64 = @floatFromInt(self.titlebarHeight());
    const over_local_header = tabs.local(self) and y >= 0 and y < tbh;
    tabs.motionLocal(self, if (over_local_header and !self.left_button_held) .{ x, y } else null);
    // Do not hover hidden content under the client titlebar. A content drag
    // keeps its old path if it entered the header with the button held.
    if (over_local_header and (!self.left_button_held or self.csd_primary.owned))
        self.app.handleMotion(-1, -1)
    else if (!self.csd_primary.owned)
        self.app.handleMotion(x, @max(0, y - tbh));
    if (self.wantsCsd() and old_close_hover != (y < tbh and x >= @as(f64, @floatFromInt(self.app.w - self.titlebarHeight())))) self.app.invalidate();
    self.refreshCursor();
}

pub fn refreshCursor(self: *Client) void {
    if (self.app.column_resize != null or self.app.sidebar_resize != null) {
        self.setCursor("col-resize");
        return;
    }
    const x = self.pointer_x;
    const y = self.pointer_y;
    const tbh: f64 = @floatFromInt(self.titlebarHeight());
    if (self.wantsCsd() and !self.app.text_dragging) {
        if (ClientCursor.edgeAt(x, y, @floatFromInt(self.app.w), @as(f64, @floatFromInt(self.app.h)) + tbh)) |edge| {
            self.setCursor(ClientCursor.nameForEdge(edge));
            return;
        }
    }
    self.setCursor(if (y < tbh) "default" else self.app.pointerCursor(x, y - tbh));
}

pub fn handlePointerButton(self: *Client, button: u32, pressed: bool) void {
    defer self.refreshCursor();
    if (button == 0x110 and !pressed and self.csd_primary.release()) return;
    if (button == 0x110 and pressed and self.wantsCsd()) {
        const tbh_f: f64 = @floatFromInt(self.titlebarHeight());
        const w_f: f64 = @floatFromInt(self.app.w);
        const h_f: f64 = @as(f64, @floatFromInt(self.app.h)) + tbh_f;
        if (ClientCursor.edgeAt(self.pointer_x, self.pointer_y, w_f, h_f)) |edge| {
            self.csd_primary.claim();
            @import("app_chooser_completion.zig").dismiss(&self.app);
            if (self.seat) |seat| self.xdg_toplevel.resize(seat, self.input_serial, edge);
            return;
        }
        if (self.pointer_y < tbh_f) {
            self.csd_primary.claim();
            @import("app_chooser_completion.zig").dismiss(&self.app);
            self.handleTitlebarClick(w_f, tbh_f);
            return;
        }
    }
    self.app.handleButton(button, pressed);
}

pub fn handleTitlebarClick(self: *Client, w_f: f64, tbh_f: f64) void {
    const close_w: f64 = tbh_f;
    if (self.pointer_x >= w_f - close_w) {
        self.app.terminalRequestClose();
        return;
    }
    if (tabs.pressLocal(self, self.pointer_x, self.pointer_y)) return;
    if (self.seat) |seat| self.xdg_toplevel.move(seat, self.input_serial);
}

fn keysym(self: *Client, state: *c.xkb_state, keycode: u32) u32 {
    const sym = c.xkb_state_key_get_one_sym(state, keycode);
    const app = &self.app;
    if (!app.ctrl or app.focus != .terminal or app.dialog != null or app.menu != null) return sym;
    return @import("terminal/keymap.zig").controlSymbol(state, keycode, sym, app.shift);
}

/// One press of evdev `key` through the current XKB state.
pub fn deliverKey(self: *Client, key: u32) void {
    self.momentum.interrupt();
    const state = self.xkb_state orelse return;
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
    if (self.csd_trace_budget != 0 and self.app.ctrl and (sym == c.XKB_KEY_t or sym == c.XKB_KEY_T)) {
        const before = self.app.tabs.items.len;
        self.app.handleKey(sym, buf[0..@intCast(std.math.clamp(length, 0, 63))]);
        tabs.trace(self, "ctrl-t visible={d} before={d} after={d}", .{ @intFromBool(self.app.tabs_visible), before, self.app.tabs.items.len });
    } else self.app.handleKey(sym, buf[0..@intCast(std.math.clamp(length, 0, 63))]);
}

pub fn appRepeats(self: *Client, key: u32) bool {
    if (self.compose.consumed) return false;
    const state = self.xkb_state orelse return false;
    var buf: [64]u8 = undefined;
    const length = c.xkb_state_key_get_utf8(state, key + 8, &buf, buf.len);
    return self.app.keyRepeats(keysym(self, state, key + 8), buf[0..@intCast(std.math.clamp(length, 0, 63))]);
}

/// A due repeat of the held key, if the app still takes it where its
/// focus is now (a repeat may have opened a dialog or left a field).
pub fn repeatDue(self: *Client) void {
    const key = self.key_repeat.due(key_repeat_mod.nowMs()) orelse return;
    if (!self.appRepeats(key)) return self.key_repeat.stop();
    self.deliverKey(key);
}

pub fn keyboardEvent(_: *wl.Keyboard, event: wl.Keyboard.Event, self: *Client) void {
    switch (event) {
        .enter => |ev| {
            if (ev.surface != self.surface) return;
            self.focused = true;
            @import("app_chooser_completion.zig").setWindowFocus(&self.app, true);
            self.app.terminal.window_focused = true;
            self.app.refreshPins();
        },
        .leave => |ev| {
            if (ev.surface != self.surface) return;
            self.momentum.interrupt();
            self.focused = false;
            @import("app_chooser_completion.zig").setWindowFocus(&self.app, false);
            self.app.filename.interruptClicks();
            if (self.app.dialog) |*dlg| dlg.edit.interruptClicks();
            self.app.text_dragging = false;
            self.app.edit_revision +%= 1;
            self.app.terminal.window_focused = false;
            self.app.terminal.selection_drag.cancel();
            self.primary.cancelPaste();
            self.primary_paste_revision = null;
            self.key_repeat.stop();
            self.compose.reset();
            self.app.menu = null;
            self.app.ctrl = false;
            self.app.shift = false;
            self.app.alt = false;
            self.app.invalidate();
        },
        .keymap => |ev| {
            defer _ = c.close(ev.fd);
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
            if (self.focused) self.momentum.interrupt();
            if (self.xkb_state) |state| {
                _ = c.xkb_state_update_mask(state, ev.mods_depressed, ev.mods_latched, ev.mods_locked, 0, 0, ev.group);
                self.app.ctrl = c.xkb_state_mod_name_is_active(state, "Control", c.XKB_STATE_MODS_EFFECTIVE) > 0;
                self.app.shift = c.xkb_state_mod_name_is_active(state, "Shift", c.XKB_STATE_MODS_EFFECTIVE) > 0;
                const alt = c.xkb_state_mod_name_is_active(state, "Mod1", c.XKB_STATE_MODS_EFFECTIVE) > 0 or
                    c.xkb_state_mod_name_is_active(state, "Alt", c.XKB_STATE_MODS_EFFECTIVE) > 0;
                if (self.app.alt != alt) {
                    self.app.alt = alt;
                    if (self.app.dialog) |dlg| {
                        if (dlg.kind == .conflict) self.app.invalidate();
                    }
                }
                if (self.drag_offer != null) {
                    self.dragOver(
                        self.drag_x,
                        self.drag_y + @as(f64, @floatFromInt(self.titlebarHeight())),
                        false,
                    );
                }
            }
        },
        .key => |ev| {
            // Keys arrive at every window's keyboard object; the focused one takes them.
            if (!self.focused) return;
            self.momentum.interrupt();
            self.input_serial = ev.serial;
            if (ev.state == .pressed) {
                const state = self.xkb_state orelse return;
                self.deliverKey(ev.key);
                // Asked after the key, of the state it left: the repeats
                // go wherever this press put focus.
                const keymap_repeats = c.xkb_keymap_key_repeats(c.xkb_state_get_keymap(state), ev.key + 8) != 0;
                self.key_repeat.press(ev.key, keymap_repeats, self.appRepeats(ev.key), key_repeat_mod.nowMs());
            } else self.key_repeat.release(ev.key);
        },
        .repeat_info => |ev| self.key_repeat.setInfo(ev.rate, ev.delay),
    }
}

pub fn setCursor(self: *Client, name: [*:0]const u8) void {
    if (!self.inside) return;
    if (self.pointer) |pointer| self.cursor.show(pointer, name);
}
