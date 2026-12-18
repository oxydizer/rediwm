//! Present a Classic half-tile resize without waiting for either XDG client.
//! Keep client pixels at their native size, anchored at the fixed outer edge.
const std = @import("std");
const Top = @import("../Toplevel.zig");
const resize = @import("../resize.zig");
const sn = @import("../node.zig");
const PanelBuffer = @import("../panel_buffer.zig").PanelBuffer;
const col = @import("../color.zig");
const theme = @import("ui").theme;
const Box = @import("wlroots").Box;

const Presentation = struct {
    size: resize.ClientSize,
    grows_left: bool,
};

fn presentation(top: *const Top) ?Presentation {
    const session = &(top.server.input.resize_session orelse return null);
    if (!session.presentsPair()) return null;
    if (session.toplevel == top) return .{ .size = session.latest_desired_size, .grows_left = session.snapshot.edges.left };
    const peer = session.peer.?;
    if (peer.toplevel != top) return null;
    return .{ .size = peer.latest_desired_size, .grows_left = peer.snapshot.edges.left };
}

pub fn target(top: *const Top) ?resize.ClientSize {
    const view = presentation(top) orelse return null;
    return view.size;
}

fn offsetFor(grows_left: bool, desired: i32, committed: i32) i32 {
    return if (grows_left) desired - committed else 0;
}

pub fn contentOffset(top: *const Top, committed: i32) i32 {
    const view = presentation(top) orelse return 0;
    return offsetFor(view.grows_left, view.size.width, committed);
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
    grows_left: bool,
};

pub const Fill = struct {
    gap: ?*sn.Buffer = null,
    feather: ?*sn.Buffer = null,
    colors: ?Colors = null,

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
    const buffer = try PanelBuffer.createUnpooled(texture_width, 1, 1);
    for (buffer.pixels, 0..) |*pixel, i| {
        const sample = if (colors.grows_left) texture_width - 1 - i else i;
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

fn bands(grows_left: bool, desired: i32, committed: i32) ?Bands {
    if (committed <= 0 or desired <= committed) return null;
    const missing = desired - committed;
    // Keep the overlap narrow even if the app falls far behind.
    const feather = @min(feather_px, committed, missing);
    return .{
        .gap_x = if (grows_left) 0 else committed,
        .gap_width = missing,
        .feather_x = if (grows_left) missing else committed - feather,
        .feather_width = feather,
    };
}

pub fn syncFill(top: *Top, committed: Box) !void {
    const fill = &top.paired_resize_fill;
    const view = presentation(top) orelse return fill.hide();
    const layout = bands(view.grows_left, view.size.width, committed.width) orelse return fill.hide();
    const colors: Colors = .{
        .body = theme.global.window_bg,
        .seam = @import("resize_seam_visual.zig").seamColor().rgba,
        .grows_left = view.grows_left,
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
    place(fill.gap.?, x + layout.gap_x, y, layout.gap_width, view.size.height);
    place(fill.feather.?, x + layout.feather_x, y, layout.feather_width, view.size.height);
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
