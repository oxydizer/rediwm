//! The window overview: previews in balanced rows, their order, which one an
//! arrow key selects, and how hovering and the wheel magnify one. Hosts own
//! the windows, the animation, stacking and drawing. Coordinates are layout
//! pixels.
const std = @import("std");
const Rect = @import("geometry.zig").FRect;

pub const zero: Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 };

/// How much the preview under the pointer grows.
pub const hover_factor: f64 = 1.1;
/// Per wheel notch.
const wheel_step: f64 = 1.25;
/// Beyond the window's own size, wheel zoom stops at this multiple of the grid size.
const min_zoom_limit: f64 = 2;
const max_zoom_limit: f64 = 8;

/// Preview `index` of `count`, for a window `width` by `height`: balanced
/// rows of aspect-preserving previews. Short rows are centered and extra
/// windows go in the bottom rows: four is 2+2, five is 2+3. Margins and gaps
/// are kept small so the previews fill as much of the output as they can.
pub fn place(count: usize, index: usize, bounds: Rect, width: f64, height: f64) Rect {
    if (count == 0 or index >= count or bounds.width <= 0 or bounds.height <= 0 or width <= 0 or height <= 0)
        return zero;
    const columns: usize = @intFromFloat(@ceil(@sqrt(@as(f64, @floatFromInt(count)))));
    const rows = std.math.divCeil(usize, count, columns) catch unreachable;
    const short = count / rows;
    const long_rows = count % rows;
    var row: usize = 0;
    var column = index;
    while (row + 1 < rows) : (row += 1) {
        const items = short + @intFromBool(row >= rows - long_rows);
        if (column < items) break;
        column -= items;
    }
    const items = short + @intFromBool(row >= rows - long_rows);
    const padding = @min(16, @min(bounds.width, bounds.height) * 0.02);
    const available_w = bounds.width - padding * 2;
    const available_h = bounds.height - padding * 2;
    const cols: f64 = @floatFromInt(columns);
    const lines: f64 = @floatFromInt(rows);
    const gap = @min(12, @min(available_w / (cols * 8), available_h / (lines * 8)));
    const cell_w = (available_w - gap * (cols - 1)) / cols;
    const cell_h = (available_h - gap * (lines - 1)) / lines;
    const x = bounds.x + padding + (available_w - (@as(f64, @floatFromInt(items)) * (cell_w + gap) - gap)) / 2 + @as(f64, @floatFromInt(column)) * (cell_w + gap);
    const y = bounds.y + padding + @as(f64, @floatFromInt(row)) * (cell_h + gap);
    const scale = @min(1, @min(cell_w / width, cell_h / height));
    const w = width * scale;
    const h = height * scale;
    return .{ .x = x + (cell_w - w) / 2, .y = y + (cell_h - h) / 2, .width = w, .height = h };
}

pub const Spot = struct { x: i32, y: i32, id: u64 };

/// Stable spatial order, including identical overlapping frames. Focusing a
/// window changes stacking order but must not shuffle the next overview.
pub fn precedes(first: Spot, second: Spot) bool {
    if (first.y != second.y) return first.y < second.y;
    if (first.x != second.x) return first.x < second.x;
    return first.id < second.id;
}

/// The card nearest to card `from` in direction (dx, dy), preferring one
/// straight ahead; null at the end. `cards` have an `id` and a `target`.
pub fn neighbor(cards: anytype, from: u64, dx: f64, dy: f64) ?u64 {
    const origin = for (cards) |card| {
        if (card.id == from) break card.target;
    } else return null;
    var nearest: ?u64 = null;
    var score: f64 = std.math.inf(f64);
    for (cards) |card| {
        if (card.id == from) continue;
        const x = card.target.x + card.target.width / 2 - origin.x - origin.width / 2;
        const y = card.target.y + card.target.height / 2 - origin.y - origin.height / 2;
        const along = x * dx + y * dy;
        if (along <= 1) continue;
        const across = @abs(x * dy - y * dx);
        const distance = along + across * 2;
        if (distance < score) {
            score = distance;
            nearest = card.id;
        }
    }
    return nearest;
}

/// A preview's magnification and where that puts it.
pub const Magnified = struct { factor: f64, rect: Rect };

/// The hovered preview, grown about its middle.
pub fn hovered(target: Rect, area: Rect) Magnified {
    const w = target.width * hover_factor;
    const h = target.height * hover_factor;
    return .{ .factor = hover_factor, .rect = fit(.{ .x = target.x + (target.width - w) / 2, .y = target.y + (target.height - h) / 2, .width = w, .height = h }, area) };
}

/// Wheel zoom of a hovered preview from `current`, keeping the point under
/// (x, y) fixed. Negative steps (wheel up) zoom in. Null at either limit.
/// `window_width` is the window's own width.
pub fn zoomed(target: Rect, current: Magnified, steps: i32, x: f64, y: f64, window_width: f64, area: Rect) ?Magnified {
    const limit = std.math.clamp(window_width / target.width, min_zoom_limit, max_zoom_limit);
    const next = std.math.clamp(current.factor * std.math.pow(f64, wheel_step, @floatFromInt(-steps)), hover_factor, @max(hover_factor, limit));
    if (@abs(next - current.factor) < 1e-6) return null;
    if (next <= hover_factor + 1e-6) return .{ .factor = next, .rect = hovered(target, area).rect };
    const k = next / current.factor;
    return .{ .factor = next, .rect = fit(.{
        .x = x + (current.rect.x - x) * k,
        .y = y + (current.rect.y - y) * k,
        .width = current.rect.width * k,
        .height = current.rect.height * k,
    }, area) };
}

