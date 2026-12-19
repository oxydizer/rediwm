//! Small, host-independent parts of the RediWM widget toolkit.
//! This package is experimental. Keep consumers pinned to a commit.
pub const Rect = @import("geometry.zig").Rect;
pub const Grid = @import("grid.zig").Grid;

pub const dialog_footer = @import("dialog_footer.zig");

pub const KeyRepeat = @import("key_repeat.zig").KeyRepeat;

test {
    _ = KeyRepeat;
    _ = dialog_footer;
    _ = @import("grid.zig");
}
