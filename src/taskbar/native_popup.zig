//! Where Clint's taskbar panels open: Classic's placement
//! (`popup_geometry.zig`) in the space the taskbar leaves free.
const Box = @import("native.zig").Box;
const Position = @import("config").types.TaskbarPosition;
const geometry = @import("../popup_geometry.zig");

/// Between a panel and the taskbar or the edge of the display.
pub const gap = 12;

/// How Classic centers a panel on its button. They differ by a pixel when
/// one of the two widths is odd.
pub const Centering = enum {
    /// By half the difference of the widths (Wi-Fi, transfers).
    difference,
    /// By half of each width (battery).
    halves,
};

/// A `width` by `height` panel for the button at `anchor`, inward of the
/// taskbar at `position`. `work` is the display without the taskbar.
pub fn place(work: Box, anchor: Box, position: Position, width: i32, height: i32, centering: Centering) Box {
    if (geometry.sideTaskbarPopup(work, position, anchor.y + @divTrunc(anchor.height, 2), width, height, gap)) |box| return box;
    const x = switch (centering) {
        .difference => geometry.centeredLeft(anchor.x, anchor.width, width, work.x, work.width, gap),
        .halves => geometry.centeredLeft(anchor.x + @divTrunc(anchor.width, 2) - @divTrunc(width, 2), width, width, work.x, work.width, gap),
    };
    return .{ .x = x, .y = geometry.taskbarPopupY(work, position, height, gap), .width = width, .height = height };
}
