//! Variable refresh rate of one display, by the rule of the classic session
//! (`output/vrr_policy.zig`): Automatic is on while a game fills the display.
//! The switch goes with a frame. A driver that needs a new mode for it says
//! no; then Always and Off count from the next mode change on.
const std = @import("std");
const c = @import("native_scene");
const Debounce = @import("output/vrr_policy.zig").Debounce;
const Frame = @import("native_kms_frame.zig");
const property_ = Frame.property;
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
/// The driver switches only with a new mode.
needs_modeset: bool = false,
/// Failed in another way; not tried again for this state.
gave_up: ?bool = null,
busy: u8 = 0,
debounce: Debounce = .{},
/// When to look again (monotonic), if no frame comes before.
wake_ns: ?u64 = null,
/// Just back at a fixed rate: the next refresh is not yet known.
settling: bool = false,

/// Whether Settings can offer it.
pub fn offered(fd: c_int, connector: u32) bool {
    const capable = property_(fd, connector, c.DRM_MODE_OBJECT_CONNECTOR, "vrr_capable") orelse return false;
    return capable.value == 1;
}

/// After the first modeset. Waits for the hardware, like that one. `atomic`:
/// a switch can go with a frame.
pub fn start(self: *Vrr, fd: c_int, path: *const Path, mode: Mode, atomic: bool) void {
    self.* = .{ .mode = mode };
    const enabled = property_(fd, path.crtc, c.DRM_MODE_OBJECT_CRTC, "VRR_ENABLED") orelse return;
    self.on = enabled.value != 0;
    const capable = offered(fd, path.connector);
    if (capable or self.on) self.setNow(fd, path, enabled.id, capable and mode == .always);
    if (capable or self.on) self.property = enabled.id;
    self.needs_modeset = !atomic;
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
    self.gave_up = null;
    self.busy = 0;
    self.debounce = .{};
    return self.property != null;
}

/// Before each frame. Off waits half a second, so a look at another window
/// does not switch twice; `wake_ns` asks for a frame then.
pub fn decide(self: *Vrr, game: bool, now_ns: u64) void {
    self.next = null;
    self.wake_ns = null;
    if (self.property == null or self.needs_modeset) return;
    const wanted = switch (self.mode) {
        .always => true,
        .auto => game,
        else => false,
    };
    if (self.gave_up) |state| {
        if (state == wanted) return;
        self.gave_up = null;
    }
    const step = self.debounce.step(wanted, self.on, now_ns);
    self.next = step.apply;
    self.wake_ns = step.wake_ns;
}

/// The rate is fixed, and a refresh has been seen at it.
pub fn steady(self: *const Vrr) bool {
    return !self.on and !self.settling;
}

pub fn accepted(self: *Vrr) void {
    self.on = self.next orelse return;
    self.settling = !self.on;
    self.busy = 0;
    self.next = null;
}

/// `result` is a negative errno. While the controller is at work, the frame
/// after this one asks again.
pub fn rejected(self: *Vrr, result: c_int, tested: bool) void {
    const wanted = self.next orelse return;
    if (result == Frame.busy and self.busy < Frame.busy_limit) {
        self.busy += 1;
        // The half second is over already.
        if (!wanted) self.debounce.off_since_ns = 1;
        return;
    }
    self.busy = 0;
    self.next = null;
    if (tested and result == -@as(c_int, @backingInt(std.posix.E.INVAL))) {
        self.needs_modeset = true;
    } else {
        self.gave_up = wanted;
        std.debug.print("native KMS: the refresh rate stays {s}, error {d}\n", .{ if (self.on) "variable" else "fixed", -result });
    }
}

test "a switch is bounded, whatever the driver says" {
    const t = std.testing;
    const second = std.time.ns_per_s;
    const no_memory = -@as(c_int, @backingInt(std.posix.E.NOMEM));
    const invalid = -@as(c_int, @backingInt(std.posix.E.INVAL));
    // Busy three times is offered again, and the fourth time given up.
    var vrr: Vrr = .{ .property = 1, .mode = .auto };
    for (0..Frame.busy_limit) |_| {
        vrr.decide(true, second);
        try t.expectEqual(@as(?bool, true), vrr.next);
        vrr.rejected(Frame.busy, true);
        try t.expect(vrr.next != null);
    }
    vrr.rejected(Frame.busy, true);
    try t.expect(vrr.next == null and vrr.gave_up == true and !vrr.needs_modeset);
    vrr.decide(true, second);
    try t.expect(vrr.next == null);
    // Another wish, or another setting, starts over.
    vrr.decide(false, second);
    vrr.decide(true, second);
    try t.expectEqual(@as(?bool, true), vrr.next);
    // Accepted by the test, and then refused.
    vrr.rejected(no_memory, false);
    try t.expect(vrr.next == null and !vrr.on and vrr.gave_up == true);
    try t.expect(vrr.setMode(.always));
    vrr.decide(false, second);
    vrr.rejected(invalid, true);
    try t.expect(vrr.needs_modeset and vrr.next == null);
    // Off asks for a frame of its own, once, and then for none.
    vrr = .{ .property = 1, .mode = .auto, .on = true };
    vrr.decide(false, second);
    try t.expect(vrr.next == null and vrr.wake_ns == second + second / 2);
    vrr.decide(false, second + second / 2);
    try t.expect(vrr.next == false and vrr.wake_ns == null);
    vrr.rejected(Frame.busy, false);
    vrr.decide(false, second + second / 2 + 1);
    try t.expect(vrr.next == false);
    vrr.accepted();
    try t.expect(!vrr.on and !vrr.steady());
    vrr.decide(false, 2 * second);
    try t.expect(vrr.next == null and vrr.wake_ns == null);
}
