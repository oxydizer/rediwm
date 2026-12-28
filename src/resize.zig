const std = @import("std");
const wlr = @import("wlroots");

pub const Edges = struct {
    top: bool = false,
    bottom: bool = false,
    left: bool = false,
    right: bool = false,

    pub fn isNone(self: Edges) bool {
        return !self.top and !self.bottom and !self.left and !self.right;
    }

    pub fn fromWlr(wlr_edges: wlr.Edges) Edges {
        return .{
            .top = wlr_edges.top,
            .bottom = wlr_edges.bottom,
            .left = wlr_edges.left,
            .right = wlr_edges.right,
        };
    }

    pub fn toWlr(self: Edges) wlr.Edges {
        return .{
            .top = self.top,
            .bottom = self.bottom,
            .left = self.left,
            .right = self.right,
        };
    }

    pub fn cursorName(self: Edges) [*:0]const u8 {
        if (self.top and self.left) return "nw-resize";
        if (self.top and self.right) return "ne-resize";
        if (self.bottom and self.left) return "sw-resize";
        if (self.bottom and self.right) return "se-resize";
        if (self.top) return "n-resize";
        if (self.bottom) return "s-resize";
        if (self.left) return "w-resize";
        if (self.right) return "e-resize";
        return "default";
    }
};

const geometry = @import("desktop_model/resize.zig").Geometry(Edges);
pub const ResizeSnapshot = geometry.ResizeSnapshot;
pub const createSnapshot = geometry.createSnapshot;
pub const SizeConstraints = geometry.SizeConstraints;
pub const ClientSize = geometry.ClientSize;
pub const CoupledClientSizes = geometry.CoupledClientSizes;
pub const computeCoupledHorizontalClientSizes = geometry.computeCoupledHorizontalClientSizes;
pub const computeDesiredClientSize = geometry.computeDesiredClientSize;
pub const computeFramePosition = geometry.computeFramePosition;
pub const selectEdgesFromQuadrant = geometry.selectEdgesFromQuadrant;
pub const reach_outside = geometry.reach_outside;
pub const reach_inside = geometry.reach_inside;
pub const detectResizeEdges = geometry.detectResizeEdges;

test "resize geometry calculation for all 8 directions" {
    const titlebar_height: i32 = 61;
    const frame_border: i32 = 1;
    const footer_height: i32 = 10;
    const init_client_w: i32 = 800;
    const init_client_h: i32 = 600;
    const init_frame_x: i32 = 100;
    const init_frame_y: i32 = 100;

    const constraints = SizeConstraints{
        .min_width = 100,
        .max_width = 1600,
        .min_height = 100,
        .max_height = 1200,
    };

    // 1. Right resize
    {
        const edges = Edges{ .right = true };
        const snap = createSnapshot(
            200.0,
            200.0,
            init_frame_x,
            init_frame_y,
            init_client_w,
            init_client_h,
            titlebar_height,
            frame_border,
            footer_height,
            edges,
        );
        const sz = computeDesiredClientSize(snap, 250.0, 200.0, constraints);
        try std.testing.expectEqual(@as(i32, 850), sz.width);
        try std.testing.expectEqual(@as(i32, 600), sz.height);

        const pos = computeFramePosition(snap, sz.width, sz.height);
        try std.testing.expectEqual(@as(i32, 100), pos.x);
        try std.testing.expectEqual(@as(i32, 100), pos.y);
    }

    // 2. Left resize (fixed right edge)
    {
        const edges = Edges{ .left = true };
        const snap = createSnapshot(
            100.0,
            200.0,
            init_frame_x,
            init_frame_y,
            init_client_w,
            init_client_h,
            titlebar_height,
            frame_border,
            footer_height,
            edges,
        );
        const sz = computeDesiredClientSize(snap, 50.0, 200.0, constraints);
        try std.testing.expectEqual(@as(i32, 850), sz.width);
        try std.testing.expectEqual(@as(i32, 600), sz.height);

        const pos = computeFramePosition(snap, sz.width, sz.height);
        try std.testing.expectEqual(@as(i32, 50), pos.x);
        try std.testing.expectEqual(@as(i32, 100), pos.y);
    }

    // 3. Top-Left resize (fixed bottom-right)
    {
        const edges = Edges{ .top = true, .left = true };
        const snap = createSnapshot(
            100.0,
            100.0,
            init_frame_x,
            init_frame_y,
            init_client_w,
            init_client_h,
            titlebar_height,
            frame_border,
            footer_height,
            edges,
        );
        const sz = computeDesiredClientSize(snap, 80.0, 60.0, constraints);
        try std.testing.expectEqual(@as(i32, 820), sz.width);
        try std.testing.expectEqual(@as(i32, 640), sz.height);

        const pos = computeFramePosition(snap, sz.width, sz.height);
        try std.testing.expectEqual(@as(i32, 80), pos.x);
        try std.testing.expectEqual(@as(i32, 60), pos.y);
    }
}

