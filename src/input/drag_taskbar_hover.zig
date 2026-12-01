//! A drag resting on a taskbar chip scrolls the strip to that window.
//!
//! On a scrolling workspace the window you want to drop on is often off
//! screen, a few columns away from the one the drag started in. Its taskbar
//! chip is always in reach, so the user drags onto the chip and waits: after
//! `delay_ms` the strip's view moves to show the window's column, as a click on
//! the chip would, and the drag carries on up into the window.
//!
//! Only the view moves. Keyboard focus belongs to the drag while it lasts
//! (wlroots' drag grab swallows keyboard enters), so focusing the window here
//! would mark it active without giving it the keyboard. Nothing that ends the
//! drag is done either: a window on another workspace, which would need a
//! workspace switch (`workspaces.switchTo` cancels gestures, the drag among
//! them), or a minimized or tab-hidden one, is left alone.
//!
//! The chip under the drag lights up as under any pointer (`motion.zig`), so it
//! is clear which window will come into view.
const wl = @import("wayland").server.wl;
const Input = @import("../Input.zig");
const Toplevel = @import("../Toplevel.zig");
const scene_data = @import("../scene_data.zig");
const scroll_tiling = @import("../scroll_tiling.zig");
const workspaces = @import("../workspaces.zig");

const Self = @This();

/// How long the drag rests on a chip before the strip moves: long enough that
/// a drag sweeping along the taskbar moves nothing, the same as tab hover.
pub const delay_ms: c_int = 600;

input: *Input,
/// The window whose chip the drag rests on, kept by id and looked up again so
/// a window that goes away mid-drag leaves nothing dangling.
window_id: ?u64 = null,
timer: ?*wl.EventSource = null,

pub fn init(self: *Self, input: *Input) void {
    self.* = .{ .input = input };
}

pub fn deinit(self: *Self) void {
    if (self.timer) |timer| timer.remove();
    self.timer = null;
    self.window_id = null;
}

/// The pointer moved: (re)start the wait when a drag reaches a chip, stop it
/// when it leaves (or the drag has ended).
pub fn motion(self: *Self) void {
    const window_id = if (self.chipUnderDrag()) |toplevel| toplevel.id else null;
    if (window_id == self.window_id) return;
    self.window_id = window_id;
    if (window_id == null) return self.disarm();
    self.arm();
}

/// A window is going away; forget it if the drag rests on its chip.
pub fn detach(self: *Self, toplevel: *Toplevel) void {
    if (self.window_id != toplevel.id) return;
    self.window_id = null;
    self.disarm();
}

/// The window of the taskbar chip under a pointer drag, when the strip can
/// be scrolled to it without ending the drag.
fn chipUnderDrag(self: *Self) ?*Toplevel {
    const input = self.input;
    const drag = input.seat.drag orelse return null;
    if (drag.grab_type != .keyboard_pointer) return null;
    const res = switch (scene_data.hitTest(input.server, input.cursor.x, input.cursor.y)) {
        .taskbar => |bar| bar,
        else => return null,
    };
    const toplevel = switch (res.bar.hitTest(res.sx, res.sy)) {
        .chip => |toplevel| toplevel,
        else => return null,
    };
    if (!toplevel.in_world or toplevel.closing or toplevel.minimized or toplevel.tab_hidden) return null;
    if (!scroll_tiling.scrolling(input.server, toplevel.workspace_id)) return null;
    if (!workspaces.visible(toplevel)) return null;
    return toplevel;
}

fn arm(self: *Self) void {
    if (self.timer == null) {
        self.timer = self.input.server.wl_server.getEventLoop().addTimer(*Self, expired, self) catch return;
    }
    self.timer.?.timerUpdate(delay_ms) catch {};
}

fn disarm(self: *Self) void {
    if (self.timer) |timer| timer.timerUpdate(0) catch {};
}

fn expired(self: *Self) c_int {
    // Still a drag, still on the same chip: bring its column into view.
    // Anything else means the pointer moved on and `motion` already disarmed
    // or re-armed.
    const toplevel = self.chipUnderDrag() orelse return 0;
    if (toplevel.id != self.window_id) return 0;
    scroll_tiling.reveal(toplevel);
    self.input.server.scheduleFrames();
    return 0;
}
