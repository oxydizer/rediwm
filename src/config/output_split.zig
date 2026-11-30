//! Splitting one display into several monitors (docs/plans/virtual-monitors.md).
//!
//! A split is a list of rectangles in panel fractions, so a mode change keeps
//! it. They are in the panel as the user sees it (after its transform), in
//! reading order. `split = "60:40"` makes columns, `"33:34:33"` three,
//! `"50:50/50:50"` a 2×2 grid (rows of equal height, each row's columns in
//! percent). `place` snaps them to device pixels when applied.
const std = @import("std");

/// Monitors per display, and the room the output pass keeps for views.
pub const max_monitors = 8;
pub const placement = @import("output_split_placement.zig");
/// The smallest monitor a split may make, in logical pixels.
pub const min_width = 640;
pub const min_height = 480;

test {
    _ = placement;
}

/// A rectangle in panel fractions (0 to 1).
pub const Rect = struct { x: f64, y: f64, width: f64, height: f64 };
pub const Layout = @import("workspace_layout.zig").Layout;
pub const ScreenOptions = struct {
    layout: ?Layout = null,
    taskbar: ?bool = null,
    dock: ?bool = null,
};

pub const Patch = struct {
    output: []const u8,
    split: ?[]const u8 = null,
    monitor: ?usize = null,
    layout: ?LayoutChoice = null,
    taskbar: ?Switch = null,
    dock: ?Switch = null,
    save: bool = false,

    pub const LayoutChoice = enum { default, floating, tiling, scrolling };

    pub const Switch = enum {
        default,
        on,
        off,

        pub fn value(self: Switch) ?bool {
            return switch (self) {
                .default => null,
                .on => true,
                .off => false,
            };
        }
    };

    pub fn apply(patch: Patch, current: Split) !Split {
        var result = current;
        if (patch.split) |text| {
            result = if (std.mem.eql(u8, text, "none")) whole() else try parse(text);
            if (result.count > 1 and current.count > 1) {
                const keep = @min(result.count, current.count);
                @memcpy(result.scales[0..keep], current.scales[0..keep]);
                @memcpy(result.options[0..keep], current.options[0..keep]);
            }
        }
        const changes_monitor = patch.layout != null or patch.taskbar != null or patch.dock != null;
        if (changes_monitor != (patch.monitor != null) or (patch.split == null and !changes_monitor and !patch.save)) return error.InvalidSplitPatch;
        if (patch.monitor) |index| {
            if (index == 0 or index > result.count or result.count < 2) return error.UnknownMonitor;
            const options = &result.options[index - 1];
            if (patch.layout) |value| options.layout = switch (value) {
                .default => null,
                .floating => .floating,
                .tiling => .split,
                .scrolling => .scrolling,
            };
            if (patch.taskbar) |value| options.taskbar = value.value();
            if (patch.dock) |value| options.dock = value.value();
        }
        return result;
    }
};

pub const Split = struct {
    rects: [max_monitors]Rect = undefined,
    scales: [max_monitors]?f32 = @splat(null),
    options: [max_monitors]ScreenOptions = @splat(.{}),
    count: usize = 0,
    custom: bool = false,

    pub fn slice(self: *const Split) []const Rect {
        return self.rects[0..self.count];
    }

    pub fn eql(self: *const Split, other: *const Split) bool {
        return self.custom == other.custom and self.rectsEql(other) and
            std.mem.eql(?f32, self.scales[0..self.count], other.scales[0..other.count]) and
            std.meta.eql(self.options, other.options);
    }

    pub fn rectsEql(self: *const Split, other: *const Split) bool {
        if (self.count != other.count) return false;
        for (self.slice(), other.slice()) |a, b| if (!std.meta.eql(a, b)) return false;
        return true;
    }
};

pub fn writePercentages(config: *const Split, writer: *std.Io.Writer) !void {
    for (config.slice(), 0..) |rect, i| {
        if (i > 0) try writer.writeByte(if (config.rects[i - 1].y == rect.y) ':' else '/');
        // Use differences of rounded endpoints so each row still totals 100.
        const from = asPercent(rect.x);
        try writer.print("{d}", .{asPercent(rect.x + rect.width) - from});
    }
}

pub fn asPercent(value: f64) f64 {
    return @round(value * 1e8) / 1e6;
}

/// A monitor in device pixels of the transformed panel.
pub const Box = struct { x: i32, y: i32, width: i32, height: i32 };

pub const Error = error{ InvalidSplit, TooManyMonitors };

