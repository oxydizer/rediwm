//! Present shared tile resizes without waiting for XDG clients.
//! Keep client pixels at their native size, anchored at the fixed outer edge.
const std = @import("std");
const Top = @import("../Toplevel.zig");
const resize = @import("../resize.zig");
const sn = @import("../node.zig");
const PanelBuffer = @import("../panel_buffer.zig").PanelBuffer;
const col = @import("../color.zig");
const theme = @import("ui").theme;
const Box = @import("wlroots").Box;
const scroll = @import("../scroll_layout.zig");
const Seam = @import("../scroll_resize_seam.zig").Seam;
const auto = @import("../auto_layout.zig");

const paired = @import("desktop_model").paired_presentation;
const Edge = paired.Edge;
pub const Directions = paired.Directions;

/// Use the same split node that receives the drag ratio, including any
/// nested windows on either side of it.
pub fn splitDirections(top: *Top, tree: *const auto.Tree) ?Directions {
    if (top.backend != .xdg) return null;
    const grab = top.server.input.tiling_grab orelse return null;
    if (grab.workspace != top.workspace_id or grab.kind != .resize or grab.strip != null or !grab.moved) return null;
    const grabbed = top.server.findToplevelById(grab.id) orelse return null;
    const key = @import("../auto_tiling.zig").key;
    var directions: Directions = .{};
    if (grab.horizontal != null) if (tree.splitSide(key(grabbed), key(top), .horizontal)) |side| {
        directions.width = if (side == .left) .right else .left;
    };
    if (grab.vertical != null) if (tree.splitSide(key(grabbed), key(top), .vertical)) |side| {
        directions.height = if (side == .up) .bottom else .top;
    };
    if (directions.width == null and directions.height == null) return null;
    return directions;
}

/// A column-to-column seam resizes every cell along the two column rims.
/// A seam inside a column affects only the two adjacent cells.
pub fn scrollingDirections(top: *Top, strip: *const scroll.Strip) ?Directions {
    if (top.backend != .xdg) return null;
    const grab = top.server.input.tiling_grab orelse return null;
    if (grab.workspace != top.workspace_id or grab.kind != .resize or !grab.moved) return null;
    const seam = (grab.strip orelse return null).seam orelse return null;
    const edge = edgeFor(strip, seam, @import("../auto_tiling.zig").key(top)) orelse return null;
    return Directions.fromEdge(edge);
}

fn edgeFor(strip: *const scroll.Strip, seam: Seam, key: scroll.Key) ?Edge {
    const first = if (seam.along) blk: {
        const here = strip.locate(key) orelse return null;
        const before = strip.locate(seam.first) orelse return null;
        const after = strip.locate(seam.second) orelse return null;
        if (here.column != before.column and here.column != after.column) return null;
        break :blk here.column == before.column;
    } else if (std.meta.eql(key, seam.first)) true else if (std.meta.eql(key, seam.second)) false else return null;
    const horizontal = seam.along == (strip.direction == .horizontal);
    return if (horizontal)
        (if (first) .right else .left)
    else
        (if (first) .bottom else .top);
}

const Pending = struct {
    directions: Directions,
    wait: Top.ConfigureWait,
};

pub fn startAutomatic(top: *Top, directions: Directions, wait: Top.ConfigureWait) void {
    top.paired_resize_fill.automatic = .{ .directions = directions, .wait = wait };
}

pub fn automaticCommitted(top: *Top) void {
    const pending = top.paired_resize_fill.automatic orelse return;
    const tile = top.auto_target orelse return;
    const client = top.clientGeometry();
    if ((client.width == tile.width and client.height == tile.height) or top.configureCompleted(pending.wait)) {
        top.paired_resize_fill.automatic = null;
    }
}

pub fn clearAutomatic(top: *Top) bool {
    if (top.paired_resize_fill.automatic == null) return false;
    top.paired_resize_fill.automatic = null;
    top.paired_resize_fill.hide();
    return true;
}

