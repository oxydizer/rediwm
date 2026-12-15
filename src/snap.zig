// Drag-to-edge snapping and half/quarter-screen tiles: which zone the pointer
// is in, the frame rectangle each tile occupies, keyboard layout steps, and
// the translucent preview shown while a window is dragged.
//
// All rectangles are layout-space frames (titlebar and borders included);
// Toplevel.setTiledOn converts them to world-space client geometry.
const std = @import("std");
const wlr = @import("wlroots");
const sn = @import("node.zig");
const col = @import("color.zig");
const theme = @import("ui").theme;

pub const Tile = enum { left, right, top_left, top_right, bottom_left, bottom_right };

/// What releasing a dragged window at the pointer does.
pub const Target = union(enum) {
    maximize,
    tile: Tile,
};

/// Compositor-owned window placement, as undo records it.
pub const Layout = union(enum) {
    floating,
    maximized,
    tiled: Tile,
    automatic,

    pub fn eql(first: Layout, second: Layout) bool {
        return std.meta.eql(first, second);
    }
};

/// Output edges the pointer can't cross into another output.
pub const OpenEdges = struct {
    left: bool = true,
    right: bool = true,
    top: bool = true,
    bottom: bool = true,
};

/// The pointer snaps within this many layout px of an open output edge.
pub const edge_px = 2;
/// A maximized or tiled window stays put until a drag travels this far.
pub const unsnap_px = 12;
/// A press on a control band segment is a click until the pointer travels
/// this far (layout px); then it moves the window.
pub const click_slop_px = 5;
/// Two titlebar presses this close in time and space are a double-click.
pub const double_click_ms = 400;
pub const double_click_px = 6;

/// Length along an edge, from each output corner, that selects a quarter.
pub fn cornerLength(output: wlr.Box) i32 {
    return std.math.clamp(@divTrunc(@min(output.width, output.height), 6), 16, 96);
}

/// The snap zone under layout point (x, y) on `output`, or null away from
/// the open edges. Left/right edges tile halves, the top edge maximizes, and
/// the ends of each edge select quarters (the bottom edge only has those:
/// the taskbar sits along it).
pub fn targetAt(x: f64, y: f64, output: wlr.Box, usable: wlr.Box, open: OpenEdges) ?Target {
    if (output.width <= 0 or output.height <= 0) return null;
    const ox: f64 = @floatFromInt(output.x);
    const oy: f64 = @floatFromInt(output.y);
    const ow: f64 = @floatFromInt(output.width);
    const oh: f64 = @floatFromInt(output.height);
    const edge: f64 = edge_px;
    const corner: f64 = @floatFromInt(cornerLength(output));
    const usable_top: f64 = @floatFromInt(usable.y);
    const usable_bottom: f64 = @floatFromInt(usable.y + usable.height);

    const at_left = open.left and x < ox + edge;
    const at_right = open.right and x >= ox + ow - edge;
    if (at_left or at_right) {
        if (y < usable_top + corner) return .{ .tile = if (at_left) .top_left else .top_right };
        if (y >= usable_bottom - corner) return .{ .tile = if (at_left) .bottom_left else .bottom_right };
        return .{ .tile = if (at_left) .left else .right };
    }
    const near_left = x < ox + corner;
    const near_right = x >= ox + ow - corner;
    if (open.top and y < oy + edge) {
        if (near_left) return .{ .tile = .top_left };
        if (near_right) return .{ .tile = .top_right };
        return .maximize;
    }
    if (open.bottom and y >= oy + oh - edge) {
        if (near_left) return .{ .tile = .bottom_left };
        if (near_right) return .{ .tile = .bottom_right };
    }
    return null;
}

