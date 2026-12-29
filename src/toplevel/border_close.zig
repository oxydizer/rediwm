//! The one button in Border mode. Keep it clear of the rim hit zones, without
//! changing frame extents. When RediWM only adds the rim, the existing
//! client header retains ownership of its window buttons.
const std = @import("std");
const Toplevel = @import("../Toplevel.zig");
const chrome = @import("../chrome.zig");
const sn = @import("../node.zig");
const ui = @import("ui");
const paint = @import("../chrome_paint.zig");
const PanelBuffer = @import("../panel_buffer.zig").PanelBuffer;

pub const State = struct {
    node: ?*sn.Buffer = null,
    bounds: ?chrome.Rect = null,
    raster: ?paint.Controls = null,
};

pub fn sync(top: *Toplevel, now_ms: i64) !void {
    const state = &top.border_close;
    const bounds = layout(top) orelse {
        state.bounds = null;
        if (state.node) |node| node.node.setEnabled(false);
        return;
    };

    const button: chrome.Rect = .{ .x = 0, .y = 0, .w = bounds.w, .h = bounds.h };
    const raster = paint.Controls.init(button, button, button, chrome.controlSlot(.close), top.chip_alpha.value(now_ms), std.math.sqrt1_2, top.render_scale, top.chromeMetrics().contentScale(), false);
    const node = state.node orelse blk: {
        const node = try top.frame_tree.createSceneBuffer(null);
        node.node.setEnabled(false);
        node.point_accepts_input = Toplevel.chromeAcceptsInput;
        @import("../scene_data.zig").SceneData.attach(&top.chrome_data, &node.node);
        node.setFilterMode(.bilinear);
        node.setOpacity(top.titlebar_buffer.opacity);
        state.node = node;
        break :blk node;
    };
    if (state.raster == null or !std.meta.eql(state.raster.?, raster)) {
        const buffer = try PanelBuffer.createUnpooled(bounds.w, bounds.h, raster.scale);
        defer buffer.base.drop();
        ui.chrome_frame.paintCloseButton(buffer.pixels, buffer.width, &raster);
        node.setBuffer(&buffer.base);
        node.setDestSize(bounds.w, bounds.h);
        state.raster = raster;
    }
    node.node.setPosition(bounds.x, bounds.y);
    node.node.raiseToTop();
    state.bounds = bounds;
    node.node.setEnabled(true);
}

fn layout(top: *Toplevel) ?chrome.Rect {
    if (!chrome.border_controls or !top.hasServerDecorations() or top.rail.parked) return null;
    if (@import("chrome_metrics.zig").borderOnlyChrome(top)) return null;
    return ui.chrome_frame.closeLayout(.{
        .width = top.chrome_width,
        .height = top.chrome_height,
        .border = chrome.frameBorder(),
        .outer_border = chrome.outerBorder(),
        .metrics = top.chromeMetrics(),
        .header = top.titlebarHeight(),
        .vertical = top.verticalChrome(),
        .top_tabs = top.hasTabStrip() and !top.sideTabs(),
        .hover_header = top.rail.visibility == .on_hover,
        .has_rail = top.hasRail(),
        .rail = top.railLayout(),
        .polygon = top.shapePolygon(top.chrome_width, top.chrome_height),
    });
}
