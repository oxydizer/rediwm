//! The tab that follows the pointer while it is dragged out of its window: a
//! small themed tile with its application's icon and the tab's title, on the
//! overlay above everything, so the drag reads as carrying the tab to another
//! strip (perhaps another application's) or out to a window of its own. It
//! exists only while `Drag.out` holds; no input ever reaches it.
const std = @import("std");
const sn = @import("node.zig");
const ui = @import("ui");
const Input = @import("Input.zig");
const Toplevel = @import("Toplevel.zig");
const PanelBuffer = @import("panel_buffer.zig").PanelBuffer;
const Self = @This();

const width = 200;
const height = 34;
node: ?*sn.Buffer = null,

fn ignoreInput(_: *sn.Buffer, _: *f64, _: *f64) callconv(.c) bool {
    return false;
}

/// Shows the ghost of `source`'s dragged tab under the pointer, making it
/// first if needed.
pub fn follow(self: *Self, input: *Input, source: *Toplevel) void {
    if (self.node == null) self.create(input, source);
    if (self.node) |node| node.node.setPosition(
        @intFromFloat(@floor(input.cursor.x - 24)),
        @intFromFloat(@floor(input.cursor.y - height / 2)),
    );
}

pub fn hide(self: *Self) void {
    if (self.node) |node| node.node.destroy();
    self.node = null;
}

fn create(self: *Self, input: *Input, source: *Toplevel) void {
    var storage: [@import("ui").tab_strip.max_tabs]@import("chrome_tabs.zig").Tab = undefined;
    const strip = source.tabStrip(&storage);
    const title = for (strip.tabs) |tab| {
        if (tab.id == source.tab_drag.id) break tab.title;
    } else "";
    const scale = if (source.render_scale > 0) source.render_scale else 1;
    // The icon of the window that owns the tab (in a tab group, perhaps not
    // `source`), from its app id like the strip's segment icons; at the
    // titlebar icon's size, so the lookup shares that cache entry.
    const owner = if (source.tabOwner(source.tab_drag.id)) |found| found.toplevel else source;
    const side = source.chromeMetrics().iconSize();
    const icon: ?ui.paint.Image = switch (input.server.iconLookup(owner.appId(), @import("geometry.zig").devicePixels(side, scale))) {
        .ready => |entry| .{ .pixels = entry.pixels, .width = entry.size, .height = entry.size },
        .pending, .missing => null,
    };
    const buffer = PanelBuffer.create(width, height, scale) catch return;
    defer buffer.base.drop();
    const pal = ui.theme.shellPalette();
    var renderer = ui.paint.Renderer.init(buffer.pixels, buffer.width, buffer.height, scale);
    renderer.palette = pal;
    var fill = pal.window_bg;
    fill[3] = 0.95;
    renderer.fillRect(0, 0, width, height, .{ .color = fill, .radius = 10, .border_width = 1.5, .border_color = pal.accent });
    const icon_side: f32 = @floatFromInt(side);
    const icon_y = (height - icon_side) / 2;
    if (icon) |image| renderer.drawImageCover(12, icon_y, icon_side, icon_side, 0, image) else renderer.drawIcon(12, icon_y, icon_side, icon_side, .{ .id = .generic, .color = pal.window_fg });
    const text_x = 12 + icon_side + 8;
    renderer.drawText(text_x, 0, width - text_x - 14, height, .{
        .content = title,
        .font_size = ui.theme.global.taskbar_title_size,
        .color = pal.window_fg,
    });
    const node = input.server.overlay_tree.createSceneBuffer(null) catch return;
    node.point_accepts_input = ignoreInput;
    node.setFilterMode(.bilinear);
    node.setBuffer(&buffer.base);
    node.setDestSize(width, height);
    node.node.raiseToTop();
    self.node = node;
}
