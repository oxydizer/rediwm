//! Map pointer motion across the device rectangles of a mixed-scale display.
const std = @import("std");
const Input = @import("../Input.zig");
const Output = @import("../Output.zig");
const Head = @import("../Head.zig");
const wlr = @import("wlroots");

pub const Point = struct { x: f64, y: f64 };

const Monitor = struct {
    layout: wlr.Box,
    device: wlr.Box,
    scale: f64,

    fn from(output: *Output) Monitor {
        var layout: wlr.Box = undefined;
        output.server.output_layout.getBox(output.wlr_output, &layout);
        var width: i32 = 0;
        var height: i32 = 0;
        output.wlr_output.transformedResolution(&width, &height);
        return .{
            .layout = layout,
            .device = .{ .x = output.device_origin[0], .y = output.device_origin[1], .width = width, .height = height },
            .scale = output.wlr_output.scale,
        };
    }

    fn toDevice(monitor: Monitor, layout: Point) Point {
        return .{
            .x = f(monitor.device.x) + (layout.x - f(monitor.layout.x)) * monitor.scale,
            .y = f(monitor.device.y) + (layout.y - f(monitor.layout.y)) * monitor.scale,
        };
    }

    fn toLayout(monitor: Monitor, device: Point) Point {
        // A fixed panel edge can leave a fraction of a logical pixel.
        return .{
            .x = f(monitor.layout.x) + std.math.clamp((device.x - f(monitor.device.x)) / monitor.scale, 0, f(monitor.layout.width) - 0.001),
            .y = f(monitor.layout.y) + std.math.clamp((device.y - f(monitor.device.y)) / monitor.scale, 0, f(monitor.layout.height) - 0.001),
        };
    }
};

fn f(n: i32) f64 {
    return @floatFromInt(n);
}

fn contains(box: wlr.Box, point: Point) bool {
    return point.x >= f(box.x) and point.x < f(box.x + box.width) and
        point.y >= f(box.y) and point.y < f(box.y + box.height);
}

fn exitTime(start: f64, delta: f64, low: i32, length: i32) f64 {
    if (delta == 0) return std.math.inf(f64);
    return (f(if (delta < 0) low else low + length) - start) / delta;
}

fn outputAt(input: *Input, point: Point) ?*Output {
    const output = input.server.output_layout.outputAt(point.x, point.y) orelse return null;
    return Output.fromWlr(output);
}

/// Trace the movement in panel pixels. Matching physical edges can continue
/// at different logical offsets or have a different length in the layout.
pub fn relative(input: *Input, dx: f64, dy: f64) ?Point {
    const layout = Point{ .x = input.cursor.x, .y = input.cursor.y };
    const source = outputAt(input, layout) orelse return null;
    if (!source.head.mixed_scales or !source.isAvailable()) return null;
    const start = Monitor.from(source);
    const layout_end = Point{ .x = layout.x + dx, .y = layout.y + dy };
    if (contains(start.layout, layout_end)) return null;
    const from = start.toDevice(layout);
    const delta = Point{ .x = dx * start.scale, .y = dy * start.scale };
    const end = Point{ .x = from.x + delta.x, .y = from.y + delta.y };
    const magnitude = @max(@abs(delta.x), @abs(delta.y));
    if (!std.math.isFinite(magnitude) or magnitude == 0) return null;

    var current = source;
    var monitor = start;
    const epsilon = 0.00001 / magnitude;
    for (0..@import("config").output_split.max_monitors) |_| {
        if (contains(monitor.device, end)) return monitor.toLayout(end);
        const exit = @min(exitTime(from.x, delta.x, monitor.device.x, monitor.device.width), exitTime(from.y, delta.y, monitor.device.y, monitor.device.height));
        const probe = Point{ .x = from.x + (exit + epsilon) * delta.x, .y = from.y + (exit + epsilon) * delta.y };
        var outputs = source.head.outputs.iterator(.forward);
        while (outputs.next()) |other| {
            if (other == current or !other.isAvailable()) continue;
            const next = Monitor.from(other);
            if (!contains(next.device, probe)) continue;
            current = other;
            monitor = next;
            break;
        } else break;
    }

    if (current != source) return monitor.toLayout(end);
    // Only a physical seam can enter a sibling. Other Heads use the layout.
    if (outputAt(input, layout_end)) |next| {
        if (next.head == source.head) return monitor.toLayout(end);
    }
    return null;
}

/// A nested pointer's normalized position refers to the entire host window.
pub fn nestedAbsolute(input: *Input, pointer: *wlr.Pointer, x: f64, y: f64) ?Point {
    const name = pointer.output_name orelse return null;
    if (!std.math.isFinite(x) or !std.math.isFinite(y)) return null;
    var heads = input.server.heads.iterator(.forward);
    while (heads.next()) |head| {
        if (head.mixed_scales and head.wlr_output.isWl() and std.mem.eql(u8, std.mem.span(name), std.mem.span(head.wlr_output.name))) {
            return normalized(head, x, y);
        }
    }
    return null;
}

fn normalized(head: *Head, x: f64, y: f64) ?Point {
    var width: i32 = 0;
    var height: i32 = 0;
    head.wlr_output.transformedResolution(&width, &height);
    const device = Point{ .x = x * f(width), .y = y * f(height) };
    var nearest: ?Monitor = null;
    var distance = std.math.inf(f64);
    var outputs = head.outputs.iterator(.forward);
    while (outputs.next()) |output| {
        if (!output.isAvailable()) continue;
        const monitor = Monitor.from(output);
        if (contains(monitor.device, device)) return monitor.toLayout(device);
        const box = monitor.device;
        const dx = device.x - std.math.clamp(device.x, f(box.x), f(box.x + box.width));
        const dy = device.y - std.math.clamp(device.y, f(box.y), f(box.y + box.height));
        const squared = dx * dx + dy * dy;
        if (squared < distance) {
            distance = squared;
            nearest = monitor;
        }
    }
    return if (nearest) |monitor| monitor.toLayout(device) else null;
}
