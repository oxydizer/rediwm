//! Stable identity during a drag over a taskbar chip or a published tab.
//! The host supplies fresh hits and owns its one-shot timer and drag grab.
const std = @import("std");

pub const delay_ms: c_int = 600;
pub const Timer = enum { keep, arm, disarm };

pub const Hover = struct {
    window_id: ?u64 = null,
    tab_id: u64 = 0,

    pub fn motion(self: *Hover, window_id: ?u64, tab_id: u64) Timer {
        if (window_id == self.window_id and tab_id == self.tab_id) return .keep;
        self.* = .{ .window_id = window_id, .tab_id = tab_id };
        return if (window_id == null) .disarm else .arm;
    }

    /// Forget the owner immediately. As in Classic, the next motion
    /// reconciles the last tab ID, including a subsequent empty hit.
    pub fn detach(self: *Hover, window_id: u64) bool {
        if (self.window_id != window_id) return false;
        self.window_id = null;
        return true;
    }

    /// Expiry leaves the identity in place so continued motion on the
    /// same target does not start another wait.
    pub fn matches(self: Hover, window_id: u64, tab_id: u64) bool {
        return self.window_id == window_id and self.tab_id == tab_id;
    }
};

test "drag dwell tracks both owner and tab across expiry and detach" {
    var hover: Hover = .{};
    try std.testing.expect(hover.motion(1, 0) == .arm);
    try std.testing.expect(hover.matches(1, 0));
    try std.testing.expect(hover.motion(1, 0) == .keep);
    try std.testing.expect(hover.motion(1, 9) == .arm);
    try std.testing.expect(!hover.matches(1, 0));
    try std.testing.expect(hover.motion(2, 9) == .arm);
    try std.testing.expect(!hover.detach(1));
    try std.testing.expect(hover.matches(2, 9));
    try std.testing.expect(hover.detach(2));
    try std.testing.expect(!hover.matches(2, 9));
    try std.testing.expect(hover.motion(null, 0) == .disarm);
    try std.testing.expect(hover.motion(null, 0) == .keep);
}
