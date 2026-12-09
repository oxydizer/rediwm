//! The titlebar's tab strip: the shared toolkit strip, painted into the chrome.
const ui = @import("ui").paint;
const icon_service = @import("icon_service.zig");
const chrome = @import("chrome.zig");

const title_tabs = @import("ui").widgets.title_tabs;
// The model, geometry, hit testing and hashing live in the shared toolkit
// with its painter (`ui/widgets/title_tabs*.zig`); apps draw the same strip.
pub const Tab = title_tabs.Tab;
pub const Progress = @import("ui").widgets.progress_ring.Progress;
pub const Strip = title_tabs.Strip;
pub const Hit = title_tabs.Hit;
pub const key = title_tabs.key;
pub const Geometry = title_tabs.Geometry;
pub const geometry = title_tabs.geometry;
pub const hit = title_tabs.hit;
pub const hash = title_tabs.hash;
pub const layoutHash = title_tabs.layoutHash;

/// The shared strip painter (`ui/widgets/title_tabs_paint.zig`) over the
/// titlebar's retained pixels; `clip` limits it to the damaged part.
pub fn paint(pixels: []u32, width: i32, height: i32, logical_width: i32, density: f32, scale: f32, strip: Strip, icon: ?icon_service.Entry, clip: ?chrome.Rect) void {
    var renderer = ui.Renderer.init(pixels, width, height, scale);
    if (clip) |area| renderer.damage_clip = .{ .x = @floatFromInt(area.x), .y = @floatFromInt(area.y), .w = @floatFromInt(area.w), .h = @floatFromInt(area.h) };
    title_tabs.paint(&renderer, logical_width, density, strip, .{
        .image = if (icon) |image| .{ .pixels = image.pixels, .width = image.size, .height = image.size } else null,
    });
}