/// The frame rectangle of `tile` inside `usable`, with `gap` px around and
/// between tiles. Adjacent tiles share the split exactly, whatever the parity.
pub fn tileRect(usable: wlr.Box, tile: Tile, gap: u32) wlr.Box {
    const limit = @divTrunc(@max(0, @min(usable.width, usable.height) - 2), 3);
    const spacing: i32 = @min(@as(i32, @intCast(@min(gap, std.math.maxInt(i32)))), limit);
    const inner_w = usable.width - 3 * spacing;
    const inner_h = usable.height - 3 * spacing;
    const left_w = @divTrunc(inner_w, 2);
    const top_h = @divTrunc(inner_h, 2);

    const left_x = usable.x + spacing;
    const right_x = left_x + left_w + spacing;
    const top_y = usable.y + spacing;
    const bottom_y = top_y + top_h + spacing;
    const full_h = usable.height - 2 * spacing;
    const right_w = inner_w - left_w;
    const bottom_h = inner_h - top_h;

    return switch (tile) {
        .left => .{ .x = left_x, .y = top_y, .width = left_w, .height = full_h },
        .right => .{ .x = right_x, .y = top_y, .width = right_w, .height = full_h },
        .top_left => .{ .x = left_x, .y = top_y, .width = left_w, .height = top_h },
        .top_right => .{ .x = right_x, .y = top_y, .width = right_w, .height = top_h },
        .bottom_left => .{ .x = left_x, .y = bottom_y, .width = left_w, .height = bottom_h },
        .bottom_right => .{ .x = right_x, .y = bottom_y, .width = right_w, .height = bottom_h },
    };
}

pub fn targetRect(usable: wlr.Box, target: Target, gap: u32) wlr.Box {
    return switch (target) {
        .maximize => usable,
        .tile => |tile| tileRect(usable, tile, gap),
    };
}

/// Whether `rect` sits in the part of `area` that `tile` names: right of
/// the middle for a right tile, above it for a top quarter, and so on. A
/// scrolling strip places a snap by its own rules (a lone window becomes the
/// first column, on the left), so a snap that lands elsewhere is not the
/// tile it was asked for.
pub fn landsIn(rect: wlr.Box, area: wlr.Box, tile: Tile) bool {
    const center_x = 2 * rect.x + rect.width;
    const center_y = 2 * rect.y + rect.height;
    const middle_x = 2 * area.x + area.width;
    const middle_y = 2 * area.y + area.height;
    const horizontal = switch (tile) {
        .left, .top_left, .bottom_left => center_x < middle_x,
        .right, .top_right, .bottom_right => center_x > middle_x,
    };
    const vertical = switch (tile) {
        .left, .right => true,
        .top_left, .top_right => center_y < middle_y,
        .bottom_left, .bottom_right => center_y > middle_y,
    };
    return horizontal and vertical;
}

/// Edges a tile touches, for xdg-shell's tiled states (clients drop their
/// shadows and rounded corners there).
pub fn tiledEdges(tile: Tile) wlr.Edges {
    return switch (tile) {
        .left => .{ .top = true, .bottom = true, .left = true },
        .right => .{ .top = true, .bottom = true, .right = true },
        .top_left => .{ .top = true, .left = true },
        .top_right => .{ .top = true, .right = true },
        .bottom_left => .{ .bottom = true, .left = true },
        .bottom_right => .{ .bottom = true, .right = true },
    };
}

pub const Direction = enum { left, right, up, down };

/// Super+Shift+arrow: the layout one step in `dir`. Opposite halves and
/// maximize pass through floating; up/down split a half into its quarters and
/// join quarters back into halves.
pub fn step(layout: Layout, dir: Direction) Layout {
    return switch (layout) {
        .floating, .automatic => switch (dir) {
            .left => .{ .tiled = .left },
            .right => .{ .tiled = .right },
            .up => .maximized,
            .down => .floating,
        },
        .maximized => switch (dir) {
            .left => .{ .tiled = .left },
            .right => .{ .tiled = .right },
            .up => .maximized,
            .down => .floating,
        },
        .tiled => |tile| switch (tile) {
            .left => switch (dir) {
                .left => layout,
                .right => .floating,
                .up => .{ .tiled = .top_left },
                .down => .{ .tiled = .bottom_left },
            },
            .right => switch (dir) {
                .left => .floating,
                .right => layout,
                .up => .{ .tiled = .top_right },
                .down => .{ .tiled = .bottom_right },
            },
            .top_left => switch (dir) {
                .left => layout,
                .right => .{ .tiled = .top_right },
                .up => .maximized,
                .down => .{ .tiled = .left },
            },
            .top_right => switch (dir) {
                .left => .{ .tiled = .top_left },
                .right => layout,
                .up => .maximized,
                .down => .{ .tiled = .right },
            },
            .bottom_left => switch (dir) {
                .left => layout,
                .right => .{ .tiled = .bottom_right },
                .up => .{ .tiled = .left },
                .down => .floating,
            },
            .bottom_right => switch (dir) {
                .left => .{ .tiled = .bottom_left },
                .right => layout,
                .up => .{ .tiled = .right },
                .down => .floating,
            },
        },
    };
}

