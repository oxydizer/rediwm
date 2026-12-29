//! Continuous inner frame ring. Four disjoint strips keep its raster storage
//! proportional to the perimeter; no full-window buffer or idle repainting.
const std = @import("std");
const Toplevel = @import("../Toplevel.zig");
const sn = @import("../node.zig");
const chrome = @import("../chrome.zig");
const PanelBuffer = @import("../panel_buffer.zig").PanelBuffer;
const ui = @import("ui");

const Memo = ui.chrome_frame.InnerMemo;

pub const State = struct {
    nodes: [4]?*sn.Buffer = @splat(null),
    memo: ?Memo = null,
};

pub fn syncInnerBorder(toplevel: *Toplevel) !void {
    const state = &toplevel.inner_border;
    const color = ui.theme.global.window_inner_border;
    if (!chrome.shapes or !toplevel.hasServerDecorations() or chrome.innerBorder() == 0 or color[3] <= 0) {
        for (state.nodes) |node| if (node) |item| item.node.setEnabled(false);
        state.memo = null;
        return;
    }
    const memo: Memo = .{
        .width = toplevel.chrome_width,
        .height = toplevel.chrome_height,
        .scale = toplevel.render_scale,
        .radius = toplevel.cornerRadius(),
        .shape = toplevel.shapeKey(),
        .maximized = toplevel.isMaximized(),
        .outer = chrome.outerBorder(),
        .inner = chrome.innerBorder(),
        .color = color,
    };
    const repaint = if (state.memo) |previous| !std.meta.eql(previous, memo) else true;
    if (repaint) {
        const polygon = toplevel.shapePolygon(memo.width, memo.height);
        const boxes = ui.chrome_frame.innerStrips(memo, polygon);
        for (&state.nodes, boxes) |*slot, box| {
            if (box.w <= 0 or box.h <= 0) {
                if (slot.*) |node| node.node.setEnabled(false);
                continue;
            }
            if (slot.* == null) {
                const node = try toplevel.frame_tree.createSceneBuffer(null);
                node.point_accepts_input = struct {
                    fn accepts(_: *sn.Buffer, _: *f64, _: *f64) callconv(.c) bool {
                        return false;
                    }
                }.accepts;
                node.setFilterMode(.bilinear);
                // Even when enabled after the accents, the continuous band
                // belongs below their yellow ink and above the client's edge.
                node.node.placeAbove(&toplevel.content_tree.node);
                slot.* = node;
            }
            const node = slot.*.?;
            const buffer = try PanelBuffer.createUnpooled(box.w, box.h, memo.scale);
            defer buffer.base.drop();
            ui.chrome_frame.paintInner(buffer.pixels, buffer.width, buffer.height, memo, polygon, box);
            node.setBuffer(&buffer.base);
            node.setDestSize(box.w, box.h);
            node.node.setPosition(box.x, box.y);
            node.node.setEnabled(true);
        }
        state.memo = memo;
    }
    for (state.nodes) |node| if (node) |item| item.setOpacity(toplevel.shape_opacity);
}
