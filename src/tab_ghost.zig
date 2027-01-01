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

const tile = ui.widgets.title_tabs_paint;
const width = tile.tile_width;
const height = tile.tile_height;
node: ?*sn.Buffer = null,

fn ignoreInput(_: *sn.Buffer, _: *f64, _: *f64) callconv(.c) bool {
    return false;
}

/// Shows the ghost of `source`'s dragged tab under the pointer, making it
/// first if needed.
pub fn follow(self: *Self, input: *Input, source: *Toplevel) void {
    if (self.node == null) self.create(input, source);
    const at = tile.tilePosition(input.cursor.x, input.cursor.y);
    if (self.node) |node| node.node.setPosition(at[0], at[1]);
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
    var renderer = ui.paint.Renderer.init(buffer.pixels, buffer.width, buffer.height, scale);
    tile.paintTile(&renderer, title, icon, @floatFromInt(side));
    const node = input.server.overlay_tree.createSceneBuffer(null) catch return;
    node.point_accepts_input = ignoreInput;
    node.setFilterMode(.bilinear);
    node.setBuffer(&buffer.base);
    node.setDestSize(width, height);
    node.node.raiseToTop();
    self.node = node;
}
