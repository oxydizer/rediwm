//! Maps a display's device rectangles to disjoint logical monitor boxes.
const std = @import("std");
const split = @import("output_split.zig");
const Box = split.Box;
const max_monitors = split.max_monitors;

pub const Monitor = struct {
    index: usize,
    device: Box,
    layout: Box,
    scale: f32,
};

pub const Placement = struct {
    monitors: [max_monitors]Monitor = undefined,
    count: usize,
    width: i32,
    mixed: bool,

    pub fn slice(self: *const Placement) []const Monitor {
        return self.monitors[0..self.count];
    }
};

pub fn place(config: *const split.Split, width: i32, height: i32, head_scale: f32) split.PlaceError!Placement {
    var result: Placement = .{ .count = config.count, .width = 0, .mixed = false };
    const first_scale = config.scales[0] orelse head_scale;
    for (config.scales[0..config.count]) |scale| {
        result.mixed = result.mixed or (scale orelse head_scale) != first_scale;
    }
    var boxes: [max_monitors]Box = undefined;
    const uniform = if (result.mixed) null else try split.place(config, width, height, first_scale, &boxes);
    for (config.slice(), 0..) |rect, index| {
        result.monitors[index] = .{
            .index = index,
            .device = if (uniform) |placed| placed[index] else split.deviceBox(rect, width, height, 1),
            .layout = undefined,
            .scale = config.scales[index] orelse head_scale,
        };
    }
    if (result.mixed) {
        var snapped = result;
        snapAxis(snapped.monitors[0..snapped.count], .x, width);
        snapAxis(snapped.monitors[0..snapped.count], .y, height);
        if (fits(snapped.slice())) result = snapped;
    }
    if (!fits(result.slice())) return error.MonitorTooSmall;

    const monitors = result.monitors[0..result.count];
    for (monitors) |*monitor| {
        monitor.layout = .{
            .x = 0,
            .y = 0,
            .width = logicalSize(monitor.device.width, monitor.scale),
            .height = logicalSize(monitor.device.height, monitor.scale),
        };
    }
    if (result.mixed) {
        layoutAxis(monitors, .x, head_scale);
        layoutAxis(monitors, .y, head_scale);
        var device_end: i32 = 0;
        for (monitors) |monitor| {
            device_end = @max(device_end, monitor.device.x + monitor.device.width);
            result.width = @max(result.width, monitor.layout.x + monitor.layout.width);
        }
        result.width += logicalOffset(width - device_end, head_scale);
    } else {
        for (monitors) |*monitor| {
            monitor.layout.x = logicalOffset(monitor.device.x, first_scale);
            monitor.layout.y = logicalOffset(monitor.device.y, first_scale);
        }
        result.width = logicalSize(width, first_scale);
    }
    return result;
}

fn logicalSize(pixels: i32, scale: f32) i32 {
    // Match wlroots' effective resolution.
    return @intFromFloat(@as(f32, @floatFromInt(pixels)) / scale);
}

fn logicalOffset(pixels: i32, scale: f32) i32 {
    return @intFromFloat(@round(@as(f64, @floatFromInt(pixels)) / scale));
}

fn fits(monitors: []const Monitor) bool {
    for (monitors) |monitor| {
        if (logicalSize(monitor.device.width, monitor.scale) < split.min_width or
            logicalSize(monitor.device.height, monitor.scale) < split.min_height) return false;
    }
    return true;
}

const Axis = enum {
    x,
    y,

    fn size(axis: Axis, box: Box) i32 {
        return switch (axis) {
            .x => box.width,
            .y => box.height,
        };
    }

    fn start(axis: Axis, box: Box) i32 {
        return switch (axis) {
            .x => box.x,
            .y => box.y,
        };
    }

    fn set(axis: Axis, box: *Box, position: i32, length: i32) void {
        switch (axis) {
            .x => {
                box.x = position;
                box.width = length;
            },
            .y => {
                box.y = position;
                box.height = length;
            },
        }
    }
};

fn pixelStep(scale: f32) i32 {
    // Configured scales use steps of 1/120. Recover the exact fraction from
    // the f32 so a representable scale such as 1.3 has a 13-pixel step.
    const units = @round(scale * 120);
    if (@abs(units - scale * 120) > 1e-4 or units < 1) return split.step(scale);
    const ticks: u32 = @intFromFloat(units);
    return @intCast(ticks / std.math.gcd(ticks, 120));
}

