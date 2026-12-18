//! Paint the shared gutter as chrome, not as a sliver of wallpaper.
//! The in-frame rim and the resize hit area still take their own input.
const Top = @import("../Toplevel.zig");
const sn = @import("../node.zig");
const scrolling = @import("../scroll_tiling.zig");
const scroll = @import("../scroll_layout.zig");
const seam = @import("../scroll_resize_seam.zig");
const col = @import("../color.zig");
const projection = @import("../projection.zig");
const theme = @import("ui").theme;

const Line = struct {
    box: scroll.Box,
    base: *sn.Rect,
};

pub const State = struct {
    tree: ?*sn.Tree = null,
    lines: [2]?Line = @splat(null),
};

fn create(top: *Top, box: scroll.Box) !Line {
    const state = &top.resize_seam_visual;
    const tree = state.tree orelse blk: {
        const layer = try top.frame_tree.createSceneTree();
        errdefer layer.node.destroy();
        if (!projection.setTreeUnclipped(&layer.node, true) or !projection.setTreeInert(&layer.node, true))
            return error.OutOfMemory;
        state.tree = layer;
        break :blk layer;
    };
    const transparent = col.Straight.fromRgba(.{ 0, 0, 0, 0 }).premultiply();
    const base = try col.createRect(tree, 1, 1, transparent);
    return .{ .box = box, .base = base };
}

pub fn hide(top: *Top) void {
    if (top.resize_seam_visual.tree) |tree| tree.node.setEnabled(false);
}

fn blend(base: [4]f32, over: [4]f32, amount: f32) col.Premul {
    const mix = @max(0, @min(1, amount));
    return col.Straight.fromRgba(.{
        base[0] + (over[0] - base[0]) * mix,
        base[1] + (over[1] - base[1]) * mix,
        base[2] + (over[2] - base[2]) * mix,
        1, // The gutter at zero gap must not show the wallpaper.
    }).premultiply();
}

fn set(rect: *sn.Rect, box: scroll.Box, color: col.Premul) void {
    rect.node.setPosition(box.x, box.y);
    rect.setSize(box.width, box.height);
    col.setRect(rect, color);
    rect.node.setEnabled(true);
}

fn paint(line: *Line) void {
    const tokens = theme.global;
    const fill = tokens.window_band_fill orelse tokens.window_fg;
    set(line.base, line.box, blend(tokens.window_bg, fill, if (tokens.window_band_fill != null) fill[3] else 0.17));
}

pub fn sync(top: *Top) void {
    if (top.auto_target == null or !scrolling.isMember(top) or top.maximized or top.fullscreen or
        !top.hasServerDecorations() or @import("../chrome.zig").controlBand() == 0)
    {
        hide(top);
        return;
    }
    const strip = &top.server.world.workspaces.tiler.strips[top.workspace_id - 1];
    const key = @import("../auto_tiling.zig").key(top);
    const frame = strip.rectangle(key) orelse return hide(top);
    if (top.chrome_width != frame.width or top.chrome_height != frame.height) return hide(top);

    const state = &top.resize_seam_visual;
    for ([_]bool{ true, false }, &state.lines) |along, *slot| {
        if (seam.trailingLine(strip, key, along)) |world| {
            var box = world;
            box.x -= frame.x;
            box.y -= frame.y;
            if (slot.* == null) slot.* = create(top, box) catch continue;
            const line = &slot.*.?;
            line.box = box;
            paint(line);
        } else if (slot.*) |line| {
            line.base.node.setEnabled(false);
        }
    }
    if (state.tree) |tree| tree.node.setEnabled(true);
}