/// Keep a preview that fits inside the output; one larger than the output
/// covers it on that axis instead of leaving a gap at an edge.
fn fit(preview: Rect, area: Rect) Rect {
    var out = preview;
    out.x = axis(preview.x, preview.width, area.x, area.width);
    out.y = axis(preview.y, preview.height, area.y, area.height);
    return out;
}

fn axis(start: f64, size: f64, low: f64, span: f64) f64 {
    return if (size <= span)
        std.math.clamp(start, low, low + span - size)
    else
        std.math.clamp(start, low + span - size, low);
}

pub const Frame = struct { x: f64, y: f64, scale: f64 };

/// A window's frame `amount` of the way from its usual place to its preview.
/// `width` is its width at scale 1.
pub fn between(usual: Frame, preview: Rect, width: f64, amount: f64) Frame {
    return .{
        .x = usual.x + (preview.x - usual.x) * amount,
        .y = usual.y + (preview.y - usual.y) * amount,
        .scale = usual.scale + (preview.width / width - usual.scale) * amount,
    };
}

const testing = std.testing;

test "four windows use two equal rows; five center two above three" {
    const area: Rect = .{ .x = 1280, .y = -100, .width = 1280, .height = 720 };
    {
        const top_left = place(4, 0, area, 1000, 800);
        const top_right = place(4, 1, area, 1000, 800);
        const bottom_left = place(4, 2, area, 1000, 800);
        const bottom_right = place(4, 3, area, 1000, 800);
        try testing.expect(top_left.y == top_right.y and bottom_left.y == bottom_right.y and top_left.y < bottom_left.y);
        try testing.expect(top_left.x == bottom_left.x and top_right.x == bottom_right.x);
    }
    {
        const top_left = place(5, 0, area, 1000, 800);
        const top_right = place(5, 1, area, 1000, 800);
        const bottom_left = place(5, 2, area, 1000, 800);
        const bottom_middle = place(5, 3, area, 1000, 800);
        const bottom_right = place(5, 4, area, 1000, 800);
        try testing.expect(top_left.y == top_right.y and bottom_left.y == bottom_middle.y and
            bottom_middle.y == bottom_right.y and top_left.y < bottom_left.y);
        try testing.expectApproxEqAbs(area.x + area.width / 2, (top_left.x + top_right.x + top_right.width) / 2, 0.001);
        try testing.expect(top_left.x > bottom_left.x and top_right.x < bottom_right.x);
    }
}

test "mixed aspect previews fit without intersections on small and large outputs" {
    for ([_]f64{ 320, 1280, 2560 }) |width| for (1..65) |count| {
        const area: Rect = .{ .x = -320, .y = 20, .width = width, .height = width * 0.6 };
        for (0..count) |i| {
            const w: f64 = if (i % 2 == 0) 2200 else 240;
            const h: f64 = if (i % 2 == 0) 300 else 1500;
            const preview = place(count, i, area, w, h);
            try testing.expect(preview.width > 0 and preview.height > 0);
            try testing.expectApproxEqAbs(w / h, preview.width / preview.height, 0.0001);
            try testing.expect(preview.x >= area.x and preview.y >= area.y);
            try testing.expect(preview.x + preview.width <= area.x + area.width);
            try testing.expect(preview.y + preview.height <= area.y + area.height + 0.001);
            for (0..i) |j| {
                const earlier = place(count, j, area, if (j % 2 == 0) 2200 else 240, if (j % 2 == 0) 300 else 1500);
                try testing.expect(preview.x + preview.width <= earlier.x or earlier.x + earlier.width <= preview.x or
                    preview.y + preview.height <= earlier.y or earlier.y + earlier.height <= preview.y);
            }
        }
    };
}

test "arrow keys prefer the preview straight ahead" {
    const Card = struct { id: u64, target: Rect };
    const cards = [_]Card{
        .{ .id = 1, .target = .{ .x = 0, .y = 0, .width = 10, .height = 10 } },
        .{ .id = 2, .target = .{ .x = 100, .y = 0, .width = 10, .height = 10 } },
        .{ .id = 3, .target = .{ .x = 60, .y = 60, .width = 10, .height = 10 } },
    };
    try testing.expectEqual(@as(?u64, 2), neighbor(cards, 1, 1, 0));
    try testing.expectEqual(@as(?u64, 3), neighbor(cards, 1, 0, 1));
    try testing.expectEqual(@as(?u64, null), neighbor(cards, 1, -1, 0));
}

test "wheel zoom keeps the point under the pointer, stops at its limits and stays on the output" {
    const area: Rect = .{ .x = 0, .y = 0, .width = 1000, .height = 800 };
    const target: Rect = .{ .x = 400, .y = 300, .width = 200, .height = 100 };
    const start = hovered(target, area);
    const closer = zoomed(target, start, -1, 500, 350, 200, area).?;
    try testing.expectApproxEqAbs(@as(f64, 1.375), closer.factor, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 500), closer.rect.x + closer.rect.width / 2, 1e-9);
    try testing.expectEqual(@as(?Magnified, null), zoomed(target, start, 3, 500, 350, 200, area));
    try testing.expectEqual(@as(f64, 2), zoomed(target, start, -40, 500, 350, 200, area).?.factor);
    try testing.expectEqual(@as(f64, 0), hovered(.{ .x = 0, .y = 0, .width = 200, .height = 100 }, area).rect.x);
}