/// The drop target shown while dragging: an accent-tinted fill with an
/// outline, above windows so it stays visible over whatever it will cover.
pub const Preview = struct {
    tree: ?*sn.Tree = null,
    fill: ?*sn.Rect = null,
    outline: [4]?*sn.Rect = .{ null, null, null, null },
    /// The colour the rectangles were last given: the theme can change
    /// between two showings.
    color: ?col.Premul = null,

    const outline_px = 2;
    const fill_alpha = 0.16;
    const outline_alpha = 0.55;

    fn toneColor(tone: Tone) col.Premul {
        const palette = theme.shellPalette();
        return col.Straight.fromRgba(switch (tone) {
            .accent => palette.accent,
            .danger => palette.danger,
        }).premultiply();
    }

    /// Accent for where a window will land; danger for one about to close.
    pub const Tone = enum { accent, danger };

    pub fn show(preview: *Preview, parent: *sn.Tree, box: wlr.Box) void {
        preview.showTone(parent, box, .accent);
    }

    pub fn showTone(preview: *Preview, parent: *sn.Tree, box: wlr.Box, tone: Tone) void {
        const tree = preview.tree orelse preview.create(parent) catch return;
        const color = toneColor(tone);
        if (preview.color == null or !std.meta.eql(preview.color.?, color)) {
            preview.color = color;
            col.setRect(preview.fill.?, color.scale(fill_alpha));
            for (preview.outline) |rect| col.setRect(rect.?, color.scale(outline_alpha));
        }
        tree.node.setPosition(box.x, box.y);
        preview.fill.?.setSize(box.width, box.height);
        const thickness = outline_px;
        const sides = [4][4]c_int{
            .{ 0, 0, box.width, thickness },
            .{ 0, box.height - thickness, box.width, thickness },
            .{ 0, thickness, thickness, box.height - 2 * thickness },
            .{ box.width - thickness, thickness, thickness, box.height - 2 * thickness },
        };
        for (preview.outline, sides) |rect, side| {
            rect.?.node.setPosition(side[0], side[1]);
            rect.?.setSize(@max(0, side[2]), @max(0, side[3]));
        }
        tree.node.raiseToTop();
        tree.node.setEnabled(true);
    }

    pub fn hide(preview: *Preview) void {
        if (preview.tree) |tree| tree.node.setEnabled(false);
    }

    fn create(preview: *Preview, parent: *sn.Tree) !*sn.Tree {
        const tree = try parent.createSceneTree();
        errdefer tree.node.destroy();
        // Coloured by the first showTone.
        const clear: col.Premul = toneColor(.accent).scale(0);
        const fill = try col.createRect(tree, 0, 0, clear);
        var outline: [4]?*sn.Rect = undefined;
        for (&outline) |*rect| rect.* = try col.createRect(tree, 0, 0, clear);
        preview.* = .{ .tree = tree, .fill = fill, .outline = outline };
        return tree;
    }
};

const testing = std.testing;
const test_screen: wlr.Box = .{ .x = 0, .y = 0, .width = 1280, .height = 720 };
const test_usable: wlr.Box = .{ .x = 0, .y = 0, .width = 1280, .height = 672 };

test "a strip snap counts as the tile only on that tile's side" {
    const left_column: wlr.Box = .{ .x = 0, .y = 0, .width = 640, .height = 672 };
    try testing.expect(landsIn(left_column, test_usable, .left));
    // A lone window asked for the right half still lands on the left.
    try testing.expect(!landsIn(left_column, test_usable, .right));
    const full: wlr.Box = test_usable;
    try testing.expect(!landsIn(full, test_usable, .left));
    const lower_right: wlr.Box = .{ .x = 640, .y = 336, .width = 640, .height = 336 };
    try testing.expect(landsIn(lower_right, test_usable, .bottom_right));
    try testing.expect(landsIn(lower_right, test_usable, .right));
    try testing.expect(!landsIn(lower_right, test_usable, .top_right));
    // A whole-height right column is no quarter.
    const right_column: wlr.Box = .{ .x = 640, .y = 0, .width = 640, .height = 672 };
    try testing.expect(!landsIn(right_column, test_usable, .bottom_right));
}

