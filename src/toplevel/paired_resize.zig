//! Present Classic half-tile and scrolling seam resizes without waiting for XDG clients.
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

pub const Edge = enum {
    left,
    right,
    top,
    bottom,

    fn horizontal(edge: Edge) bool {
        return edge == .left or edge == .right;
    }

    fn leading(edge: Edge) bool {
        return edge == .left or edge == .top;
    }
};

/// A column-to-column seam resizes every cell along the two column rims.
/// A seam inside a column affects only the two adjacent cells.
pub fn scrollingEdge(top: *Top, strip: *const scroll.Strip) ?Edge {
    if (top.backend != .xdg) return null;
    const grab = top.server.input.tiling_grab orelse return null;
    if (grab.workspace != top.workspace_id or grab.kind != .resize or !grab.moved) return null;
    const seam = (grab.strip orelse return null).seam orelse return null;
    return edgeFor(strip, seam, @import("../auto_tiling.zig").key(top));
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
    edge: Edge,
    wait: Top.ConfigureWait,
};

pub fn startScrolling(top: *Top, edge: Edge, wait: Top.ConfigureWait) void {
    top.paired_resize_fill.scrolling = .{ .edge = edge, .wait = wait };
}

pub fn scrollingCommitted(top: *Top) void {
    const pending = top.paired_resize_fill.scrolling orelse return;
    const tile = top.auto_target orelse return;
    const client = top.clientGeometry();
    if ((client.width == tile.width and client.height == tile.height) or top.configureCompleted(pending.wait)) {
        top.paired_resize_fill.scrolling = null;
    }
}

pub fn clearScrolling(top: *Top) bool {
    if (top.paired_resize_fill.scrolling == null) return false;
    top.paired_resize_fill.scrolling = null;
    top.paired_resize_fill.hide();
    return true;
}

const Presentation = struct {
    size: resize.ClientSize,
    edge: Edge,
};

fn presentation(top: *const Top) ?Presentation {
    if (top.paired_resize_fill.scrolling) |pending| {
        if (top.auto_target) |tile| return .{
            .size = .{ .width = tile.width, .height = tile.height },
            .edge = pending.edge,
        };
    }
    const session = &(top.server.input.resize_session orelse return null);
    if (!session.presentsPair()) return null;
    if (session.toplevel == top) return .{ .size = session.latest_desired_size, .edge = if (session.snapshot.edges.left) .left else .right };
    const peer = session.peer.?;
    if (peer.toplevel != top) return null;
    return .{ .size = peer.latest_desired_size, .edge = if (peer.snapshot.edges.left) .left else .right };
}

pub fn target(top: *const Top) ?resize.ClientSize {
    const view = presentation(top) orelse return null;
    return view.size;
}

fn offsetFor(toward_leading_edge: bool, desired: i32, committed: i32) i32 {
    return if (toward_leading_edge) desired - committed else 0;
}

pub fn contentOffset(top: *const Top, committed: Box) struct { x: i32 = 0, y: i32 = 0 } {
    const view = presentation(top) orelse return .{};
    return if (view.edge.horizontal())
        .{ .x = offsetFor(view.edge.leading(), view.size.width, committed.width) }
    else
        .{ .y = offsetFor(view.edge.leading(), view.size.height, committed.height) };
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

pub const Fill = struct {
    gap: ?*sn.Buffer = null,
    feather: ?*sn.Buffer = null,
    colors: ?Colors = null,
    scrolling: ?Pending = null,

    fn hide(fill: *Fill) void {
        if (fill.gap) |node| node.node.setEnabled(false);
        if (fill.feather) |node| node.node.setEnabled(false);
    }
};

const texture_width = 128;
const feather_px = 6;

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

const Bands = struct { gap_x: i32, gap_width: i32, feather_x: i32, feather_width: i32 };

fn bands(toward_leading_edge: bool, desired: i32, committed: i32) ?Bands {
    if (committed <= 0 or desired <= committed) return null;
    const missing = desired - committed;
    // Keep the overlap narrow even if the app falls far behind.
    const feather = @min(feather_px, committed, missing);
    return .{
        .gap_x = if (toward_leading_edge) 0 else committed,
        .gap_width = missing,
        .feather_x = if (toward_leading_edge) missing else committed - feather,
        .feather_width = feather,
    };
}

pub fn syncFill(top: *Top, committed: Box) !void {
    const fill = &top.paired_resize_fill;
    const view = presentation(top) orelse return fill.hide();
    const horizontal = view.edge.horizontal();
    const desired = if (horizontal) view.size.width else view.size.height;
    const actual = if (horizontal) committed.width else committed.height;
    const layout = bands(view.edge.leading(), desired, actual) orelse return fill.hide();
    const colors: Colors = .{
        .body = theme.global.window_bg,
        .seam = @import("resize_seam_visual.zig").seamColor().rgba,
        .edge = view.edge,
    };
    if (fill.gap == null) fill.gap = try createStrip(top);
    if (fill.feather == null) fill.feather = try createStrip(top);
    if (fill.colors == null or !std.meta.eql(fill.colors.?, colors)) {
        const gap = try stripTexture(colors, false);
        defer gap.base.drop();
        const feather = try stripTexture(colors, true);
        defer feather.base.drop();
        fill.gap.?.setBuffer(&gap.base);
        fill.feather.?.setBuffer(&feather.base);
        fill.colors = colors;
    }
    const x = top.clientLeft();
    const y = top.titlebarHeight();
    if (horizontal) {
        place(fill.gap.?, x + layout.gap_x, y, layout.gap_width, view.size.height);
        place(fill.feather.?, x + layout.feather_x, y, layout.feather_width, view.size.height);
    } else {
        place(fill.gap.?, x, y + layout.gap_x, view.size.width, layout.gap_width);
        place(fill.feather.?, x, y + layout.feather_x, view.size.width, layout.feather_width);
    }
}

test "the missing strip follows the committed content on either side" {
    try std.testing.expectEqual(Bands{ .gap_x = 100, .gap_width = 20, .feather_x = 94, .feather_width = 6 }, bands(false, 120, 100).?);
    try std.testing.expectEqual(Bands{ .gap_x = 0, .gap_width = 20, .feather_x = 20, .feather_width = 6 }, bands(true, 120, 100).?);
    try std.testing.expectEqual(@as(i32, 5), bands(true, 120, 115).?.gap_width);
    try std.testing.expect(bands(true, 120, 120) == null);
    try std.testing.expect(bands(false, 95, 100) == null);
    try std.testing.expectEqual(@as(i32, -5), offsetFor(true, 95, 100));
    try std.testing.expectEqual(@as(i32, 0), offsetFor(false, 95, 100));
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