const Presentation = struct {
    size: resize.ClientSize,
    directions: Directions,
};

fn presentation(top: *const Top) ?Presentation {
    if (top.paired_resize_fill.automatic) |pending| {
        if (top.auto_target) |tile| return .{
            .size = .{ .width = tile.width, .height = tile.height },
            .directions = pending.directions,
        };
    }
    const session = &(top.server.input.resize_session orelse return null);
    if (!session.presentsPair()) return null;
    if (session.toplevel == top) return .{ .size = session.latest_desired_size, .directions = .{ .width = if (session.snapshot.edges.left) .left else .right } };
    const peer = session.peer.?;
    if (peer.toplevel != top) return null;
    return .{ .size = peer.latest_desired_size, .directions = .{ .width = if (peer.snapshot.edges.left) .left else .right } };
}

pub fn target(top: *const Top) ?resize.ClientSize {
    const view = presentation(top) orelse return null;
    return view.size;
}

pub fn contentOffset(top: *const Top, committed: Box) struct { x: i32 = 0, y: i32 = 0 } {
    const view = presentation(top) orelse return .{};
    const offset = paired.contentOffset(view.directions, .{ .width = view.size.width, .height = view.size.height }, .{ .width = committed.width, .height = committed.height });
    return .{ .x = offset.x, .y = offset.y };
}

pub fn present(top: *Top, size: resize.ClientSize) void {
    const chrome = top.chromeSizeForClient(size.width, size.height);
    top.positionDuringResize();
    if (top.chrome_width == chrome.w and top.chrome_height == chrome.h) return;
    top.syncChrome(true, Top.nowMs()) catch {};
}

pub fn cancel(top: *Top, snapshot: resize.ResizeSnapshot) void {
    if (top.tile_target) |*tile| {
        tile.x = snapshot.initial_frame_x;
        tile.y = snapshot.initial_frame_y;
        tile.width = snapshot.initial_client_width;
        tile.height = snapshot.initial_client_height;
    }
    top.syncChrome(true, Top.nowMs()) catch {};
}

const Colors = struct {
    body: [4]f32,
    seam: [4]f32,
    edge: Edge,
};

const Layer = struct {
    gap: ?*sn.Buffer = null,
    feather: ?*sn.Buffer = null,
    colors: ?Colors = null,

    fn hide(layer: *Layer) void {
        if (layer.gap) |node| node.node.setEnabled(false);
        if (layer.feather) |node| node.node.setEnabled(false);
    }
};

/// Retained single-pixel textures for an ordinary resize. They sit below
/// the client, inside the same clipped frame. No node exists until there is
/// an uncovered strip. A matching commit only disables the nodes.
const BackingLayer = struct {
    node: ?*sn.Buffer = null,
    color: ?[3]f32 = null,

    fn hide(layer: *BackingLayer) void {
        if (layer.node) |node| node.node.setEnabled(false);
    }

    fn sync(layer: *BackingLayer, top: *Top, gap: ?paired.Rect) !void {
        const rect = gap orelse return layer.hide();
        const bg = theme.global.window_bg;
        const rgb: [3]f32 = .{ bg[0], bg[1], bg[2] };
        if (layer.node == null) {
            const node = try top.frame_tree.createSceneBuffer(null);
            node.point_accepts_input = inert;
            node.node.placeBelow(&top.content_tree.node);
            layer.node = node;
        }
        const node = layer.node.?;
        if (layer.color == null or !std.meta.eql(layer.color.?, rgb)) {
            const pixel = try PanelBuffer.createUnpooled(1, 1, 1);
            defer pixel.base.drop();
            pixel.pixels[0] = (col.Straight{ .r = rgb[0], .g = rgb[1], .b = rgb[2], .a = 1 }).argb();
            node.setBuffer(&pixel.base);
            layer.color = rgb;
        }
        // Preserve the window's own fade/opacity, not the wallpaper's.
        node.setOpacity(top.shape_opacity);
        place(node, top.clientLeft() + rect.x, top.titlebarHeight() + rect.y, rect.width, rect.height);
    }
};