test "edges pick halves, maximize and quarters" {
    try testing.expectEqual(@as(?Target, .{ .tile = .left }), targetAt(0, 360, test_screen, test_usable, .{}));
    try testing.expectEqual(@as(?Target, .{ .tile = .right }), targetAt(1279.9, 360, test_screen, test_usable, .{}));
    try testing.expectEqual(@as(?Target, .maximize), targetAt(640, 0, test_screen, test_usable, .{}));
    try testing.expectEqual(@as(?Target, .{ .tile = .top_left }), targetAt(0, 10, test_screen, test_usable, .{}));
    try testing.expectEqual(@as(?Target, .{ .tile = .top_right }), targetAt(1275, 0, test_screen, test_usable, .{}));
    try testing.expectEqual(@as(?Target, .{ .tile = .bottom_left }), targetAt(0, 700, test_screen, test_usable, .{}));
    try testing.expectEqual(@as(?Target, .{ .tile = .bottom_right }), targetAt(1279, 719, test_screen, test_usable, .{}));
    try testing.expectEqual(@as(?Target, null), targetAt(640, 719, test_screen, test_usable, .{}));
    try testing.expectEqual(@as(?Target, null), targetAt(640, 360, test_screen, test_usable, .{}));
    try testing.expectEqual(@as(?Target, null), targetAt(3, 360, test_screen, test_usable, .{}));
}

test "edges shared with another output never snap" {
    const second: wlr.Box = .{ .x = 1280, .y = 0, .width = 1920, .height = 1080 };
    try testing.expectEqual(@as(?Target, null), targetAt(1280, 500, second, second, .{ .left = false }));
    try testing.expectEqual(@as(?Target, .{ .tile = .right }), targetAt(3199.5, 500, second, second, .{ .left = false }));
    try testing.expectEqual(@as(?Target, null), targetAt(1600, 0, second, second, .{ .top = false }));
}

test "tiles share their splits and keep the gap" {
    const odd: wlr.Box = .{ .x = 100, .y = 50, .width = 1281, .height = 673 };
    for ([_]u32{ 0, 8, 13 }) |gap| {
        const g: i32 = @intCast(gap);
        const l = tileRect(odd, .left, gap);
        const r = tileRect(odd, .right, gap);
        try testing.expectEqual(odd.x + g, l.x);
        try testing.expectEqual(l.x + l.width + g, r.x);
        try testing.expectEqual(odd.x + odd.width - g, r.x + r.width);
        try testing.expectEqual(odd.y + g, l.y);
        try testing.expectEqual(odd.y + odd.height - g, l.y + l.height);
        const tl = tileRect(odd, .top_left, gap);
        const bl = tileRect(odd, .bottom_left, gap);
        try testing.expectEqual(tl.y + tl.height + g, bl.y);
        try testing.expectEqual(odd.y + odd.height - g, bl.y + bl.height);
        try testing.expectEqual(l.width, tl.width);
        try testing.expectEqual(r.x, tileRect(odd, .bottom_right, gap).x);
    }
}

test "a huge gap leaves every tile at least a pixel" {
    const tiny: wlr.Box = .{ .x = 0, .y = 0, .width = 20, .height = 11 };
    inline for (@typeInfo(Tile).@"enum".field_names) |field_name| {
        const rect = tileRect(tiny, @field(Tile, field_name), 512);
        try testing.expect(rect.width >= 1 and rect.height >= 1);
    }
}

test "keyboard steps walk halves, quarters and back" {
    try testing.expect(step(.floating, .left).eql(.{ .tiled = .left }));
    try testing.expect(step(.{ .tiled = .left }, .right).eql(.floating));
    try testing.expect(step(.{ .tiled = .left }, .up).eql(.{ .tiled = .top_left }));
    try testing.expect(step(.{ .tiled = .top_left }, .down).eql(.{ .tiled = .left }));
    try testing.expect(step(.{ .tiled = .top_left }, .up).eql(.maximized));
    try testing.expect(step(.maximized, .down).eql(.floating));
    try testing.expect(step(.maximized, .right).eql(.{ .tiled = .right }));
    try testing.expect(step(.{ .tiled = .bottom_right }, .down).eql(.floating));
}
