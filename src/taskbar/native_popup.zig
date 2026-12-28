//! Where Clint's taskbar panels open: Classic's placement
//! (`popup_geometry.zig`) in the space the taskbar leaves free.
const Box = @import("native.zig").Box;
const Position = @import("config").types.TaskbarPosition;
const geometry = @import("../popup_geometry.zig");
const background = @import("../popup_background.zig");
const Renderer = @import("ui").paint.Renderer;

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

/// The tail that points at a panel's button. It is part of the panel's
/// height; a taskbar on the left or right has none.
pub const Tail = struct {
    height: f32 = 0,
    tip: f32 = 0,
    top: bool = false,

    pub fn on(position: Position, height: f32) Tail {
        return .{ .height = if (position.vertical()) 0 else height, .top = position == .top };
    }

    /// Aims at the button once the panel is placed.
    pub fn aim(self: *Tail, anchor: Box, panel: Box, factor: f32, width: f32) void {
        self.tip = geometry.panelTip(anchor.x, anchor.width, panel.x, factor, width);
    }

    pub fn paint(self: Tail, renderer: *Renderer, width: f32, height: f32) void {
        background.paint(renderer, width, height, self.height, self.tip, self.top);
    }
};
