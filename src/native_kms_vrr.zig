//! Variable refresh rate of one display, by the rule of the classic session
//! (`output/vrr_policy.zig`): Automatic is on while a game fills the display.
//! The switch goes with a frame. A driver that needs a new mode for it says
//! no; then Always and Off count from the next mode change on.
const std = @import("std");
const c = @import("native_scene");
const Debounce = @import("output/vrr_policy.zig").Debounce;
const property_ = @import("native_kms_frame.zig").property;
const Path = c.struct_kms_path;
const Vrr = @This();

/// As the config numbers them.
pub const Mode = enum(u8) { off, auto, always, _ };

/// VRR_ENABLED of the controller, if the display can do it.
property: ?u32 = null,
on: bool = false,
mode: Mode = .off,
/// For the next frame.
next: ?bool = null,
needs_modeset: bool = false,
debounce: Debounce = .{},

/// Whether Settings can offer it.
pub fn offered(fd: c_int, connector: u32) bool {
    const capable = property_(fd, connector, c.DRM_MODE_OBJECT_CONNECTOR, "vrr_capable") orelse return false;
    return capable.value == 1;
}

/// After the first modeset. Waits for the hardware, like that one.
pub fn start(self: *Vrr, fd: c_int, path: *const Path, mode: Mode) void {
    self.* = .{ .mode = mode };
    const enabled = property_(fd, path.crtc, c.DRM_MODE_OBJECT_CRTC, "VRR_ENABLED") orelse return;
    self.on = enabled.value != 0;
    const capable = offered(fd, path.connector);
    if (capable or self.on) self.setNow(fd, path, enabled.id, capable and mode == .always);
    if (capable) self.property = enabled.id;
}

/// The next session must not inherit it.
pub fn stop(self: *Vrr, fd: c_int, path: *const Path) void {
    if (self.property) |id| self.setNow(fd, path, id, false);
    self.* = .{};
}

fn setNow(self: *Vrr, fd: c_int, path: *const Path, id: u32, on: bool) void {
    if (self.on == on) return;
    if (c.drmModeObjectSetProperty(fd, path.crtc, c.DRM_MODE_OBJECT_CRTC, id, @intFromBool(on)) == 0) {
        self.on = on;
    } else std.debug.print("native KMS: {s} keeps its refresh rate, errno={d}\n", .{ std.mem.sliceTo(&path.mode.name, 0), std.c._errno().* });
}

/// True when a frame is wanted, to look at it again.
pub fn setMode(self: *Vrr, mode: Mode) bool {
    if (self.mode == mode) return false;
    self.mode = mode;
    self.needs_modeset = false;
    self.debounce = .{};
    return self.property != null;
}

/// Before each frame. Off waits half a second, so a look at another window
/// does not switch twice; without frames nobody sees the difference.
pub fn decide(self: *Vrr, game: bool, now_ns: u64) void {
    self.next = null;
    if (self.property == null or self.needs_modeset) return;
    const wanted = switch (self.mode) {
        .always => true,
        .auto => game,
        else => false,
    };
    self.next = self.debounce.step(wanted, self.on, now_ns).apply;
}

pub fn accepted(self: *Vrr) void {
    self.on = self.next orelse return;
    self.next = null;
}

pub fn rejected(self: *Vrr) void {
    self.needs_modeset = true;
    self.next = null;
}