fn snapAxis(monitors: []Monitor, axis: Axis, panel_size: i32) void {
    var values: [max_monitors * 2 + 2]i32 = undefined;
    const all = values[0 .. monitors.len * 2 + 2];
    all[0] = 0;
    all[1] = panel_size;
    var steps: [max_monitors]i32 = undefined;
    for (monitors, 0..) |monitor, i| {
        const start = axis.start(monitor.device);
        all[2 + i * 2] = start;
        all[3 + i * 2] = start + axis.size(monitor.device);
        steps[i] = pixelStep(monitor.scale);
    }
    std.sort.insertion(i32, all, {}, std.sort.asc(i32));
    var count: usize = 1;
    for (all[1..]) |value| {
        if (value == all[count - 1]) continue;
        all[count] = value;
        count += 1;
    }
    const edges = all[0..count];
    var snapped = values;
    const positions = snapped[0..count];

    for (edges[1 .. edges.len - 1], 1..) |edge, i| {
        // Keep the panel perimeter fixed. A small adjustment can put both
        // neighbours on their pixel grids without visibly changing a split.
        // Incompatible grids retain the closest edge that fits the most views.
        const limit = 32;
        const first = @max(positions[i - 1] + 1, edge - limit);
        const last = @min(edges[i + 1] - 1, edge + limit);
        var best = edge;
        var best_score: i32 = -1;
        var candidate = first;
        while (candidate <= last) : (candidate += 1) {
            var score: i32 = 0;
            for (monitors, steps[0..monitors.len]) |monitor, step| {
                const start = axis.start(monitor.device);
                const end = start + axis.size(monitor.device);
                const other = if (end == edge)
                    positions[std.mem.indexOfScalar(i32, edges, start).?]
                else if (start == edge)
                    edges[std.mem.indexOfScalar(i32, edges, end).?]
                else
                    continue;
                if (@mod(candidate - other, step) == 0) score += 1;
            }
            if (score > best_score or (score == best_score and @abs(candidate - edge) < @abs(best - edge))) {
                best_score = score;
                best = candidate;
            }
        }
        positions[i] = best;
    }
    for (monitors) |*monitor| {
        const start = axis.start(monitor.device);
        const end = start + axis.size(monitor.device);
        const lo = positions[std.mem.indexOfScalar(i32, edges, start).?];
        const hi = positions[std.mem.indexOfScalar(i32, edges, end).?];
        axis.set(&monitor.device, lo, hi - lo);
    }
}

fn layoutAxis(monitors: []Monitor, axis: Axis, head_scale: f32) void {
    var order: [max_monitors]usize = undefined;
    for (order[0..monitors.len], 0..) |*index, i| index.* = i;
    const Sort = struct {
        monitors: []const Monitor,
        axis: Axis,
        fn before(ctx: @This(), a: usize, b: usize) bool {
            return ctx.axis.start(ctx.monitors[a].device) < ctx.axis.start(ctx.monitors[b].device);
        }
    };
    std.sort.insertion(usize, order[0..monitors.len], Sort{ .monitors = monitors, .axis = axis }, Sort.before);
    for (order[0..monitors.len], 0..) |index, i| {
        const monitor = &monitors[index];
        const start = axis.start(monitor.device);
        // Enforce every physical separation in the corresponding layout axis.
        // This also prevents diagonal rectangles from overlapping after scaling.
        var position: ?i32 = null;
        for (order[0..i]) |previous| {
            const other = monitors[previous];
            const gap = start - axis.start(other.device) - axis.size(other.device);
            if (gap < 0) continue;
            const next = axis.start(other.layout) + axis.size(other.layout) + logicalOffset(gap, head_scale);
            position = @max(position orelse next, next);
        }
        axis.set(&monitor.layout, position orelse logicalOffset(start, head_scale), axis.size(monitor.layout));
    }
}

test "mixed scales share a snapped device edge and compact their logical widths" {
    var config = try split.parse("50:50");
    config.scales[1] = 1.25;
    const result = try place(&config, 1924, 1080, 1);
    try std.testing.expectEqual(Box{ .x = 0, .y = 0, .width = 964, .height = 1080 }, result.monitors[0].device);
    try std.testing.expectEqual(Box{ .x = 964, .y = 0, .width = 960, .height = 1080 }, result.monitors[1].device);
    try std.testing.expectEqual(Box{ .x = 964, .y = 0, .width = 768, .height = 864 }, result.monitors[1].layout);
    try std.testing.expectEqual(@as(i32, 1732), result.width);
}
