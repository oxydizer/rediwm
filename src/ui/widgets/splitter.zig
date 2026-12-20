//! RediWM theme colors for the shared pane divider.
const theme = @import("../theme.zig");
const toolkit = @import("widget_toolkit");

pub const Rect = toolkit.Rect;
pub const Geometry = toolkit.splitter.Geometry;
pub const Drag = toolkit.splitter.Drag;

pub fn color(engaged: bool) [4]f32 {
    return if (engaged) theme.shellPalette().accent else theme.global.app_item_border;
}
