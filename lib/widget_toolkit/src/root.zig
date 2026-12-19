//! Small, host-independent parts of the RediWM widget toolkit.
//! This package is experimental. Keep consumers pinned to a commit.
pub const Rect = @import("geometry.zig").Rect;
pub const Grid = @import("grid.zig").Grid;

pub const dialog_footer = @import("dialog_footer.zig");

pub const DialogPlacement = @import("dialog_placement.zig").DialogPlacement;

test "embedded dialog placement" {
    _ = DialogPlacement;
}

test {
    _ = dialog_footer;
    _ = @import("grid.zig");
}
