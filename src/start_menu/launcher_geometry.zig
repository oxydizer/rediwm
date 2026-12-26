//! Center the keyboard launcher on the live shell output, keeping its
//! bounds inside the usable area (including tiny and offset outputs).
const std = @import("std");

pub const Rect = struct { x: i32 = 0, y: i32 = 0, width: i32 = 0, height: i32 = 0 };

pub fn centered(work: Rect, output: Rect, wanted_w: f32, wanted_h: f32) Rect {
    if (work.width <= 0 or work.height <= 0 or output.width <= 0 or output.height <= 0) return .{};
    // Native has an explicit work area. Classic's 40px horizontal margin and
    // 85% height cap also apply here, but the result must fit that work area.
    const width = dimension(wanted_w, @min(work.width, @max(1, output.width - 40)));
    const height = dimension(wanted_h, @min(work.height, @max(1, @as(i32, @intFromFloat(@as(f64, @floatFromInt(output.height)) * 0.85)))));
    const x = centerAxis(work.x, work.width, output.x, output.width, width);
    const y = centerAxis(work.y, work.height, output.y, output.height, height);
    return .{ .x = x, .y = y, .width = width, .height = height };
}

fn dimension(wanted: f32, limit: i32) i32 {
    // Bound the float before conversion, and do the conversion in f64
    // so maxInt(i32) cannot round out of representable range.
    if (!std.math.isFinite(wanted)) return limit;
    return @intFromFloat(std.math.clamp(@as(f64, wanted), 1, @as(f64, @floatFromInt(limit))));
}

fn centerAxis(work_start: i32, work_extent: i32, output_start: i32, output_extent: i32, extent: i32) i32 {
    const start: i64 = work_start;
    const wanted = @as(i64, output_start) + @divTrunc(@as(i64, output_extent) - extent, 2);
    const end = @min(@as(i64, std.math.maxInt(i32)), start + work_extent - extent);
    return @intCast(std.math.clamp(wanted, start, end));
}

test "centered launcher uses Classic dimensions, logical offsets and caps" {
    const t = std.testing;
    const output: Rect = .{ .x = -1200, .y = 40, .width = 1200, .height = 800 };
    const work: Rect = .{ .x = -1160, .y = 40, .width = 1160, .height = 800 };
    try t.expectEqual(Rect{ .x = -984, .y = 170, .width = 768, .height = 540 }, centered(work, output, 768, 540));
    try t.expectEqual(Rect{ .x = -1160, .y = 100, .width = 1160, .height = 680 }, centered(work, output, 5000, 5000));
    try t.expectEqual(Rect{ .x = 10, .y = 14, .width = 1, .height = 3 }, centered(.{ .x = 10, .y = 14, .width = 1, .height = 3 }, .{ .x = 10, .y = 14, .width = 1, .height = 4 }, 768, 540));
    try t.expectEqual(Rect{}, centered(.{}, output, 768, 540));
}
