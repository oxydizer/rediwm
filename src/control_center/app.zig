//! The Settings window: `app_kit`'s host around `ControlCenter`, and the event
//! loop its service clients run on.
const std = @import("std");
const ui = @import("ui");
const i18n = @import("i18n");
const c = @import("c_gfx");
const anim = ui.anim;
const app_kit = @import("app_kit");
const Preedit = app_kit.window.Preedit;
const Composition = app_kit.window.Composition;
const panel = @import("panel.zig");
const Host = @import("Host.zig");
const ControlCenter = @import("ControlCenter.zig");
const instance = @import("instance.zig");
const Widget = ui.layout.Widget;
const ModifierMask = @import("config").keybinds.ModifierMask;

pub const App = struct {
    w: i32,
    h: i32,
    scale: i32 = 1,
    density: f64 = 1,
    dirty: bool = true,
    closed: bool = false,
    suspended: bool = false,
    focused: bool = false,
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,
    animating: bool = false,
    clipboard_revision: u64 = 0,
    paste_requested: bool = false,
    server: *Host,
    cc: *ControlCenter,
    single: *instance.Instance,
    px: f64 = -1,
    py: f64 = -1,
    recorded: bool = false,
    /// Maximized, tiled or fullscreen: the size is not ours to choose.
    placed: bool = false,
    axis_source: ?@import("wayland").client.wl.Pointer.AxisSource = null,

    pub fn getTitle(self: *App) [*:0]const u8 {
        return if (self.cc.is_welcome) i18n.trZ("Welcome to RediWM") else i18n.trZ("RediWM Settings");
    }

    pub fn requestClose(self: *App) void {
        self.cc.close();
    }

    pub fn setSuspended(self: *App, suspended: bool) void {
        if (self.suspended == suspended) return;
        self.suspended = suspended;
        self.cc.window.suspended = suspended;
        self.dirty = true;
        if (!suspended) self.cc.refresh();
    }

    pub fn themeChanged(self: *App) void {
        self.cc.requestRepaint();
        self.cc.refresh();
    }

    pub fn minimumSize(self: *App) [2]i32 {
        return .{ self.cc.minimumWidth(), self.cc.minimumHeight() };
    }

    pub fn resize(self: *App, width: i32, height: i32) void {
        const least = self.minimumSize();
        self.w = @max(width, least[0]);
        self.h = @max(height, least[1]);
        self.cc.resize(self.w, self.h);
    }

    pub fn cancelDrag(self: *App) void {
        // Focus left with a button down: commit what the drag chose so far.
        if (self.cc.pointer_down) panel.pointerButtonUp(self.cc, self.px, self.py);
        self.px = -1;
        self.py = -1;
        panel.pointerLeave(self.cc);
    }

    pub fn handleMotion(self: *App, x: f64, y: f64) void {
        self.px = x;
        self.py = y;
        panel.pointerMotion(self.cc, x, y);
    }

    pub fn handleButton(self: *App, button: u32, pressed: bool) void {
        const left = 0x110;
        if (button != left) return;
        if (pressed) panel.pointerButtonDown(self.cc, self.px, self.py, self.shift) else panel.pointerButtonUp(self.cc, self.px, self.py);
    }

    pub fn handleAxisSource(self: *App, source: @import("wayland").client.wl.Pointer.AxisSource) void {
        self.axis_source = source;
    }

    pub fn handleAxis(self: *App, _: f64, dy: f64) void {
        const notch = self.axis_source == null or self.axis_source.? == .wheel;
        panel.scrollWheel(self.cc, self.px, self.py, @floatCast(dy), notch);
    }

    pub fn cursorName(self: *App) [*:0]const u8 {
        if (panel.overDraggable(self.cc, self.px, self.py)) return "grab";
        return if (ui.input.current.overText()) "text" else "default";
    }

    pub fn handleKey(self: *App, sym: u32, text: []const u8) void {
        const cc = self.cc;
        // The recorder took it (`keyEvent`).
        if (self.recorded) {
            self.recorded = false;
            return;
        }
        if (self.ctrl and !self.alt and (sym == c.XKB_KEY_f or sym == c.XKB_KEY_F)) return cc.focusSearch();
        const key = self.keyFor(sym, text) orelse return;
        if (key == .paste) cc.pasteText() else _ = cc.selectKey(key, self.shift);
        if (cc.paste_requested) {
            cc.paste_requested = false;
            self.paste_requested = true;
        }
    }

    fn keyFor(self: *const App, sym: u32, text: []const u8) ?ui.input.Key {
        if (self.ctrl and !self.alt) switch (sym) {
            c.XKB_KEY_a, c.XKB_KEY_A => return .select_all,
            c.XKB_KEY_c, c.XKB_KEY_C => return .copy,
            c.XKB_KEY_x, c.XKB_KEY_X => return .cut,
            c.XKB_KEY_v, c.XKB_KEY_V => return .{ .paste = "" },
            else => {},
        };
        return switch (sym) {
            c.XKB_KEY_Escape => .escape,
            c.XKB_KEY_Return, c.XKB_KEY_KP_Enter => .enter,
            c.XKB_KEY_BackSpace => .backspace,
            c.XKB_KEY_Delete => .delete,
            c.XKB_KEY_Left => .left,
            c.XKB_KEY_Right => .right,
            c.XKB_KEY_Up => .up,
            c.XKB_KEY_Down => .down,
            c.XKB_KEY_Home => .home,
            c.XKB_KEY_End => .end,
            c.XKB_KEY_Page_Up => .page_up,
            c.XKB_KEY_Page_Down => .page_down,
            c.XKB_KEY_Tab, c.XKB_KEY_ISO_Left_Tab => .tab,
            else => if (!self.ctrl and !self.alt and text.len > 0 and text[0] >= 32 and text[0] != 127) .{ .char = text } else null,
        };
    }

    /// Return, Tab, Escape and Space on a button never repeat.
    pub fn keyRepeats(self: *App, sym: u32, text: []const u8) bool {
        if (self.cc.focusedTextField() != null) return switch (sym) {
            c.XKB_KEY_BackSpace, c.XKB_KEY_Delete, c.XKB_KEY_Left, c.XKB_KEY_Right => true,
            else => !self.ctrl and !self.alt and text.len > 0 and text[0] >= 32 and text[0] != 127,
        };
        return switch (sym) {
            c.XKB_KEY_Up, c.XKB_KEY_Down, c.XKB_KEY_Page_Up, c.XKB_KEY_Page_Down => true,
            else => false,
        };
    }

    pub fn keyEvent(self: *App, event: app_kit.window.KeyEvent) void {
        const cc = self.cc;
        if (cc.page != .shortcuts or cc.shortcuts.editing == null) return;
        // The host delivers this key after the recorder; Escape may end it here.
        self.recorded = event.kind == .press;
        const evdev = event.keycode - 8;
        switch (event.kind) {
            .repeat => {},
            .release => cc.shortcuts.release(evdev),
            .press => {
                var syms: [*c]const c.xkb_keysym_t = null;
                const count = c.xkb_state_key_get_syms(event.state, event.keycode, &syms);
                const mods: ModifierMask = @bitCast(c.xkb_state_serialize_mods(event.state, c.XKB_STATE_MODS_EFFECTIVE));
                for (0..@intCast(@max(0, count))) |i| cc.shortcuts.capture(cc, evdev, @fromBackingInt(@intCast(syms[i])), mods);
            },
        }
    }

    /// A modifier pressed after the main key still joins the shortcut.
    pub fn modifiersChanged(self: *App, state: *c.xkb_state) void {
        const cc = self.cc;
        if (cc.page != .shortcuts or cc.shortcuts.editing == null) return;
        cc.shortcuts.modifiers(cc, @bitCast(c.xkb_state_serialize_mods(state, c.XKB_STATE_MODS_EFFECTIVE)));
    }

    /// Recording a shortcut needs the keys the compositor would take.
    pub fn inhibitShortcuts(self: *App) bool {
        return self.focused and self.cc.page == .shortcuts and self.cc.shortcuts.editing != null;
    }

    pub fn takeActivationToken(self: *App) ?[:0]const u8 {
        return self.single.takeToken();
    }

    pub fn clipboardText(self: *App) []const u8 {
        return self.cc.copied;
    }

    pub fn pasteText(self: *App, bytes: []const u8) void {
        self.cc.pasted(bytes);
    }

    fn typedField(self: *const App) ?*const Widget {
        // A number is typed directly, never composed.
        if (@import("number.zig").focused(ui.input.current.focused) != null) return null;
        const field = self.cc.focusedTextField() orelse return null;
        return if (field.kind == .text_input) field else null;
    }

    pub fn composition(self: *App) ?Composition {
        const field = self.typedField() orelse return null;
        const data = field.kind.text_input;
        var hash = std.hash.Wyhash.init(0);
        hash.update(field.name orelse "");
        std.hash.autoHash(&hash, @intFromPtr(data.owner));
        std.hash.autoHash(&hash, data.id);
        return .{ .target = hash.final(), .caret = .{
            .x = @intFromFloat(@round(field.computed_x)),
            .y = @intFromFloat(@round(field.computed_y)),
            .w = 1,
            .h = @intFromFloat(@round(@max(1, field.computed_height))),
        } };
    }

    pub fn commitComposition(self: *App, text: []const u8) void {
        if (text.len == 0 or !std.unicode.utf8ValidateSlice(text)) return;
        for (text) |byte| if (byte < 32 or byte == 127) return;
        _ = self.cc.selectKey(.{ .char = text }, false);
    }

    pub fn setPreedit(self: *App, preedit: Preedit) void {
        const cursor: i32 = if (preedit.cursor) |range| @intCast(range[0]) else -1;
        if (ui.input.current.setPreedit(preedit.text, cursor)) self.cc.requestWidgetRepaint();
    }

    pub fn pollFds(self: *App, fds: []c.struct_pollfd) usize {
        fds[0] = .{ .fd = self.server.wl_server.loop.getFd(), .events = c.POLLIN, .revents = 0 };
        return 1;
    }

    pub fn pollReady(self: *App, _: []const c.struct_pollfd) void {
        self.dispatch();
    }

    fn dispatch(self: *App) void {
        self.server.wl_server.loop.dispatch(0) catch {};
    }

    pub fn onLoop(self: *App, now: i64) void {
        const cc = self.cc;
        cc.setActivated(self.focused);
        if (self.server.input_sources != null or self.server.link.connected()) self.server.wl_server.loop.dispatchIdle();
        if (self.single.takeRequest()) |request| request.show(cc);
        cc.window.scale = @floatCast(self.density);
        if (cc.window.requested) |size| {
            cc.window.requested = null;
            if (!self.placed) self.resize(size[0], size[1]);
        }
        if (cc.closed) {
            self.closed = true;
            return;
        }
        if (cc.copied_revision != self.clipboard_revision) self.clipboard_revision = cc.copied_revision;
        if (!self.suspended and (cc.frame_wanted or self.animating)) {
            cc.frame_wanted = false;
            self.animating = cc.tick(now);
        }
        if (cc.dirty or !cc.unshown.isEmpty()) self.dirty = true;
        @import("slider_live.zig").applyPreview(cc, now);
    }

    pub fn timeoutMs(self: *App, now: i64) ?i64 {
        return @import("slider_live.zig").timeoutMs(self.cc, now);
    }

    pub fn frameDamage(self: *App) ui.repaint.Region {
        if (self.cc.dirty or self.cc.pixels.len == 0) self.cc.paintContent();
        const damage = self.cc.unshown;
        self.cc.unshown.clear();
        return damage;
    }

    pub fn render(self: *App, cr: *c.cairo_t) void {
        const cc = self.cc;
        // Idle panels free their pixels; a repaint for the host needs them back.
        if (cc.pixels.len == 0) cc.paintContent();
        const width, const height = cc.pixelSize();
        if (cc.pixels.len != @as(usize, @intCast(width)) * @as(usize, @intCast(height))) return;
        const image = c.cairo_image_surface_create_for_data(@ptrCast(cc.pixels.ptr), c.CAIRO_FORMAT_ARGB32, width, height, width * 4) orelse return;
        defer c.cairo_surface_destroy(image);
        c.cairo_save(cr);
        defer c.cairo_restore(cr);
        c.cairo_scale(cr, @as(f64, @floatFromInt(cc.panel_box.width)) / @as(f64, @floatFromInt(width)), @as(f64, @floatFromInt(cc.panel_box.height)) / @as(f64, @floatFromInt(height)));
        c.cairo_set_source_surface(cr, image, 0, 0);
        c.cairo_pattern_set_filter(c.cairo_get_source(cr), c.CAIRO_FILTER_NEAREST);
        c.cairo_set_operator(cr, c.CAIRO_OPERATOR_SOURCE);
        c.cairo_paint(cr);
    }
};
