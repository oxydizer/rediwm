//! Paint-only tab attention geometry. The retained tab's hit rectangle
//! does not move when a compositor-owned rim clips its painted canvas.
const std = @import("std");

pub const Box = struct { x: f32, y: f32, w: f32, h: f32 };

/// The native canvas crop uses absolute device rounding. For any window
/// origin, round((origin+edge)*scale)-round(origin*scale) lies between
/// floor(edge*scale) and ceil(edge*scale). Stay one device pixel inside
/// those extrema so the stroke never merges into the surrounding rim.
pub fn safeClip(width: i32, band_height: i32, depth: i32, scale: f32) Box {
    const inset = (@ceil(@as(f32, @floatFromInt(depth)) * scale) + 1) / scale;
    const right = (@floor(@as(f32, @floatFromInt(width - depth)) * scale) - 1) / scale;
    const bottom = (@floor(@as(f32, @floatFromInt(band_height)) * scale) - 1) / scale;
    return .{ .x = inset, .y = inset, .w = @max(0, right - inset), .h = @max(0, bottom - inset) };
}

/// Do not make a border if the visible intersection cannot contain its
/// two 1-logical-pixel strokes and a remaining interior.
pub fn outline(rect: anytype, clip: Box) ?@TypeOf(rect) {
    const x = @max(rect.x, clip.x);
    const y = @max(rect.y, clip.y);
    const w = @min(rect.x + rect.w, clip.x + clip.w) - x;
    const h = @min(rect.y + rect.h, clip.y + clip.h) - y;
    if (w <= 2 or h <= 2) return null;
    return .{ .x = x, .y = y, .w = w, .h = h };
}

fn snap(x: f32) f32 {
    return @floor(x + 0.5);
}

test "attention outline is wholly visible on all fractional native crop phases" {
    const t = std.testing;
    const heights = [_]i32{ 42, 46, 60 };
    const scales = [_]f32{ 1, 1.25, 1.5 };
    for (heights) |height| for (scales) |scale| {
        const h: f32 = @floatFromInt(height);
        // Shared title tab geometry: y=6, h=titlebar height-12.
        const tab: Box = .{ .x = 50, .y = 6, .w = 100, .h = h - 12 };
        for ([_]i32{ 7, 11, 16 }) |depth| {
            const visible = safeClip(400, height, depth, scale);
            const rect = outline(tab, visible).?;
            try t.expect(rect.y > tab.y);
            try t.expectEqual(tab.x, rect.x);
            try t.expectEqual(tab.w, rect.w);
            try t.expectApproxEqAbs(h - 6, rect.y + rect.h, 0.001);
            for (0..8) |phase| {
                const origin: f32 = @as(f32, @floatFromInt(phase)) - 4;
                const start = snap((origin + @as(f32, @floatFromInt(depth))) * scale) - snap(origin * scale);
                const end = snap((origin + h) * scale) - snap(origin * scale);
                try t.expect(rect.y * scale >= start + 0.9999);
                try t.expect((rect.y + rect.h) * scale <= end - 0.9999);
            }
            // A dragged tab can be partly outside the left or right rim.
            const left = outline(Box{ .x = 0, .y = 6, .w = 100, .h = h - 12 }, visible).?;
            const right = outline(Box{ .x = 300, .y = 6, .w = 100, .h = h - 12 }, visible).?;
            try t.expectEqual(visible.x, left.x);
            try t.expectApproxEqAbs(visible.x + visible.w, right.x + right.w, 0.001);
        }
    };
    try t.expect(outline(Box{ .x = 0, .y = 0, .w = 10, .h = 10 }, safeClip(10, 10, 7, 1.25)) == null);
}
