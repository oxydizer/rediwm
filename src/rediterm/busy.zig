//! The caret's fill sweep while a command runs and nothing asks for input.
//! Busy means a job other than the shell is in the foreground, the terminal
//! is still in echoing line mode (full-screen programs, REPLs, ssh and
//! password prompts are not), and the cursor starts a line or output is
//! fresh: a quiet cursor after some text is a question waiting for an answer.
const std = @import("std");
const ui = @import("ui");
const App = @import("app.zig").App;
const paint = @import("../files/terminal/paint.zig");
const tc = @import("../files/terminal/model.zig").c;
const nowMs = ui.key_repeat.nowMs;

/// 15 frames a second, and one pour-and-drain of the cell.
const frame_ms = 66;
const frames = 18;
/// Typing keeps the ordinary caret this long; Enter does too, so quick
/// commands never flash.
const input_hold_ms = 700;
/// Output this fresh keeps a cursor in the middle of a line busy.
const output_fresh_ms = 600;
/// Output schedules at most one look at the job in this time.
const settle_ms = 100;

pub const State = struct {
    /// Progress through the sweep (0..1); null shows the ordinary caret.
    phase: ?f32 = null,
    /// The next look at the foreground job. None while idle.
    deadline: ?i64 = null,
    input_at: i64 = 0,
    output_at: i64 = 0,
    /// Whether the last frame had a focused, visible cursor.
    showing: bool = false,

    fn schedule(self: *State, at: i64) void {
        self.deadline = @min(self.deadline orelse at, at);
    }
};

/// The selected tab's PTY had output.
pub fn output(self: *App, now: i64) void {
    self.busy.output_at = now;
    self.busy.schedule(now + settle_ms);
}

/// Something was sent to the program.
pub fn input(self: *App) void {
    const now = nowMs();
    self.busy.input_at = now;
    self.busy.deadline = now + input_hold_ms;
    set(self, null);
}

/// Look again now: the tab, focus, view or preference changed.
pub fn wake(self: *App) void {
    self.busy.schedule(nowMs());
}

/// Called for each frame, which focus, scrolling and cursor visibility ask for.
pub fn framed(self: *App, session: *tc.FT) void {
    const showing = self.focused and !self.suspended and paint.Cursor.get(session) != null;
    if (showing == self.busy.showing) return;
    self.busy.showing = showing;
    wake(self);
}

pub fn step(self: *App, now: i64) void {
    const due = self.busy.deadline orelse return;
    if (now < due) return;
    self.busy.deadline = null;
    set(self, look(self, now));
}

fn set(self: *App, phase: ?f32) void {
    if (self.busy.phase == phase) return;
    self.busy.phase = phase;
    self.dirty = true;
}

fn look(self: *App, now: i64) ?f32 {
    if (!self.busy_preference.on or !self.focused or self.suspended) return null;
    if (!ui.anim.enabled() or ui.anim.reducedMotion()) return null;
    const tab = self.current() orelse return null;
    const session = tab.session orelse return null;
    const group = tc.ft_foreground_group(session);
    if (group == 0 or group == tc.ft_leader_pid(session)) return null;
    if (now - self.busy.input_at < input_hold_ms) {
        self.busy.schedule(self.busy.input_at + input_hold_ms);
        return null;
    }
    if (tc.ft_alternate(session) or !tc.ft_line_input(session)) return null;
    const cursor = paint.Cursor.get(session) orelse return null;
    if (cursor.col != 0 and now - self.busy.output_at >= output_fresh_ms) return null;
    self.busy.schedule(now + frame_ms - @mod(now, frame_ms));
    const frame: f32 = @floatFromInt(@mod(@divFloor(now, frame_ms), frames));
    return frame / frames;
}
