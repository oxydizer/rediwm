//! Globals and window events: the registry, outputs and scale, the seat, xdg surface and toplevel, and decorations.

const std = @import("std");
const wl = @import("wayland").client.wl;
const xdg = @import("wayland").client.xdg;
const zxdg = @import("wayland").client.zxdg;
const ui_theme = @import("ui").theme;
const main_mod = @import("main.zig");
const Client = main_mod.Client;
const pointerEvent = Client.pointerEvent;
const keyboardEvent = Client.keyboardEvent;
const client_kinetic = @import("client_kinetic.zig");

pub fn registryEvent(registry: *wl.Registry, event: wl.Registry.Event, self: *Client) void {
    switch (event) {
        .global => |global| {
            const iface = std.mem.span(global.interface);
            self.momentum.global(self.app.environ.getPosix("REDIWM_NATIVE_TOUCHPAD_PHYSICS"), global.name, iface, global.version);
            self.cursor.bind(registry, global.name, iface, global.version);
            self.tabs.bind(registry, global.name, iface, global.version);
            self.inspection.bind(registry, global.name, iface, global.version);
            if (std.mem.eql(u8, iface, "zwp_text_input_manager_v3")) self.ime.manager = registry.bind(global.name, @import("wayland").client.zwp.TextInputManagerV3, 1) catch null;
            if (std.mem.eql(u8, iface, "wl_data_device_manager")) self.clipboard.manager = registry.bind(global.name, wl.DataDeviceManager, @min(global.version, 3)) catch null;
            if (std.mem.eql(u8, iface, "wl_compositor")) {
                self.compositor = registry.bind(global.name, wl.Compositor, @min(global.version, 5)) catch null;
            } else if (std.mem.eql(u8, iface, "wl_shm")) {
                self.shm = registry.bind(global.name, wl.Shm, 1) catch null;
            } else if (std.mem.eql(u8, iface, "wl_output")) {
                self.outputs.add(registry, global.name, global.version);
            } else if (std.mem.eql(u8, iface, "zxdg_output_manager_v1")) {
                self.outputs.setManager(registry, global.name, global.version);
            } else if (std.mem.eql(u8, iface, "wl_seat") and self.seat == null) {
                self.seat = registry.bind(global.name, wl.Seat, @min(global.version, 7)) catch null;
                if (self.seat) |seat| seat.setListener(*Client, seatEvent, self);
            } else if (std.mem.eql(u8, iface, "xdg_activation_v1")) {
                self.activation = registry.bind(global.name, xdg.ActivationV1, 1) catch null;
            } else if (std.mem.eql(u8, iface, "xdg_wm_base")) {
                self.wm_base = registry.bind(global.name, xdg.WmBase, @min(global.version, 2)) catch null;
                if (self.wm_base) |wm_base| wm_base.setListener(*Client, wmBaseEvent, self);
            } else if (std.mem.eql(u8, iface, "zxdg_decoration_manager_v1")) {
                self.decoration_manager = registry.bind(global.name, zxdg.DecorationManagerV1, 1) catch null;
            }
        },
        .global_remove => |ev| {
            const was_enabled = self.momentum.enabled();
            self.momentum.globalRemove(ev.name);
            if (was_enabled and !self.momentum.enabled()) client_kinetic.interrupt(self);
            self.outputs.remove(ev.name);
        },
    }
}

pub fn close(self: *Client) void {
    client_kinetic.interrupt(self);
    self.running = false;
}

pub fn wmBaseEvent(_: *xdg.WmBase, event: xdg.WmBase.Event, self: *Client) void {
    switch (event) {
        .ping => |ev| {
            if (self.wm_base) |wm_base| wm_base.pong(ev.serial);
        },
    }
}

// The window may span multiple outputs at different scales; use the
// largest scale among outputs the surface currently overlaps, per the
// usual Wayland client convention. Falls back to 1 before the first
// wl_surface.enter is received.
pub fn recomputeScale(self: *Client) void {
    const new_scale = self.outputs.current().scale;
    if (new_scale != self.scale) {
        client_kinetic.interrupt(self);
        self.scale = new_scale;
        self.app.scale = new_scale;
        self.app.dirty = true;
    }
}

