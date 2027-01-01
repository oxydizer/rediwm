//! Variable refresh rate of one display, by the rule of the classic session
//! (`output/vrr_policy.zig`): Automatic is on while a game fills the display.
//! The switch goes with a frame. A driver that needs a new mode for it says
//! no; then Always and Off count from the next mode change on. Only the
//! decisions are here; `native_kms_frame.zig` asks the display.
const std = @import("std");
const policy = @import("output/vrr_policy.zig");
const Vrr = @This();

/// How often something is offered to a controller at work.
pub const busy_limit = 3;
pub const busy_error = -@as(c_int, @backingInt(std.posix.E.BUSY));

/// As the config numbers them.
pub const Mode = policy.Mode;

/// VRR_ENABLED of the controller, if the display can do it.
property: ?u32 = null,
on: bool = false,
mode: Mode = .off,
/// For the next frame.
next: ?bool = null,
/// A switch can go with a frame. Without atomic commits it never can, and the
/// setting counts from the next mode change on.
with_frames: bool = true,
/// The driver said so for this setting.
needs_modeset: bool = false,
/// Failed in another way; not tried again for this state.
gave_up: ?bool = null,
busy: u8 = 0,
debounce: policy.Debounce = .{},
/// When to look again (monotonic), if no frame comes before.
wake_ns: ?u64 = null,
/// Just back at a fixed rate: the next refresh is not yet known.
settling: bool = false,

/// True when a frame is wanted, to look at it again.
pub fn setMode(self: *Vrr, mode: Mode) bool {
    if (self.mode == mode) return false;
    self.mode = mode;
    self.needs_modeset = false;
    self.gave_up = null;
    self.busy = 0;
    self.debounce = .{};
    return self.property != null and self.with_frames;
}

/// For Settings: the choice is saved, and waits for a new mode.
pub fn waitsForMode(self: *const Vrr) bool {
    return self.needs_modeset or (self.property != null and !self.with_frames);
}

/// Before each frame. Off waits half a second, so a look at another window
/// does not switch twice; `wake_ns` asks for a frame then.
pub fn decide(self: *Vrr, game: bool, now_ns: u64) void {
    self.next = null;
    self.wake_ns = null;
    if (self.property == null or !self.with_frames or self.needs_modeset) return;
    // Only a display that is on has frames to decide about.
    const wanted = policy.wanted(.{ .mode = self.mode, .game = game, .blocked = false });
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
    if (result == busy_error and self.busy < busy_limit) {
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

test "native refresh rate switch is bounded, whatever the driver says" {
    const t = std.testing;
    const second = std.time.ns_per_s;
    const no_memory = -@as(c_int, @backingInt(std.posix.E.NOMEM));
    const invalid = -@as(c_int, @backingInt(std.posix.E.INVAL));
    // Busy three times is offered again, and the fourth time given up.
    var vrr: Vrr = .{ .property = 1, .mode = .auto };
    for (0..busy_limit) |_| {
        vrr.decide(true, second);
        try t.expectEqual(@as(?bool, true), vrr.next);
        vrr.rejected(busy_error, true);
        try t.expect(vrr.next != null);
    }
    vrr.rejected(busy_error, true);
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
    vrr.rejected(busy_error, false);
    vrr.decide(false, second + second / 2 + 1);
    try t.expect(vrr.next == false);
    vrr.accepted();
    try t.expect(!vrr.on and !vrr.steady());
    vrr.decide(false, 2 * second);
    try t.expect(vrr.next == null and vrr.wake_ns == null);
    // Without atomic commits a new setting asks for no frame, ever.
    vrr = .{ .property = 1, .with_frames = false };
    for ([_]Mode{ .always, .auto, .off, .always }) |mode| {
        try t.expect(!vrr.setMode(mode) and vrr.waitsForMode());
        vrr.decide(true, second);
        try t.expect(vrr.next == null and vrr.wake_ns == null);
    }
}
