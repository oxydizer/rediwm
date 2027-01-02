//! Static unless a visible selector is receiving primary presentation
//! callbacks. Share Classic's decorative idle clock and drift integration.
const std = @import("std");
const Idle = @import("effects/idle_clock.zig");
const Drift = @This();

clock: Idle = .{},
last: i64 = 0,
reading: i64 = 0,
phase: f32 = 0,
waiting: bool = false,

pub fn input(self: *Drift, now: i64) bool {
    const resume_loop = self.clock.stopped(now);
    self.clock.noteInput(now);
    if (resume_loop) {
        self.last = now;
        self.reading = self.clock.read(now);
    }
    return resume_loop;
}

pub fn presented(self: *Drift) bool {
    if (!self.waiting) return false;
    self.waiting = false;
    return true;
}

// Only request the next shared deadline after a presentation. Controls
// repaints do not count as input and cannot restart a stopped loop.
pub fn step(self: *Drift, now: i64, interval: i64, speed: f32, delay: *c_int) void {
    if (!(speed > 0)) {
        self.* = .{};
        return;
    }
    if (self.clock.input_ms == null) {
        _ = self.input(now);
        self.waiting = true;
    }
    if (self.waiting) return;
    if (now - self.last >= interval) {
        const reading = self.clock.read(now);
        const seconds = @as(f32, @floatFromInt(std.math.clamp(reading - self.reading, 0, 250))) / 1000;
        self.reading = reading;
        self.last = now;
        const next = @mod(self.phase + seconds * std.math.clamp(speed, 0.2, 2) * 0.35, 2 * std.math.pi);
        self.waiting = next != self.phase;
        self.phase = next;
    }
    if (self.waiting or self.clock.stopped(now)) return;
    const due: c_int = @intCast(interval - std.math.clamp(now - self.last, 0, interval - 1));
    if (delay.* == 0 or due < delay.*) delay.* = due;
}

pub const Event = enum { input, retire };
pub fn notify(server: anytype, event: Event) void {
    const layer = server.*.workspace_smoke orelse return;
    if (layer.*.notify) |callback| callback(layer.*.context, event == .retire);
}

test "native taskbar raster smoke waits for presentation, idles and resumes without catch-up" {
    const expect = std.testing.expect;
    var d: Drift = .{};
    var delay: c_int = 0;
    d.step(0, 32, 1, &delay);
    d.step(100, 32, 1, &delay);
    try expect(d.phase == 0 and delay == 0 and d.presented());
    d.step(100, 32, 1, &delay);
    try expect(@abs(d.phase - 0.035) < 0.00001 and d.presented());
    d.step(116, 32, 1, &delay);
    try expect(delay == 16);
    delay = 0;
    d.step(11000, 32, 1, &delay);
    try expect(d.presented());
    const stopped = d.phase;
    d.step(20000, 32, 1, &delay);
    try expect(delay == 0 and stopped == d.phase and !d.waiting);
    try expect(d.input(30000));
    d.step(30000, 32, 1, &delay);
    try expect(delay == 32 and d.phase == stopped);
    delay = 0;
    d.step(30032, 32, 0, &delay);
    try expect(delay == 0 and d.phase == 0 and !d.presented());
}