/// Parses `split`; an empty string or "100" is no split (count 1).
pub fn parse(text: []const u8) Error!Split {
    var split: Split = .{};
    const trimmed = std.mem.trim(u8, text, " ");
    if (trimmed.len == 0) return whole();
    var rows = std.mem.splitScalar(u8, trimmed, '/');
    var row_count: usize = 0;
    while (rows.next()) |_| row_count += 1;
    rows.reset();
    var row: usize = 0;
    while (rows.next()) |row_text| : (row += 1) {
        var at: f64 = 0;
        var columns = std.mem.splitScalar(u8, std.mem.trim(u8, row_text, " "), ':');
        while (columns.next()) |column| {
            const percent = std.fmt.parseFloat(f64, std.mem.trim(u8, column, " %")) catch return error.InvalidSplit;
            if (!std.math.isFinite(percent) or percent <= 0) return error.InvalidSplit;
            if (split.count == max_monitors) return error.TooManyMonitors;
            const height = 1.0 / @as(f64, @floatFromInt(row_count));
            split.rects[split.count] = .{ .x = at / 100, .y = @as(f64, @floatFromInt(row)) * height, .width = percent / 100, .height = height };
            split.count += 1;
            at += percent;
        }
        if (@abs(at - 100) > 0.01) return error.InvalidSplit;
    }
    try validate(split.slice());
    return split;
}

/// One monitor over the whole panel.
pub fn whole() Split {
    var split: Split = .{ .count = 1 };
    split.rects[0] = .{ .x = 0, .y = 0, .width = 1, .height = 1 };
    return split;
}

/// Parses a `rect`: "x y w h", each a percentage of the panel ("60% 0% 40% 100%").
pub fn parseRect(text: []const u8) Error!Rect {
    var values: [4]f64 = undefined;
    var it = std.mem.tokenizeScalar(u8, text, ' ');
    for (&values) |*value| {
        const part = it.next() orelse return error.InvalidSplit;
        value.* = std.fmt.parseFloat(f64, std.mem.trimEnd(u8, part, "%")) catch return error.InvalidSplit;
        if (!std.math.isFinite(value.*)) return error.InvalidSplit;
        value.* /= 100;
    }
    if (it.next() != null) return error.InvalidSplit;
    return .{ .x = values[0], .y = values[1], .width = values[2], .height = values[3] };
}

/// Inside the panel, not overlapping, at most `max_monitors`. Gaps are allowed.
pub fn validate(rects: []const Rect) Error!void {
    if (rects.len == 0) return error.InvalidSplit;
    if (rects.len > max_monitors) return error.TooManyMonitors;
    const slack = 1e-6;
    for (rects, 0..) |a, i| {
        if (a.width <= 0 or a.height <= 0 or a.x < -slack or a.y < -slack or
            a.x + a.width > 1 + slack or a.y + a.height > 1 + slack) return error.InvalidSplit;
        for (rects[i + 1 ..]) |b| {
            const overlap_x = @min(a.x + a.width, b.x + b.width) - @max(a.x, b.x);
            const overlap_y = @min(a.y + a.height, b.y + b.height) - @max(a.y, b.y);
            if (overlap_x > slack and overlap_y > slack) return error.InvalidSplit;
        }
    }
}

/// The smallest number of device pixels that is a whole number of logical
/// pixels at `scale` (3 at 1.5, 5 at 1.25), so a monitor starting there sits
/// at a whole layout position. 1 if the scale has no such step below 120.
pub fn step(scale: f64) i32 {
    var n: i32 = 1;
    while (n <= 120) : (n += 1) {
        const logical = @as(f64, @floatFromInt(n)) / scale;
        if (@abs(logical - @round(logical)) < 1e-6) return n;
    }
    return 1;
}

fn edge(fraction: f64, size: i32, snap: i32) i32 {
    const exact = fraction * @as(f64, @floatFromInt(size)) + 1e-9;
    // The panel's own edges stay where they are; inner edges snap.
    if (exact <= 0.5) return 0;
    if (exact >= @as(f64, @floatFromInt(size)) - 0.5) return size;
    const snapped: i32 = @intFromFloat(@round(exact / @as(f64, @floatFromInt(snap))) * @as(f64, @floatFromInt(snap)));
    return std.math.clamp(snapped, 0, size);
}

pub const PlaceError = error{MonitorTooSmall};

pub fn deviceBox(rect: Rect, width: i32, height: i32, snap: i32) Box {
    const x1 = edge(rect.x, width, snap);
    const y1 = edge(rect.y, height, snap);
    const x2 = edge(rect.x + rect.width, width, snap);
    const y2 = edge(rect.y + rect.height, height, snap);
    return .{ .x = x1, .y = y1, .width = x2 - x1, .height = y2 - y1 };
}

