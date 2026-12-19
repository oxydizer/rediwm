//! Small, host-independent parts of the RediWM widget toolkit.
//! This package is experimental. Keep consumers pinned to a commit.
pub const Rect = @import("geometry.zig").Rect;
pub const Grid = @import("grid.zig").Grid;

pub const checkbox = @import("checkbox.zig");
pub const dialog_footer = @import("dialog_footer.zig");
pub const scrollbar = @import("scrollbar.zig");

pub const segmented = @import("segmented.zig");
pub const slider = @import("slider.zig");

test {
    _ = checkbox;
    _ = segmented;
    _ = slider;
    _ = dialog_footer;
    _ = scrollbar;
    _ = @import("grid.zig");
}
