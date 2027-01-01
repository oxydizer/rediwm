//! Touchscreens. A touch on a client that binds wl_touch goes to it as
//! touch; anything else (shell UI, window chrome, clients without wl_touch,
//! the lock, dialogs, menus) drives the pointer with the first finger, so it
//! gets exactly the mouse's policy. Further fingers during emulation are
//! dropped.
//!
//! Mapping resolution, one policy for hotplug, reload and explicit changes:
//! a configured `[[input_device]]` output override, else the output the
//! device reports (libinput's WL_OUTPUT udev property), else the built-in
//! panel: a laptop's touchscreen must not stretch across an external monitor.
//! A configured override whose output is unavailable suspends the device —
//! its preference stays stored, but its touches do nothing until the target
//! returns, never a different monitor.
const std = @import("std");
const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");
const Input = @import("../Input.zig");
const Output = @import("../Output.zig");
const Server = @import("../Server.zig");
const config = @import("config");
const identity_mod = @import("../pointer_identity.zig");
const libinput = @import("../libinput.zig");
const scene_data = @import("../scene_data.zig");
const gpa = @import("../main.zig").gpa;
const Self = @This();

const log = std.log.scoped(.touch);

const max_points = 16;

input: *Input,
devices: wl.list.Head(Device, .link) = undefined,
points: [max_points]Point = undefined,
point_count: usize = 0,
/// The touch id driving the emulated pointer; a global seat id.
next_seat_id: i32 = 0,
/// Whether any finger drives the pointer.
emulating: bool = false,

down: wl.Listener(*wlr.Touch.event.Down) = .init(handleDown),
up: wl.Listener(*wlr.Touch.event.Up) = .init(handleUp),
motion: wl.Listener(*wlr.Touch.event.Motion) = .init(handleMotion),
cancel: wl.Listener(*wlr.Touch.event.Cancel) = .init(handleCancel),
frame: wl.Listener(void) = .init(handleFrame),

const Point = struct {
    device: *wlr.InputDevice,
    /// The raw id, unique only within its device.
    id: i32,
    /// Unique across every connected touchscreen, so wl_touch clients never
    /// see two live points with the same id.
    seat_id: i32,
    route: union(enum) {
        /// Sent as wl_touch; coordinates stay relative to the pressed surface.
        client: Input.SurfaceAnchor,
        /// Drives the pointer.
        pointer,
        /// Swallowed: an extra finger during emulation, the touch that woke
        /// blanked displays, or a suspended device's touches.
        ignored,
    },
};

pub const Device = struct {
    owner: *Self,
    device: *wlr.InputDevice,
    link: wl.list.Link = undefined,
    /// Live token for Settings callbacks; never persisted.
    id: u64,
    identity: ?identity_mod.Identity,
    /// Once a key collides, removing one peer cannot prove which device remains.
    identity_ambiguous: bool = false,
    /// A configured mapping whose output is unavailable. Re-resolved by
    /// every remap; only actionable delivery is suspended, never idle wake.
    suspended: bool = false,
    applied_mapping: ?MappingSnapshot = null,
    destroy: wl.Listener(*wlr.InputDevice) = .init(handleDestroy),

    /// The returned key borrows this live Device, never the configuration
    /// arena. Ambiguous keys must neither read nor write a persisted mapping.
    pub fn persistentId(tracked: *const Device) ?[]const u8 {
        if (tracked.identity_ambiguous) return null;
        const identity = if (tracked.identity) |*value| value else return null;
        var iterator = tracked.owner.devices.iterator(.forward);
        while (iterator.next()) |other| {
            if (other == tracked) continue;
            if (other.identity) |other_identity| {
                if (std.mem.eql(u8, identity.text(), other_identity.text())) return null;
            }
        }
        return identity.text();
    }

    /// The stored override, even when its output is not connected.
    pub fn configuredOutput(tracked: *const Device) ?[]const u8 {
        const id = tracked.persistentId() orelse return null;
        const records = tracked.owner.input.server.config.input_devices;
        const record = config.input_device.find(records, id) orelse return null;
        return record.output;
    }
};

pub const MappingKind = enum { configured, backend, builtin, layout, suspended };
pub const Mapping = struct { kind: MappingKind, output: ?*Output };