pub fn surfaceEvent(_: *wl.Surface, event: wl.Surface.Event, self: *Client) void {
    switch (event) {
        .enter => |ev| {
            if (ev.output) |out| self.outputs.enter(out);
            self.app.dirty = true;
        },
        .leave => |ev| if (ev.output) |out| self.outputs.leave(out),
    }
}

pub fn seatEvent(seat: *wl.Seat, event: wl.Seat.Event, self: *Client) void {
    switch (event) {
        .capabilities => |ev| {
            if (ev.capabilities.pointer and self.pointer == null) {
                self.pointer = seat.getPointer() catch null;
                if (self.pointer) |pointer| pointer.setListener(*Client, pointerEvent, self);
            }
            if (!ev.capabilities.pointer) {
                client_kinetic.interrupt(self);
                self.cursor.clearPointer();
                self.header_primary = .{};
                self.content_primary = false;
                @import("client_tabs.zig").motionLocal(self, null);
                if (self.pointer) |pointer| pointer.release();
                self.pointer = null;
                self.app.cancelDrag();
            }
            if (ev.capabilities.keyboard and self.keyboard == null) {
                self.keyboard = seat.getKeyboard() catch null;
                if (self.keyboard) |k| k.setListener(*Client, keyboardEvent, self);
            }
            if (!ev.capabilities.keyboard) {
                client_kinetic.interrupt(self);
                if (self.keyboard) |k| k.release();
                self.keyboard = null;
            }
        },
        else => {},
    }
}

pub fn xdgSurfaceEvent(xdg_surf: *xdg.Surface, event: xdg.Surface.Event, self: *Client) void {
    switch (event) {
        .configure => |ev| {
            xdg_surf.ackConfigure(ev.serial);
            self.configured = true;
            self.app.dirty = true;
        },
    }
}

// Whether this window must draw its own titlebar: either the compositor
// never advertised zxdg_decoration_manager_v1 (no configure event will
// ever arrive, so self-decorate unconditionally), or it did negotiate a
// mode and that mode isn't server_side. Per the xdg-decoration spec, a
// mode that hasn't been negotiated yet is assumed to be client_side.
pub fn wantsCsd(self: *const Client) bool {
    return self.decoration_mode.wantsCsd();
}

pub fn titlebarHeight(self: *const Client) i32 {
    return @import("ui").decoration_policy.headerHeight(self.decoration_mode, self.fullscreen);
}

pub fn decorationEvent(_: *zxdg.ToplevelDecorationV1, event: zxdg.ToplevelDecorationV1.Event, self: *Client) void {
    switch (event) {
        .configure => |ev| {
            client_kinetic.interrupt(self);
            self.decoration_mode = @import("ui").decoration_policy.Mode.negotiated(ev.mode);
            self.app.has_titlebar = self.titlebarHeight() > 0;
            self.app.dirty = true;
        },
    }
}

pub fn xdgToplevelEvent(_: *xdg.Toplevel, event: xdg.Toplevel.Event, self: *Client) void {
    switch (event) {
        .configure => |ev| {
            client_kinetic.interrupt(self);
            self.maximized = false;
            self.fullscreen = false;
            for (ev.states.slice(xdg.Toplevel.State)) |state| switch (state) {
                .maximized => self.maximized = true,
                .fullscreen => self.fullscreen = true,
                else => {},
            };
            const tbh = self.titlebarHeight();
            self.app.has_titlebar = tbh > 0;
            if (ev.width > 0 and ev.height > 0) {
                self.app.resize(ev.width, @max(1, ev.height - tbh));
            } else if (!self.configured) {
                var width: i32 = 900;
                var height: i32 = 500;
                const output = self.outputs.firstLogicalSize();
                if (output.w > 0) width = std.math.clamp(output.w - 160, 520, 900);
                if (output.h > 0) height = std.math.clamp(output.h - 200, 240, 640);
                self.app.resize(width, height);
            }
            self.xdg_toplevel.setMinSize(520, 240 + tbh);
            self.app.dirty = true;
        },
        .close => {
            self.app.requestClose();
        },
        .configure_bounds, .wm_capabilities => {},
    }
}
