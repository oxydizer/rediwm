const std = @import("std");
const testing = std.testing;
const layout = @import("cover_flow_layout.zig");

const area: layout.Box = .{ .x = 0, .y = 0, .width = 1920, .height = 1080 };
const eps = 1e-9;

fn height(q: layout.Quad, side: enum { left, right }) f64 {
    return if (side == .left) q.left_bottom - q.left_top else q.right_bottom - q.right_top;
}

test "the selected card faces the viewer, centred at eye level" {
    const s = layout.stage(area);
    const size = layout.fit(s, 1600, 900);
    const q = layout.place(s, 0, size, s.card_width);
    try testing.expectApproxEqAbs(s.center_x - size.width / 2, q.left, eps);
    try testing.expectApproxEqAbs(s.center_x + size.width / 2, q.right, eps);
    try testing.expectApproxEqAbs(height(q, .left), height(q, .right), eps);
    try testing.expectApproxEqAbs(q.left_bottom, q.right_bottom, eps);
    // The largest card is halved by eye level; a shorter one stands on the floor.
    const full = layout.place(s, 0, .{ .width = s.card_width, .height = s.card_height }, s.card_width);
    try testing.expectApproxEqAbs(@as(f32, 0.5), full.vanish, 1e-6);
    try testing.expectApproxEqAbs(s.eye_y + s.card_height / 2, q.left_bottom, eps);
    try testing.expectEqual(@as(f32, 1), q.opacity);
    try testing.expectEqual(@as(f32, 0), q.depth);
}

test "neighbours turn their inner side away, mirrored on each side" {
    const s = layout.stage(area);
    const size = layout.fit(s, 1200, 800);
    for ([_]f64{ 0.25, 0.5, 1, 1.5, 3 }) |offset| {
        const r = layout.place(s, offset, size, s.card_width);
        const l = layout.place(s, -offset, size, s.card_width);
        // The side nearer the selection turns away, so it is the shorter.
        try testing.expect(height(r, .left) < height(r, .right));
        try testing.expect(height(l, .right) < height(l, .left));
        try testing.expectApproxEqAbs(s.center_x - r.right, l.left - s.center_x, 1e-6);
        try testing.expectApproxEqAbs(height(r, .left), height(l, .right), 1e-6);
        try testing.expectApproxEqAbs(r.vanish, l.vanish, 1e-6);
        try testing.expect(r.depth == l.depth and r.depth > 0);
        // Top and bottom sides meet at eye level, where the card does not shear.
        const t: f64 = r.vanish;
        const left_eye = r.left_top + (r.left_bottom - r.left_top) * t;
        const right_eye = r.right_top + (r.right_bottom - r.right_top) * t;
        try testing.expectApproxEqAbs(s.eye_y, left_eye, 1e-6);
        try testing.expectApproxEqAbs(s.eye_y, right_eye, 1e-6);
    }
}

test "cards move continuously and march outward in order" {
    const s = layout.stage(area);
    const size = layout.fit(s, 1, 1);
    const a = layout.place(s, 1 - 1e-7, size, s.card_width);
    const b = layout.place(s, 1 + 1e-7, size, s.card_width);
    try testing.expectApproxEqAbs(a.left, b.left, 1e-3);
    try testing.expectApproxEqAbs(a.right_top, b.right_top, 1e-3);
    var previous = layout.place(s, 0, size, s.card_width);
    var offset: f64 = 0.125;
    while (offset <= 6) : (offset += 0.125) {
        const q = layout.place(s, offset, size, s.card_width);
        try testing.expect(q.left > previous.left);
        try testing.expect(q.depth > previous.depth);
        try testing.expect(q.right > q.left);
        previous = q;
    }
}

