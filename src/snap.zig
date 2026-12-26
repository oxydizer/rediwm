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
const model = @import("snap_model.zig");

pub const Tile = model.Tile;

pub const Target = model.Target;

/// Compositor-owned window placement, as undo records it.
pub const Layout = model.Layout;

pub const OpenEdges = model.OpenEdges;
pub const edge_px = model.edge_px;
pub const openEdgesAt = model.openEdgesAt;
/// A maximized or tiled window stays put until a drag travels this far.
pub const unsnap_px = model.unsnap_px;
/// A press on a control band segment is a click until the pointer travels
/// this far (layout px); then it moves the window.
pub const click_slop_px = 5;
/// Two titlebar presses this close in time and space are a double-click.
pub const double_click_ms = 400;
pub const double_click_px = 6;

pub fn cornerLength(output: wlr.Box) i32 {
    return model.cornerLength(output);
}

pub fn targetAt(x: f64, y: f64, output: wlr.Box, usable: wlr.Box, open: OpenEdges) ?Target {
    return model.targetAt(x, y, output, usable, open);
}

/// The frame rectangle of `tile` inside `usable`, with `gap` px around and
/// between tiles. Adjacent tiles share the split exactly, whatever the parity.
pub fn tileRect(usable: wlr.Box, tile: Tile, gap: u32) wlr.Box {
    return model.tileRect(wlr.Box, usable, tile, gap);
}

pub fn targetRect(usable: wlr.Box, target: Target, gap: u32) wlr.Box {
    return model.targetRect(wlr.Box, usable, target, gap);
}

/// Whether `rect` sits in the part of `area` that `tile` names: right of
/// the middle for a right tile, above it for a top quarter, and so on. A
/// scrolling strip places a snap by its own rules (a lone window becomes the
/// first column, on the left), so a snap that lands elsewhere is not the
/// tile it was asked for.
pub fn landsIn(rect: wlr.Box, area: wlr.Box, tile: Tile) bool {
    return model.landsIn(wlr.Box, rect, area, tile);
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

pub const Direction = model.Direction;
pub const step = model.step;

/// The drop target shown while dragging: an accent-tinted fill with an
/// outline, above windows so it stays visible over whatever it will cover.
pub const Preview = struct {
    tree: ?*sn.Tree = null,
    fill: ?*sn.Rect = null,
    outline: [4]?*sn.Rect = .{ null, null, null, null },
    /// The color the rectangles were last given: the theme can change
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
        // Colored by the first showTone.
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
