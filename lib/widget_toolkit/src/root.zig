//! Small, host-independent parts of the RediWM widget toolkit.
//! This package is experimental. Keep consumers pinned to a commit.
pub const Rect = @import("geometry.zig").Rect;
pub const ScrollViewport = @import("scroll_viewport.zig").ScrollViewport;
pub const Grid = @import("grid.zig").Grid;

pub const dialog_footer = @import("dialog_footer.zig");

test {
    _ = ScrollViewport;
    _ = dialog_footer;
    _ = @import("grid.zig");
}
