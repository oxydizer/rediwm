//! Small, host-independent parts of the RediWM widget toolkit.
//! This package is experimental. Keep consumers pinned to a commit.
pub const Rect = @import("geometry.zig").Rect;
pub const Grid = @import("grid.zig").Grid;

pub const field = @import("field.zig");
pub const dialog_footer = @import("dialog_footer.zig");

test {
    _ = field;
    _ = dialog_footer;
    _ = @import("grid.zig");
}
