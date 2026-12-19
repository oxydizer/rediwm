//! Small, host-independent parts of the RediWM widget toolkit.
//! This package is experimental. Keep consumers pinned to a commit.
pub const Rect = @import("geometry.zig").Rect;
pub const SelectRows = @import("select.zig").SelectRows;
pub const Grid = @import("grid.zig").Grid;

pub const dialog_footer = @import("dialog_footer.zig");

test {
    _ = dialog_footer;
    _ = SelectRows;
    _ = @import("grid.zig");
}