/// Value-only snapshot of the effective coordinate space.
/// Never retain an output pointer across layout changes.
const MappingSnapshot = struct {
    output_id: ?usize = null,
    bounds: wlr.Box = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    transform: i32 = 0,
    scale: f32 = 1,
    suspended: bool = false,

    fn capture(server: *Server, resolved: Mapping) MappingSnapshot {
        if (resolved.kind == .suspended) return .{ .suspended = true };

        var snapshot: MappingSnapshot = .{};
        if (resolved.output) |output| {
            snapshot.output_id = output.id;
            snapshot.transform = @intFromEnum(output.wlr_output.transform);
            snapshot.scale = output.wlr_output.scale;
            server.output_layout.getBox(output.wlr_output, &snapshot.bounds);
        } else {
            server.output_layout.getBox(null, &snapshot.bounds);
        }
        return snapshot;
    }
};

/// The single mapping policy, read by remapping and by Settings/IPC reports.
/// Availability is re-resolved on every call; no output pointer is retained.
pub fn mapping(tracked: *const Device) Mapping {
    const server = tracked.owner.input.server;
    if (tracked.configuredOutput()) |wanted| {
        if (availableOutput(server, wanted)) |output| return .{ .kind = .configured, .output = output };
        return .{ .kind = .suspended, .output = null };
    }
    const touch = tracked.device.toTouch();
    if (touch.output_name) |reported| {
        if (reported[0] != 0) {
            const wanted = std.mem.span(reported);
            if (availableOutput(server, wanted)) |output| return .{ .kind = .backend, .output = output };
            return .{ .kind = .layout, .output = null };
        }
    }
    var iterator = server.outputs.iterator(.forward);
    while (iterator.next()) |output| {
        if (!output.isAvailable()) continue;
        if (Output.isBuiltinPanel(std.mem.span(output.wlr_output.name))) return .{ .kind = .builtin, .output = output };
    }
    return .{ .kind = .layout, .output = null };
}

fn availableOutput(server: *Server, name: []const u8) ?*Output {
    var iterator = server.outputs.iterator(.forward);
    while (iterator.next()) |output| {
        if (!output.isAvailable()) continue;
        if (std.mem.eql(u8, std.mem.span(output.wlr_output.name), name)) return output;
    }
    return null;
}

pub fn init(self: *Self, input: *Input) void {
    self.* = .{ .input = input };
    self.devices.init();
    const cursor = input.cursor;
    cursor.events.touch_down.add(&self.down);
    cursor.events.touch_up.add(&self.up);
    cursor.events.touch_motion.add(&self.motion);
    cursor.events.touch_cancel.add(&self.cancel);
    cursor.events.touch_frame.add(&self.frame);
}

pub fn deinit(self: *Self) void {
    self.down.link.remove();
    self.up.link.remove();
    self.motion.link.remove();
    self.cancel.link.remove();
    self.frame.link.remove();
    while (self.devices.first()) |device| release(device);
}

/// Resolves a live token; callbacks must never retain a device pointer.
pub fn findDevice(self: *Self, id: u64) ?*Device {
    var iterator = self.devices.iterator(.forward);
    while (iterator.next()) |tracked| if (tracked.id == id) return tracked;
    return null;
}

fn trackedFor(self: *Self, device: *wlr.InputDevice) ?*Device {
    var iterator = self.devices.iterator(.forward);
    while (iterator.next()) |tracked| if (tracked.device == device) return tracked;
    return null;
}

pub fn addDevice(self: *Self, device: *wlr.InputDevice) void {
    const tracked = gpa.create(Device) catch {
        log.err("could not track a touch device", .{});
        return;
    };
    const id = self.input.next_touch_id;
    self.input.next_touch_id = std.math.add(u64, id, 1) catch {
        gpa.destroy(tracked);
        log.err("touch device ids exhausted", .{});
        return;
    };
    tracked.* = .{ .owner = self, .device = device, .id = id, .identity = libinput.getTouchIdentity(device) };
    device.events.destroy.add(&tracked.destroy);
    self.devices.append(tracked);
    markIdentityCollisions(tracked);
    self.input.cursor.attachInputDevice(device);
    // A new identity collision can invalidate an existing peer's override.
    // Re-resolve every device before publishing the updated Settings state.
    self.remap();
    refreshSettings(self);
}

