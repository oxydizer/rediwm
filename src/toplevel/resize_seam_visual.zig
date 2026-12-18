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
    backing_tree: ?*sn.Tree = null,
    backing: [4]?*sn.Rect = @splat(null),
};

fn createLayer(top: *Top) !*sn.Tree {
    const layer = try top.frame_tree.createSceneTree();
    errdefer layer.node.destroy();
    if (!projection.setTreeUnclipped(&layer.node, true) or !projection.setTreeInert(&layer.node, true))
        return error.OutOfMemory;
    return layer;
}

fn createRect(tree: *sn.Tree) !*sn.Rect {
    const transparent = col.Straight.fromRgba(.{ 0, 0, 0, 0 }).premultiply();
    return col.createRect(tree, 1, 1, transparent);
}

fn create(top: *Top, box: scroll.Box) !Line {
    const state = &top.resize_seam_visual;
    const tree = state.tree orelse blk: {
        const layer = try createLayer(top);
        state.tree = layer;
        break :blk layer;
    };
    return .{ .box = box, .base = try createRect(tree) };
}

pub fn hide(top: *Top) void {
    const state = &top.resize_seam_visual;
    if (state.tree) |tree| tree.node.setEnabled(false);
    if (state.backing_tree) |tree| tree.node.setEnabled(false);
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

pub fn seamColor() col.Premul {
    const tokens = theme.global;
    const fill = tokens.window_band_fill orelse tokens.window_fg;
    return blend(tokens.window_bg, fill, if (tokens.window_band_fill != null) fill[3] else 0.17);
}

fn syncBacking(top: *Top, strip: *const scroll.Strip, key: scroll.Key, frame: scroll.Box, color: col.Premul) void {
    const state = &top.resize_seam_visual;
    const chrome = @import("../chrome.zig");
    const radius = top.cornerRadius();
    // Preserve custom outlines; this backing is for round clips only.
    if (!chrome.shapes or radius <= 0 or strip.inner_gap > scroll.border_seam_width or
        top.shapePolygon(frame.width, frame.height) != null)
    {
        if (state.backing_tree) |tree| tree.node.setEnabled(false);
        return;
    }
    // Cover the antialiased edge as well as the transparent corner.
    const depth: i32 = @as(i32, @intFromFloat(@ceil(radius))) + 1;
    const boxes = seam.cornerBacking(strip, key, frame, depth);
    var lit = false;
    for (boxes, &state.backing) |maybe_box, *slot| {
        if (maybe_box) |box| {
            const tree = state.backing_tree orelse blk: {
                const layer = createLayer(top) catch continue;
                // Back each tile independently, behind its own clip and
                // rim so focus order cannot put paint on top of either.
                layer.node.lowerToBottom();
                state.backing_tree = layer;
                break :blk layer;
            };
            if (slot.* == null) slot.* = createRect(tree) catch continue;
            set(slot.*.?, box, color);
            lit = true;
        } else if (slot.*) |rect| {
            rect.node.setEnabled(false);
        }
    }
    if (state.backing_tree) |tree| tree.node.setEnabled(lit);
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
    const color = seamColor();
    syncBacking(top, strip, key, frame, color);
    for ([_]bool{ true, false }, &state.lines) |along, *slot| {
        if (seam.trailingLine(strip, key, along)) |world| {
            var box = world;
            box.x -= frame.x;
            box.y -= frame.y;
            if (slot.* == null) slot.* = create(top, box) catch continue;
            const line = &slot.*.?;
            line.box = box;
            set(line.base, line.box, color);
        } else if (slot.*) |line| {
            line.base.node.setEnabled(false);
        }
    }
    if (state.tree) |tree| tree.node.setEnabled(true);
}