test "the row opens around the selected card's own width" {
    const s = layout.stage(area);
    const size = layout.fit(s, 16, 10);
    const portrait = layout.fit(s, 3, 4);
    const wide = layout.place(s, 1, size, s.card_width);
    const narrow = layout.place(s, 1, size, portrait.width);
    try testing.expect(narrow.left < wide.left);
    // The neighbour tucks just behind the selected card's side, whatever its
    // width, and its outer side stands about as tall as the selected card.
    const selected = layout.place(s, 0, size, s.card_width);
    for ([_]f64{ portrait.width, s.card_width }) |focus| {
        const q = layout.place(s, 1, size, focus);
        try testing.expect(q.left < s.center_x + focus / 2);
        try testing.expect(q.left > s.center_x + focus / 2 - 0.05 * s.card_width);
        try testing.expectApproxEqRel(height(selected, .right), height(q, .right), 0.05);
    }
    // A narrow neighbour meets the selection too, and the row stays continuous.
    const tucked = layout.place(s, 1, portrait, s.card_width);
    try testing.expect(tucked.left < s.center_x + s.card_width / 2);
    try testing.expect(tucked.left > s.center_x + s.card_width / 2 - 0.08 * s.card_width);
    for ([_]f64{ 1, 2 }) |edge| {
        const a = layout.place(s, edge - 1e-7, portrait, s.card_width);
        const b = layout.place(s, edge + 1e-7, portrait, s.card_width);
        try testing.expectApproxEqAbs(a.left, b.left, 1e-3);
    }
}

test "three neighbours a side fit, and cards past the ends fade out" {
    const s = layout.stage(area);
    const size = layout.fit(s, 16, 9);
    for ([_]f64{ 1, 2, 3, -1, -2, -3 }) |offset| try testing.expectEqual(@as(f32, 1), layout.place(s, offset, size, s.card_width).opacity);
    try testing.expectEqual(@as(f32, 0), layout.place(s, 40, size, s.card_width).opacity);
    try testing.expectEqual(@as(f32, 0), layout.place(s, -40, size, s.card_width).opacity);
    // Fading is monotonic toward the edge.
    var last: f32 = 1;
    var offset: f64 = 1;
    while (offset < 40) : (offset += 0.25) {
        const o = layout.place(s, offset, size, s.card_width).opacity;
        try testing.expect(o <= last);
        last = o;
    }
}

test "a window's card keeps its shape inside the card box" {
    const s = layout.stage(area);
    for ([_][2]f64{ .{ 1920, 1080 }, .{ 800, 1200 }, .{ 3000, 400 }, .{ 1, 1 } }) |dims| {
        const size = layout.fit(s, dims[0], dims[1]);
        try testing.expect(size.width <= s.card_width + eps and size.height <= s.card_height + eps);
        try testing.expectApproxEqAbs(dims[0] / dims[1], size.width / size.height, 1e-9);
        try testing.expect(@abs(size.width - s.card_width) < eps or @abs(size.height - s.card_height) < eps);
    }
    const fallback = layout.fit(s, 0, 100);
    try testing.expectEqual(s.card_width, fallback.width);
}

test "hits fall on the drawn quad" {
    const s = layout.stage(area);
    const size = layout.fit(s, 1600, 1000);
    const q = layout.place(s, 2, size, s.card_width);
    const mid_x = (q.left + q.right) / 2;
    const mid_y = (q.left_top + q.left_bottom) / 2;
    try testing.expect(q.contains(mid_x, mid_y));
    try testing.expect(!q.contains(q.left - 1, mid_y));
    try testing.expect(!q.contains(q.right, mid_y));
    // Above the far (inner) side's top, though below the near side's.
    try testing.expect(!q.contains(q.left + 0.5, q.right_top + 0.1));
    try testing.expect(q.contains(q.right - 0.5, q.right_top + 0.1));
}

test "the row fits portrait and small areas" {
    for ([_]layout.Box{ .{ .x = 100, .y = 50, .width = 1080, .height = 1920 }, .{ .x = 0, .y = 0, .width = 640, .height = 400 } }) |box| {
        const s = layout.stage(box);
        try testing.expect(s.card_width <= box.width * 0.4 + eps);
        const q = layout.place(s, 0, layout.fit(s, 1920, 1080), s.card_width);
        try testing.expect(q.left >= box.x and q.right <= box.x + box.width);
        try testing.expect(q.left_top >= box.y and q.left_bottom <= box.y + box.height);
    }
}