pub const Fill = struct {
    horizontal: Layer = .{},
    vertical: Layer = .{},
    backing_right: BackingLayer = .{},
    backing_bottom: BackingLayer = .{},
    automatic: ?Pending = null,

    fn hidePair(fill: *Fill) void {
        fill.horizontal.hide();
        fill.vertical.hide();
    }

    fn hideBacking(fill: *Fill) void {
        fill.backing_right.hide();
        fill.backing_bottom.hide();
    }

    fn hide(fill: *Fill) void {
        fill.hidePair();
        fill.hideBacking();
    }
};

/// Used when a transition is interrupted or a surface unmaps, before a
/// close snapshot or a new placement can retain obsolete backing geometry.
pub fn clearBacking(top: *Top) void {
    top.paired_resize_fill.hideBacking();
}

const texture_width = 128;

fn inert(_: *sn.Buffer, _: *f64, _: *f64) callconv(.c) bool {
    return false;
}

fn createStrip(top: *Top) !*sn.Buffer {
    const node = try top.frame_tree.createSceneBuffer(null);
    node.point_accepts_input = inert;
    node.setFilterMode(.bilinear);
    node.node.placeAbove(&top.content_tree.node);
    return node;
}

fn lerp(a: f32, b: f32, t: f32) f32 {
    return a + (b - a) * t;
}

fn stripTexture(colors: Colors, feather: bool) !*PanelBuffer {
    const horizontal = colors.edge.horizontal();
    const buffer = try PanelBuffer.createUnpooled(if (horizontal) texture_width else 1, if (horizontal) 1 else texture_width, 1);
    for (buffer.pixels, 0..) |*pixel, i| {
        const sample = if (colors.edge.leading()) texture_width - 1 - i else i;
        const t = @as(f32, @floatFromInt(sample)) / (texture_width - 1);
        const body = colors.body;
        const seam = colors.seam;
        pixel.* = if (feather)
            (col.Straight{ .r = body[0], .g = body[1], .b = body[2], .a = t }).argb()
        else
            (col.Straight{ .r = lerp(body[0], seam[0], t), .g = lerp(body[1], seam[1], t), .b = lerp(body[2], seam[2], t), .a = 1 }).argb();
    }
    return buffer;
}

fn place(node: *sn.Buffer, x: i32, y: i32, width: i32, height: i32) void {
    node.node.setPosition(x, y);
    node.setDestSize(width, height);
    node.node.setEnabled(true);
}

/// Whether the window fills a rectangle of ours. One that draws its own
/// titlebar does while it is snapped, maximized or tiled. Floating, its
/// shadow and corners are its own, and nothing may show behind them.
fn framed(top: *const Top) bool {
    return top.hasServerDecorations() or top.tile_target != null or top.maximize_target != null or top.auto_target != null;
}

pub fn syncFill(top: *Top, committed: Box) !void {
    const fill = &top.paired_resize_fill;
    if (presentation(top)) |view| {
        // Keep the existing paired presentation and gradient unchanged.
        fill.hideBacking();
        const geometry = paired.fill(view.directions, .{ .width = view.size.width, .height = view.size.height }, .{ .width = committed.width, .height = committed.height });
        try syncLayer(top, &fill.horizontal, geometry.horizontal);
        try syncLayer(top, &fill.vertical, geometry.vertical);
        return;
    }
    fill.hidePair();
    // Only ordinary size transitions of mapped XDG windows with a frame of
    // ours are eligible. The client's own transparent pixels, parked
    // rails and full-screen surfaces retain their existing presentation.
    if (!top.in_world or top.closing or top.backend_gone or top.backend != .xdg or
        !framed(top) or top.isFullscreen() or top.rail.parked or top.rail.park.active() or
        top.rail.outer != 0 or !top.content_tree.node.enabled or
        (top.size_w.settle_ms == 0 and top.size_h.settle_ms == 0))
    {
        return fill.hideBacking();
    }
    const displayed: paired.Size = .{
        .width = top.chrome_width - top.horizontalFrame(),
        .height = top.chrome_height - top.titlebarHeight() - top.footerHeight(),
    };
    const gaps = paired.trailingGaps(displayed, .{ .width = committed.width, .height = committed.height });
    errdefer fill.hideBacking();
    try fill.backing_right.sync(top, gaps.right);
    try fill.backing_bottom.sync(top, gaps.bottom);
}