/// Re-maps every touchscreen after the outputs or the configuration change.
pub fn remap(self: *Self) void {
    var iterator = self.devices.iterator(.forward);
    while (iterator.next()) |tracked| self.mapDevice(tracked);
}

fn mapDevice(self: *Self, tracked: *Device) void {
    const resolved = mapping(tracked);
    const next = MappingSnapshot.capture(self.input.server, resolved);
    // Routine refreshes must not interrupt an active gesture.
    if (tracked.applied_mapping) |previous| {
        if (!std.meta.eql(previous, next)) self.cancelDevicePoints(tracked.device);
    }
    tracked.applied_mapping = next;
    tracked.suspended = next.suspended;
    self.input.cursor.mapInputToOutput(tracked.device, if (resolved.output) |found| found.wlr_output else null);
}

fn markIdentityCollisions(tracked: *Device) void {
    const identity = tracked.identity orelse return;
    var iterator = tracked.owner.devices.iterator(.forward);
    while (iterator.next()) |other| {
        if (other == tracked) continue;
        if (other.identity) |other_identity| {
            if (std.mem.eql(u8, identity.text(), other_identity.text())) {
                tracked.identity_ambiguous = true;
                other.identity_ambiguous = true;
            }
        }
    }
}

fn refreshSettings(self: *Self) void {
    self.input.server.settingsChanged();
}

fn handleDestroy(listener: *wl.Listener(*wlr.InputDevice), _: *wlr.InputDevice) void {
    const tracked: *Device = @fieldParentPtr("destroy", listener);
    const self = tracked.owner;
    // Its up events will never arrive.
    self.cancelDevicePoints(tracked.device);
    if (@import("devices.zig").heard(tracked.device)) self.input.server.sounds.deviceChanged(false);
    release(tracked);
    self.input.updateCapabilities();
    refreshSettings(self);
}

fn release(tracked: *Device) void {
    tracked.link.remove();
    tracked.destroy.link.remove();
    gpa.destroy(tracked);
}

fn find(self: *Self, device: *wlr.InputDevice, id: i32) ?usize {
    for (self.points[0..self.point_count], 0..) |point, i| {
        if (point.device == device and point.id == id) return i;
    }
    return null;
}

fn handleDown(listener: *wl.Listener(*wlr.Touch.event.Down), event: *wlr.Touch.event.Down) void {
    const self: *Self = @fieldParentPtr("down", listener);
    const input = self.input;
    const server = input.server;
    @import("../startup.zig").markFirstInput();
    @import("../show_desktop.zig").endPeek(server);
    if (self.find(&event.touch.base, event.touch_id)) |stale| self.endPoint(stale, event.time_msec, true);
    if (self.point_count == max_points) return;

    var point: Point = .{
        .device = &event.touch.base,
        .id = event.touch_id,
        .seat_id = self.next_seat_id,
        .route = .ignored,
    };
    self.next_seat_id +%= 1;
    defer {
        self.points[self.point_count] = point;
        self.point_count += 1;
    }
    if (server.idle) |idle| {
        if (idle.isBlanked()) {
            // Like a mouse button, the waking touch does nothing else.
            idle.notifyActivity(.touch);
            return;
        }
        idle.notifyActivity(.touch);
    }
    // A configured mapping that is currently unreachable suspends delivery;
    // waking the displays above still works.
    if (self.trackedFor(&event.touch.base)) |tracked| {
        if (tracked.suspended) return;
    }

    var lx: f64 = undefined;
    var ly: f64 = undefined;
    input.cursor.absoluteToLayoutCoords(&event.touch.base, event.x, event.y, &lx, &ly);
    if (!self.emulating and input.directInputReachesClients()) {
        const hit = scene_data.hitTest(server, lx, ly);
        if (input.clientTarget(hit, lx, ly)) |target| {
            if (bindsTouch(input.seat, target.surface)) {
                input.focusForPress(hit);
                if (input.seat.touchNotifyDown(target.surface, event.time_msec, point.seat_id, target.sx, target.sy) != 0) {
                    point.route = .{ .client = target.anchor };
                    return;
                }
            }
        }
    }
    // Only one finger drives the pointer, and not while fingers are on a client.
    if (self.emulating or input.seat.touchNumPoints() > 0) return;
    self.emulating = true;
    point.route = .pointer;
    input.layoutMotion(&event.touch.base, lx, ly, event.time_msec);
    input.processButton(&event.touch.base, Input.btn_left, .pressed, event.time_msec);
    input.seat.pointerNotifyFrame();
}