/// Device rectangles of a `width`×`height` (transformed) panel at `scale`.
/// Edges shared by two monitors snap to the same pixel, so they touch.
pub fn place(split: *const Split, width: i32, height: i32, scale: f64, out: *[max_monitors]Box) PlaceError![]const Box {
    const snap = step(scale);
    for (split.slice(), 0..) |rect, i| {
        out[i] = deviceBox(rect, width, height, snap);
        // A single monitor is the panel itself, whatever its size.
        if (split.count > 1 and (@as(f64, @floatFromInt(out[i].width)) / scale < min_width or
            @as(f64, @floatFromInt(out[i].height)) / scale < min_height)) return error.MonitorTooSmall;
    }
    return out[0..split.count];
}

test "split strings make columns and grids" {
    const halves = try parse("50:50");
    try std.testing.expectEqual(@as(usize, 2), halves.count);
    try std.testing.expectEqual(Rect{ .x = 0.5, .y = 0, .width = 0.5, .height = 1 }, halves.rects[1]);
    const grid = try parse("50:50/50:50");
    try std.testing.expectEqual(@as(usize, 4), grid.count);
    try std.testing.expectEqual(Rect{ .x = 0.5, .y = 0.5, .width = 0.5, .height = 0.5 }, grid.rects[3]);
    const thirds = try parse(" 33:34:33 ");
    try std.testing.expectEqual(@as(usize, 3), thirds.count);
    try std.testing.expectEqual(@as(usize, 1), (try parse("")).count);
    try std.testing.expectEqual(@as(usize, 1), (try parse("100")).count);
    try std.testing.expectError(error.InvalidSplit, parse("60:30"));
    try std.testing.expectError(error.InvalidSplit, parse("60:-40:80"));
    try std.testing.expectError(error.InvalidSplit, parse("a:b"));
    try std.testing.expectError(error.TooManyMonitors, parse("10:10:10:10:10:10:10:10:20"));
}

test "rects are percentages; overlaps and spills are refused, gaps allowed" {
    try std.testing.expectEqual(Rect{ .x = 0.6, .y = 0, .width = 0.4, .height = 1 }, try parseRect("60% 0% 40% 100%"));
    try std.testing.expectError(error.InvalidSplit, parseRect("60% 0% 40%"));
    try std.testing.expectError(error.InvalidSplit, validate(&.{ .{ .x = 0, .y = 0, .width = 0.6, .height = 1 }, .{ .x = 0.5, .y = 0, .width = 0.5, .height = 1 } }));
    try std.testing.expectError(error.InvalidSplit, validate(&.{.{ .x = 0.5, .y = 0, .width = 0.6, .height = 1 }}));
    try validate(&.{ .{ .x = 0, .y = 0, .width = 0.4, .height = 1 }, .{ .x = 0.5, .y = 0, .width = 0.5, .height = 1 } });
}

test "placing snaps inner edges to whole logical pixels" {
    try std.testing.expectEqual(@as(i32, 1), step(1));
    try std.testing.expectEqual(@as(i32, 2), step(2));
    try std.testing.expectEqual(@as(i32, 3), step(1.5));
    try std.testing.expectEqual(@as(i32, 5), step(1.25));
    var boxes: [max_monitors]Box = undefined;
    // 5120x1440 at 1: 60:40 is exact.
    const wide = try place(&(try parse("60:40")), 5120, 1440, 1, &boxes);
    try std.testing.expectEqual(Box{ .x = 0, .y = 0, .width = 3072, .height = 1440 }, wide[0]);
    try std.testing.expectEqual(Box{ .x = 3072, .y = 0, .width = 2048, .height = 1440 }, wide[1]);
    // 3840x2160 at 1.5, 33:34:33: inner edges on multiples of 3, touching.
    const thirds = try place(&(try parse("33:34:33")), 3840, 2160, 1.5, &boxes);
    try std.testing.expectEqual(@as(i32, 0), @mod(thirds[1].x, 3));
    try std.testing.expectEqual(thirds[0].x + thirds[0].width, thirds[1].x);
    try std.testing.expectEqual(thirds[1].x + thirds[1].width, thirds[2].x);
    try std.testing.expectEqual(@as(i32, 3840), thirds[2].x + thirds[2].width);
    // A 1920x1080 panel cannot hold four 640x480 monitors at 1.5.
    try std.testing.expectError(error.MonitorTooSmall, place(&(try parse("50:50/50:50")), 1920, 1080, 1.5, &boxes));
    // At 1 it can.
    const grid = try place(&(try parse("50:50/50:50")), 1920, 1080, 1, &boxes);
    try std.testing.expectEqual(Box{ .x = 960, .y = 540, .width = 960, .height = 540 }, grid[3]);
}