fn syncLayer(top: *Top, layer: *Layer, requested: ?paired.Strips) !void {
    const layout = requested orelse return layer.hide();
    const colors: Colors = .{
        .body = theme.global.window_bg,
        .seam = @import("resize_seam_visual.zig").seamColor().rgba,
        .edge = layout.edge,
    };
    if (layer.gap == null) layer.gap = try createStrip(top);
    if (layer.feather == null) layer.feather = try createStrip(top);
    if (layer.colors == null or !std.meta.eql(layer.colors.?, colors)) {
        const gap = try stripTexture(colors, false);
        defer gap.base.drop();
        const feather = try stripTexture(colors, true);
        defer feather.base.drop();
        layer.gap.?.setBuffer(&gap.base);
        layer.feather.?.setBuffer(&feather.base);
        layer.colors = colors;
    }
    const x = top.clientLeft();
    const y = top.titlebarHeight();
    place(layer.gap.?, x + layout.gap.x, y + layout.gap.y, layout.gap.width, layout.gap.height);
    place(layer.feather.?, x + layout.feather.x, y + layout.feather.y, layout.feather.width, layout.feather.height);
}

test "scrolling resize follows the facing edge for columns and stacked neighbors" {
    const first: scroll.Key = .{ .id = 1 };
    const second: scroll.Key = .{ .id = 2 };
    const sibling: scroll.Key = .{ .id = 3 };
    const outside: scroll.Key = .{ .id = 4 };
    const allocator = std.testing.allocator;
    var strip: scroll.Strip = .{};
    defer strip.deinit(allocator);
    const members = [_]scroll.Member{ .{ .key = first }, .{ .key = sibling }, .{ .key = second }, .{ .key = outside } };
    try strip.sync(allocator, &members, .{ .x = 0, .y = 0, .width = 1350, .height = 900 }, 0, .{ .border_seams = true });
    try std.testing.expect(try strip.consume(allocator, sibling, .before));
    var seam: Seam = .{ .first = first, .second = second, .along = true, .first_size = 0, .second_size = 0 };
    try std.testing.expectEqual(Edge.right, edgeFor(&strip, seam, first).?);
    try std.testing.expectEqual(Edge.right, edgeFor(&strip, seam, sibling).?);
    try std.testing.expectEqual(Edge.left, edgeFor(&strip, seam, second).?);
    try std.testing.expect(edgeFor(&strip, seam, outside) == null);
    strip.direction = .vertical;
    try std.testing.expectEqual(Edge.bottom, edgeFor(&strip, seam, sibling).?);
    try std.testing.expectEqual(Edge.top, edgeFor(&strip, seam, second).?);
    seam.along = false;
    seam.second = sibling;
    try std.testing.expectEqual(Edge.right, edgeFor(&strip, seam, first).?);
    try std.testing.expectEqual(Edge.left, edgeFor(&strip, seam, sibling).?);
    try std.testing.expect(edgeFor(&strip, seam, second) == null);
    strip.direction = .horizontal;
    try std.testing.expectEqual(Edge.bottom, edgeFor(&strip, seam, first).?);
    try std.testing.expectEqual(Edge.top, edgeFor(&strip, seam, sibling).?);
}
