//! Paint the shared gutter as chrome, not as a sliver of wallpaper, for as long
//! as both edges beside it are straight. Beside their curves the wallpaper shows.
//! The in-frame rim and the resize hit area still take their own input.
const Top = @import("../Toplevel.zig");
const sn = @import("../node.zig");
const scrolling = @import("../scroll_tiling.zig");
const scroll = @import("../scroll_layout.zig");
const seam = @import("../scroll_resize_seam.zig");
const col = @import("../color.zig");
const projection = @import("../projection.zig");
const chrome = @import("../chrome.zig");
const theme = @import("ui").theme;

pub const State = struct {
    /// Its rects are the lines, kept for reuse.
    tree: ?*sn.Tree = null,
};

/// Whether a tile can share an edge now. The strip learns of a change only
/// with its next pass; the window itself knows at once.
pub fn tradesSpace(top: *const Top) bool {
    return top.auto_target != null and !top.minimized and !top.maximized and !top.fullscreen;
}

/// How the tiles of one workspace are cut, at the size they are placed with.
/// A tile that shares no edge now has no straight side either.
pub const Shapes = struct {
    server: *@import("../Server.zig"),
    workspace: u8,

    pub fn edge(self: Shapes, key: scroll.Key, box: scroll.Box, side: seam.Side) ?seam.Span {
        const top = scrolling.windowFor(self.server, self.workspace, key) orelse return null;
        if (!tradesSpace(top)) return null;
        // Only frames of ours are cut, and only by a renderer that can.
        const cut = top.hasServerDecorations() and chrome.shapes;
        return seam.straightEdge(box.width, box.height, if (cut) top.cornerRadiusFor(box.width, box.height) else 0, if (cut) top.shapePolygon(box.width, box.height) else null, side);
    }
};

fn createLayer(top: *Top) !*sn.Tree {
    const layer = try top.frame_tree.createSceneTree();
    errdefer layer.node.destroy();
    if (!projection.setTreeUnclipped(&layer.node, true) or !projection.setTreeInert(&layer.node, true))
        return error.OutOfMemory;
    return layer;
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

pub fn seamColor() col.Premul {
    const tokens = theme.global;
    const fill = tokens.window_band_fill orelse tokens.window_fg;
    return blend(tokens.window_bg, fill, if (tokens.window_band_fill != null) fill[3] else 0.17);
}

pub fn sync(top: *Top) void {
    if (top.auto_target == null or !scrolling.isMember(top) or top.maximized or top.fullscreen or
        !top.hasServerDecorations() or chrome.controlBand() == 0)
    {
        hide(top);
        return;
    }
    const strip = &top.server.world.workspaces.tiler.strips[top.workspace_id - 1];
    const key = @import("../auto_tiling.zig").key(top);
    const frame = strip.rectangle(key) orelse return hide(top);
    if (top.chrome_width != frame.width or top.chrome_height != frame.height) return hide(top);

    const color = seamColor();
    const state = &top.resize_seam_visual;
    var rects = if (state.tree) |tree| tree.children.iterator(.forward) else null;
    var spare = if (rects) |*all| all.next() else null;
    for ([_]bool{ true, false }) |along| {
        var lines = seam.trailingLines(strip, Shapes{ .server = top.server, .workspace = top.workspace_id }, key, along);
        while (lines.next()) |box| {
            const rect = if (spare) |node| reused: {
                spare = rects.?.next();
                break :reused sn.Rect.fromNode(node);
            } else made: {
                const tree = state.tree orelse layer: {
                    state.tree = createLayer(top) catch return;
                    break :layer state.tree.?;
                };
                break :made col.createRect(tree, 1, 1, color) catch continue;
            };
            rect.node.setPosition(box.x - frame.x, box.y - frame.y);
            rect.setSize(box.width, box.height);
            col.setRect(rect, color);
            rect.node.setEnabled(true);
        }
    }
    while (spare) |node| : (spare = rects.?.next()) node.setEnabled(false);
    if (state.tree) |tree| tree.node.setEnabled(true);
}
