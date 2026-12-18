//! Globals and window events: the registry, outputs and scale, the seat, xdg surface and toplevel, and decorations.

const std = @import("std");
const wl = @import("wayland").client.wl;
const xdg = @import("wayland").client.xdg;
const zxdg = @import("wayland").client.zxdg;
const main_mod = @import("main.zig");
const Client = main_mod.Client;
const CSD_TITLEBAR_H = main_mod.CSD_TITLEBAR_H;
const dataDeviceEvent = main_mod.dataDeviceEvent;
const pointerEvent = Client.pointerEvent;
const keyboardEvent = Client.keyboardEvent;

pub fn registryEvent(registry: *wl.Registry, event: wl.Registry.Event, self: *Client) void {
    switch (event) {
        .global => |global| {
            const iface = std.mem.span(global.interface);
            self.inspection.bind(registry, global.name, iface, global.version);
            self.cursor.bind(registry, global.name, iface, global.version);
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
            } else if (std.mem.eql(u8, iface, "wl_data_device_manager")) {
                self.data_manager = registry.bind(global.name, wl.DataDeviceManager, @min(global.version, 3)) catch null;
            }
        },
        .global_remove => |ev| self.outputs.remove(ev.name),
    }
}

pub fn surfaceEvent(_: *wl.Surface, event: wl.Surface.Event, self: *Client) void {
    switch (event) {
        .enter => |ev| if (ev.output) |out| self.outputs.enter(out),
        .leave => |ev| if (ev.output) |out| self.outputs.leave(out),
    }
}

pub fn recomputeScale(self: *Client) void {
    const new_scale = self.outputs.current().scale;
    if (new_scale != self.scale) {
        self.scale = new_scale;
        self.app.scale = new_scale;
        self.app.dirty = true;
    }
}

pub fn wmBaseEvent(wm_base: *xdg.WmBase, event: xdg.WmBase.Event, _: *Client) void {
    switch (event) {
        .ping => |ev| wm_base.pong(ev.serial),
    }
}

pub fn seatEvent(_: *wl.Seat, event: wl.Seat.Event, self: *Client) void {
    switch (event) {
        .capabilities => |ev| {
            if (ev.capabilities.pointer and self.pointer == null) {
                self.pointer = self.seat.?.getPointer() catch null;
                if (self.pointer) |pointer| pointer.setListener(*Client, pointerEvent, self);
            }
            if (!ev.capabilities.pointer) {
                self.cursor.clearPointer();
                if (self.pointer) |pointer| pointer.release();
                self.pointer = null;
            }
            if (ev.capabilities.keyboard and self.keyboard == null) {
                self.keyboard = self.seat.?.getKeyboard() catch null;
                if (self.keyboard) |k| k.setListener(*Client, keyboardEvent, self);
            }
            if (!ev.capabilities.keyboard) {
                if (self.keyboard) |k| k.release();
                self.keyboard = null;
            }
            if (self.data_manager) |mgr| {
                if (self.data_device == null) {
                    self.data_device = mgr.getDataDevice(self.seat.?) catch null;
                    if (self.data_device) |device| device.setListener(*Client, dataDeviceEvent, self);
                }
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

pub fn wantsCsd(self: *const Client) bool {
    return self.decoration_mode != .server_side;
}

pub fn titlebarHeight(self: *const Client) i32 {
    return if (self.wantsCsd()) CSD_TITLEBAR_H else 0;
}

pub fn decorationEvent(_: *zxdg.ToplevelDecorationV1, event: zxdg.ToplevelDecorationV1.Event, self: *Client) void {
    switch (event) {
        .configure => |ev| {
            self.decoration_mode = switch (ev.mode) {
                .server_side => .server_side,
                .client_side => .client_side,
                else => .client_side,
            };
            self.app.dirty = true;
        },
    }
}

pub fn xdgToplevelEvent(_: *xdg.Toplevel, event: xdg.Toplevel.Event, self: *Client) void {
    switch (event) {
        .configure => |ev| {
            const tbh = self.titlebarHeight();
            if (ev.width > 0 and ev.height > 0) {
                self.app.resize(ev.width, @max(1, ev.height - tbh));
            } else if (!self.configured) {
                var width: i32 = 1000;
                var height: i32 = 700;
                const output = self.outputs.firstLogicalSize();
                if (output.w > 0) width = std.math.clamp(output.w - 160, 480, 1200);
                if (output.h > 0) height = std.math.clamp(output.h - 180, 360, 800);
                self.app.resize(width, height);
            }
            self.xdg_toplevel.setMinSize(480, 320 + tbh);
            self.app.dirty = true;
        },
        .close => {
            self.app.requestClose();
        },
        .configure_bounds, .wm_capabilities => {},
    }
}