fn bindsTouch(seat: *wlr.Seat, surface: *wlr.Surface) bool {
    const client = seat.clientForWlClient(surface.resource.getClient()) orelse return false;
    return !client.touches.empty();
}

fn handleUp(listener: *wl.Listener(*wlr.Touch.event.Up), event: *wlr.Touch.event.Up) void {
    const self: *Self = @fieldParentPtr("up", listener);
    const index = self.find(&event.touch.base, event.touch_id) orelse return;
    if (self.points[index].route != .ignored) {
        if (self.input.server.idle) |idle| idle.notifyActivity(.touch);
    }
    self.endPoint(index, event.time_msec, false);
}

fn handleMotion(listener: *wl.Listener(*wlr.Touch.event.Motion), event: *wlr.Touch.event.Motion) void {
    const self: *Self = @fieldParentPtr("motion", listener);
    const input = self.input;
    const index = self.find(&event.touch.base, event.touch_id) orelse return;
    const point = self.points[index];
    if (point.route == .ignored) return;
    if (input.server.idle) |idle| idle.notifyActivity(.touch);
    var lx: f64 = undefined;
    var ly: f64 = undefined;
    input.cursor.absoluteToLayoutCoords(&event.touch.base, event.x, event.y, &lx, &ly);
    switch (point.route) {
        .client => |anchor| {
            const local = anchor.local(input, lx, ly);
            input.seat.touchNotifyMotion(event.time_msec, point.seat_id, local.x, local.y);
        },
        .pointer => {
            input.layoutMotion(&event.touch.base, lx, ly, event.time_msec);
            input.seat.pointerNotifyFrame();
        },
        .ignored => {},
    }
}

fn handleCancel(listener: *wl.Listener(*wlr.Touch.event.Cancel), event: *wlr.Touch.event.Cancel) void {
    const self: *Self = @fieldParentPtr("cancel", listener);
    const index = self.find(&event.touch.base, event.touch_id) orelse return;
    self.endPoint(index, event.time_msec, true);
}

fn handleFrame(listener: *wl.Listener(void)) void {
    const self: *Self = @fieldParentPtr("frame", listener);
    self.input.seat.touchNotifyFrame();
}

/// Lifts a finger: a client gets up (or cancel), the emulated pointer a release.
fn endPoint(self: *Self, index: usize, time_msec: u32, canceled: bool) void {
    const input = self.input;
    const point = self.points[index];
    self.points[index] = self.points[self.point_count - 1];
    self.point_count -= 1;
    switch (point.route) {
        .client => {
            if (canceled) {
                if (input.seat.touchGetPoint(point.seat_id)) |wlr_point| {
                    input.seat.touchNotifyCancel(wlr_point.client);
                    // Cancel ends every touch of that client.
                    var i: usize = self.point_count;
                    while (i > 0) {
                        i -= 1;
                        if (self.points[i].route == .client and input.seat.touchGetPoint(self.points[i].seat_id) == null) {
                            self.points[i] = self.points[self.point_count - 1];
                            self.point_count -= 1;
                        }
                    }
                }
            } else {
                _ = input.seat.touchNotifyUp(time_msec, point.seat_id);
            }
        },
        .pointer => {
            self.emulating = false;
            input.processButton(point.device, Input.btn_left, .released, time_msec);
            input.seat.pointerNotifyFrame();
        },
        .ignored => {},
    }
}

/// Ends every active point of a device before its coordinate mapping moves.
fn cancelDevicePoints(self: *Self, device: *wlr.InputDevice) void {
    var i: usize = self.point_count;
    while (i > 0) {
        i -= 1;
        // Canceling a client's touch can end several points at once.
        if (i >= self.point_count) continue;
        if (self.points[i].device == device) self.endPoint(i, 0, true);
    }
}