test "coupled horizontal resize clamps one shared boundary to both clients" {
    const active = createSnapshot(100, 200, 0, 0, 800, 600, 0, 1, 0, .{ .right = true });
    const peer = createSnapshot(100, 200, 801, 0, 800, 600, 0, 1, 0, .{ .left = true });
    const active_limits = SizeConstraints{ .min_width = 200, .max_width = 1000 };
    const peer_limits = SizeConstraints{ .min_width = 300, .max_width = 900 };

    const grow = computeCoupledHorizontalClientSizes(active, peer, 600, active_limits, peer_limits).?;
    try std.testing.expectEqual(@as(i32, 1000), grow.active.width);
    try std.testing.expectEqual(@as(i32, 600), grow.peer.width);

    const shrink = computeCoupledHorizontalClientSizes(active, peer, -400, active_limits, peer_limits).?;
    try std.testing.expectEqual(@as(i32, 700), shrink.active.width);
    try std.testing.expectEqual(@as(i32, 900), shrink.peer.width);
}

test "quadrant selection for Alt + right-drag" {
    const fx: i32 = 100;
    const fy: i32 = 100;
    const fw: i32 = 400;
    const fh: i32 = 300;

    const nw = selectEdgesFromQuadrant(150.0, 150.0, fx, fy, fw, fh);
    try std.testing.expect(nw.top and nw.left and !nw.bottom and !nw.right);

    const se = selectEdgesFromQuadrant(350.0, 300.0, fx, fy, fw, fh);
    try std.testing.expect(se.bottom and se.right and !se.top and !se.left);
}

test "detect resize edges and corners with margin" {
    const fw: i32 = 200;
    const fh: i32 = 150;
    const tb: i32 = 61;
    const fb: i32 = 1;
    const foot: i32 = 10;

    if (detectResizeEdges(-3.0, -3.0, fw, fh, tb, fb, foot, false)) |edges| {
        try std.testing.expect(edges.top and edges.left);
    } else {
        return error.ExpectedHit;
    }

    try std.testing.expect(detectResizeEdges(100.0, 100.0, fw, fh, tb, fb, foot, false) == null);

    // Straight edges are reachable across the whole outside reach and a few
    // pixels into the titlebar, but never into the client beside it.
    const fwf: f64 = @floatFromInt(fw);
    const fhf: f64 = @floatFromInt(fh);
    const mid_y: f64 = 100.0;
    const mid_x: f64 = 100.0;
    const left = detectResizeEdges(-9.0, mid_y, fw, fh, tb, fb, foot, false) orelse return error.ExpectedHit;
    try std.testing.expect(left.left and !left.top and !left.bottom and !left.right);
    try std.testing.expect(detectResizeEdges(-11.0, mid_y, fw, fh, tb, fb, foot, false) == null);
    const right = detectResizeEdges(fwf + 9.0, mid_y, fw, fh, tb, fb, foot, false) orelse return error.ExpectedHit;
    try std.testing.expect(right.right and !right.left);
    const top = detectResizeEdges(mid_x, -9.0, fw, fh, tb, fb, foot, false) orelse return error.ExpectedHit;
    try std.testing.expect(top.top and !top.left and !top.right);
    const title_top = detectResizeEdges(mid_x, 3.0, fw, fh, tb, fb, foot, false) orelse return error.ExpectedHit;
    try std.testing.expect(title_top.top);
    try std.testing.expect(detectResizeEdges(mid_x, 8.0, fw, fh, tb, fb, foot, false) == null);
    const title_left = detectResizeEdges(3.0, 30.0, fw, fh, tb, fb, foot, false) orelse return error.ExpectedHit;
    try std.testing.expect(title_left.left and !title_left.top);
    try std.testing.expect(detectResizeEdges(3.0, mid_y, fw, fh, tb, fb, foot, false) == null);
    // Border controls: nothing inside the frame, the same reach outside.
    try std.testing.expect(detectResizeEdges(mid_x, 3.0, fw, fh, tb, fb, foot, true) == null);
    try std.testing.expect(detectResizeEdges(3.0, 3.0, fw, fh, tb, fb, foot, true) == null);
    try std.testing.expect(detectResizeEdges(mid_x, fhf - 1.0, fw, fh, tb, fb, foot, true) == null);
    try std.testing.expect((detectResizeEdges(-9.0, mid_y, fw, fh, tb, fb, foot, true) orelse return error.ExpectedHit).left);
    try std.testing.expect((detectResizeEdges(mid_x, -3.0, fw, fh, tb, fb, foot, true) orelse return error.ExpectedHit).top);
    const nw = detectResizeEdges(-3.0, -3.0, fw, fh, tb, fb, foot, true) orelse return error.ExpectedHit;
    try std.testing.expect(nw.top and nw.left);
    const bottom = detectResizeEdges(mid_x, fhf + 9.0, fw, fh, tb, fb, foot, false) orelse return error.ExpectedHit;
    try std.testing.expect(bottom.bottom and !bottom.left and !bottom.right);
}
