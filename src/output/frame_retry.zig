//! Damage is retained on failure and wlroots can immediately dispatch a new
//! frame, even from inside the same idle dispatch. Pace each output separately.
const std = @import("std");
const wl = @import("wayland").server.wl;
const Output = @import("../Output.zig");
const clock = @import("platform").clock;
const log = std.log.scoped(.output);

const Retry = @This();
const first_delay_ms = 16;
const last_delay_ms = 2048;
const cooldown_ms = 5000;

timer: ?*wl.EventSource = null,
drain: ?*wl.EventSource = null,
delay_ms: c_int = 0,
resume_ms: i64 = 0,

pub fn paused(self: *Retry, output: *Output) bool {
    if (self.timer != null or self.drain != null) return true;
    if (self.resume_ms == 0) return false;
    const remaining = self.resume_ms - clock.monotonicMs();
    if (remaining <= 0) return false;
    // Fresh damage during cooldown must get one chance after the deadline.
    self.arm(output, @intCast(remaining));
    return true;
}

pub fn reset(self: *Retry) void {
    if (self.timer) |timer| timer.remove();
    if (self.drain) |idle| idle.remove();
    self.* = .{};
}

pub fn failed(self: *Retry, output: *Output) void {
    if (self.delay_ms == 0)
        log.err("scene commit failed for {s}, backing off", .{output.wlr_output.name});
    if (self.delay_ms == last_delay_ms) {
        if (self.resume_ms == 0)
            log.err("output {s} exhausted frame retries, waiting for new damage", .{output.wlr_output.name});
        self.cooldown();
        // The failed pass already queued a frame while retaining its damage.
        // Drain that idle callback before accepting another request.
        self.drain = output.server.wl_server.getEventLoop().addIdle(*Retry, drained, self) catch null;
        return;
    }
    self.delay_ms = @max(first_delay_ms, self.delay_ms * 2);
    self.arm(output, self.delay_ms);
}

fn drained(self: *Retry) void {
    self.drain = null;
}

fn arm(self: *Retry, output: *Output, delay_ms: c_int) void {
    const timer = output.server.wl_server.getEventLoop().addTimer(*Output, wake, output) catch return self.cooldown();
    timer.timerUpdate(delay_ms) catch {
        timer.remove();
        return self.cooldown();
    };
    self.timer = timer;
}

fn cooldown(self: *Retry) void {
    self.resume_ms = clock.monotonicMs() + cooldown_ms;
}

fn wake(output: *Output) c_int {
    const self = &output.frame_retry;
    self.timer.?.remove();
    self.timer = null;
    if (output.isAvailable() and !output.power_off and !output.server.shutting_down)
        output.wlr_output.scheduleFrame();
    return 0;
}
