//! Show Desktop, for both sessions: when the taskbar's control peeks at the
//! wallpaper, and what a click, the key or IPC does.
//!
//! A peek only draws the windows away. A click hides them: each window that is
//! hidden keeps a mark of its own, apart from minimized, so its place, layout,
//! order and mode stay as they are. The mark goes with the window. One that
//! closes is forgotten, a new one is never hidden, and one that was minimized
//! before has no mark and stays minimized.
//!
//! Using a hidden window (its chip, Alt+Tab, a request to focus it) shows that
//! window and leaves the others. The next toggle then hides it again, so that
//! the one after it brings all of them back. Every workspace has its own state.
const std = @import("std");

pub const Toggle = enum { hide, show, nothing };

/// `shown` and `hidden`: whether the workspaces in view have a window that is
/// in sight, and one this has hidden.
pub fn toggle(shown: bool, hidden: bool) Toggle {
    return if (shown) .hide else if (hidden) .show else .nothing;
}

/// The pointer rests this long on the control before the windows go, as long
/// as on a chip before its preview.
pub const delay_ms: i64 = 400;

pub const Peek = struct {
    over: bool = false,
    /// A click, a key or a touch ended this visit; leave the control first.
    spent: bool = false,
    due: ?i64 = null,
    on: bool = false,

    /// `over`: the pointer is on the control and nothing speaks against a peek
    /// (a lock, a menu, a grab, a held button). True when `on` changed.
    pub fn update(self: *Peek, over: bool, now: i64) bool {
        const before = self.on;
        if (!over) {
            self.* = .{};
        } else if (!self.over) {
            self.* = .{ .over = true, .due = now +| delay_ms };
        } else if (!self.spent) if (self.due) |due| if (now >= due) {
            self.due = null;
            self.on = true;
        };
        return self.on != before;
    }

    /// Shows the windows now, until the pointer has left and come back.
    pub fn end(self: *Peek) bool {
        const before = self.on;
        self.* = .{ .over = self.over, .spent = self.over };
        return before;
    }

    /// How long until `update` has something to do.
    pub fn wait(self: Peek, now: i64) ?i64 {
        return @max(1, (self.due orelse return null) - now);
    }
};

test "a toggle hides what is in sight and otherwise brings back what it hid" {
    const t = std.testing;
    try t.expectEqual(Toggle.nothing, toggle(false, false));
    try t.expectEqual(Toggle.hide, toggle(true, false));
    try t.expectEqual(Toggle.show, toggle(false, true));
    // A window that came or was used in between goes too, not the others back.
    try t.expectEqual(Toggle.hide, toggle(true, true));
}

test "a peek waits, ends at once on leaving and does not return under a resting pointer" {
    const t = std.testing;
    var peek: Peek = .{};
    try t.expect(!peek.update(true, 1000));
    try t.expectEqual(@as(?i64, delay_ms), peek.wait(1000));
    try t.expect(!peek.update(true, 1000 + delay_ms - 1));
    try t.expect(peek.update(true, 1000 + delay_ms) and peek.on);
    try t.expectEqual(@as(?i64, null), peek.wait(1000 + delay_ms));
    try t.expect(peek.update(false, 1500) and !peek.on);

    _ = peek.update(true, 2000);
    try t.expect(peek.update(true, 2400) and peek.end() and !peek.on);
    try t.expect(!peek.update(true, 9000) and !peek.on);
    // Clicked before it was due: the same.
    _ = peek.update(false, 9001);
    _ = peek.update(true, 9002);
    try t.expect(!peek.end());
    try t.expect(!peek.update(true, 9999) and peek.wait(9999) == null);
    _ = peek.update(false, 10000);
    _ = peek.update(true, 10001);
    try t.expect(peek.update(true, 10401));
    // Off the control nothing is spent.
    _ = peek.update(false, 10402);
    try t.expect(!peek.end() and !peek.spent);
}
