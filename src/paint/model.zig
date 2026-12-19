//! Opaque ARGB canvas and stroke history for Paint. No window-system dependency.
const std = @import("std");

pub const Tool = enum { pencil, eraser };
pub const white: u32 = 0xffffffff;
pub const max_side: u32 = 4096;
pub const max_pixels: usize = 4096 * 1024;
const max_steps = 24;
const history_bytes = 64 * 1024 * 1024;

const Point = struct { x: i32, y: i32 };
const Segment = struct { first: Point, last: Point };
const History = struct {
    canvases: [max_steps][]u32 = undefined,
    len: usize = 0,

    fn clear(self: *History, a: std.mem.Allocator) void {
        for (self.canvases[0..self.len]) |pixels| a.free(pixels);
        self.len = 0;
    }

    fn push(self: *History, a: std.mem.Allocator, limit: usize, pixels: []u32) void {
        if (self.len == limit) {
            a.free(self.canvases[0]);
            for (1..self.len) |i| self.canvases[i - 1] = self.canvases[i];
            self.len -= 1;
        }
        self.canvases[self.len] = pixels;
        self.len += 1;
    }

    fn pop(self: *History) ?[]u32 {
        if (self.len == 0) return null;
        self.len -= 1;
        return self.canvases[self.len];
    }
};

const Stroke = struct {
    before: []u32,
    last: Point,
    color: u32,
    diameter: i32,
    opacity: u8,
    changed: bool = false,
};

pub const Canvas = struct {
    allocator: std.mem.Allocator,
    width: u32,
    height: u32,
    pixels: []u32,
    brush_size: u8 = 1,
    brush_opacity: u8 = 255,
    history_limit: usize,
    undo_stack: History = .{},
    redo_stack: History = .{},
    stroke: ?Stroke = null,

    pub fn init(allocator: std.mem.Allocator, width: u32, height: u32) !Canvas {
        const count = try pixelCount(width, height);
        const pixels = try allocator.alloc(u32, count);
        @memset(pixels, white);
        return .{
            .allocator = allocator,
            .width = width,
            .height = height,
            .pixels = pixels,
            .history_limit = @min(max_steps, history_bytes / (count * @sizeOf(u32))),
        };
    }

    pub fn deinit(self: *Canvas) void {
        if (self.stroke) |s| self.allocator.free(s.before);
        self.undo_stack.clear(self.allocator);
        self.redo_stack.clear(self.allocator);
        self.allocator.free(self.pixels);
        self.* = undefined;
    }

    pub fn sample(self: *const Canvas, x: i32, y: i32) ?u32 {
        const index = self.pixelIndex(x, y) orelse return null;
        return self.pixels[index];
    }

    /// Reserve undo storage before painting any pixel. Size and opacity are
    /// fixed until release, and an overlapping dab does not accumulate opacity.
    pub fn beginStroke(self: *Canvas, x: i32, y: i32, tool: Tool, color: u32) !void {
        self.endStroke();
        const before = try self.allocator.dupe(u32, self.pixels);
        self.stroke = .{
            .before = before,
            .last = .{ .x = x, .y = y },
            .color = if (tool == .eraser) white else color | 0xff000000,
            .diameter = std.math.clamp(self.brush_size, 1, 64),
            .opacity = self.brush_opacity,
        };
        self.dab(x, y);
    }

    pub fn extendStroke(self: *Canvas, x: i32, y: i32) void {
        const s = if (self.stroke) |*active| active else return;
        const previous = s.last;
        s.last = .{ .x = x, .y = y };
        const segment = clip(previous, s.last, @intCast(self.width), @intCast(self.height), @divTrunc(s.diameter, 2)) orelse return;
        self.line(segment);
    }

    pub fn endStroke(self: *Canvas) void {
        const s = self.stroke orelse return;
        self.stroke = null;
        if (s.changed) {
            self.redo_stack.clear(self.allocator);
            self.undo_stack.push(self.allocator, self.history_limit, s.before);
        } else {
            self.allocator.free(s.before);
        }
    }

    pub fn canUndo(self: *const Canvas) bool {
        return self.undo_stack.len > 0 or (if (self.stroke) |s| s.changed else false);
    }

    pub fn canRedo(self: *const Canvas) bool {
        return self.redo_stack.len > 0 and !(if (self.stroke) |s| s.changed else false);
    }

    pub fn undo(self: *Canvas) bool {
        self.endStroke();
        const pixels = self.undo_stack.pop() orelse return false;
        self.redo_stack.push(self.allocator, self.history_limit, self.pixels);
        self.pixels = pixels;
        return true;
    }

    pub fn redo(self: *Canvas) bool {
        self.endStroke();
        const pixels = self.redo_stack.pop() orelse return false;
        self.undo_stack.push(self.allocator, self.history_limit, self.pixels);
        self.pixels = pixels;
        return true;
    }

    fn pixelIndex(self: *const Canvas, x: i32, y: i32) ?usize {
        if (x < 0 or y < 0) return null;
        const ux: u32 = @intCast(x);
        const uy: u32 = @intCast(y);
        if (ux >= self.width or uy >= self.height) return null;
        return @as(usize, uy) * self.width + ux;
    }

    fn dab(self: *Canvas, x: i32, y: i32) void {
        const s = if (self.stroke) |*active| active else return;
        const radius = @divTrunc(s.diameter, 2);
        if (s.opacity == 0 or x < -radius or y < -radius or
            x >= @as(i32, @intCast(self.width)) + radius or
            y >= @as(i32, @intCast(self.height)) + radius) return;

        const even: i32 = if (@rem(s.diameter, 2) == 0) 1 else 0;
        const low = -radius + even;
        var dy = low;
        while (dy <= radius) : (dy += 1) {
            const iy = y + dy;
            if (iy < 0 or iy >= @as(i32, @intCast(self.height))) continue;
            const dy2 = 2 * dy - even;
            var dx = low;
            while (dx <= radius) : (dx += 1) {
                const dx2 = 2 * dx - even;
                if (dx2 * dx2 + dy2 * dy2 > s.diameter * s.diameter) continue;
                const i = self.pixelIndex(x + dx, iy) orelse continue;
                const pixel = blend(s.before[i], s.color, s.opacity);
                if (pixel == self.pixels[i]) continue;
                self.pixels[i] = pixel;
                s.changed = true;
            }
        }
    }

    fn line(self: *Canvas, segment: Segment) void {
        var x = segment.first.x;
        var y = segment.first.y;
        const dx: i32 = @intCast(@abs(segment.last.x - x));
        const dy: i32 = -@as(i32, @intCast(@abs(segment.last.y - y)));
        const sx: i32 = if (x < segment.last.x) 1 else -1;
        const sy: i32 = if (y < segment.last.y) 1 else -1;
        var err = dx + dy;
        while (true) {
            self.dab(x, y);
            if (x == segment.last.x and y == segment.last.y) break;
            const twice = 2 * err;
            if (twice >= dy) {
                err += dy;
                x += sx;
            }
            if (twice <= dx) {
                err += dx;
                y += sy;
            }
        }
    }
};

pub fn pixelCount(width: u32, height: u32) !usize {
    if (width == 0 or height == 0 or width > max_side or height > max_side)
        return error.InvalidCanvasSize;
    const count = @as(usize, width) * height;
    if (count > max_pixels) return error.InvalidCanvasSize;
    return count;
}

fn blend(before: u32, color: u32, opacity: u8) u32 {
    if (opacity == 255) return color;
    const alpha: u32 = opacity;
    var pixel: u32 = 0xff000000;
    inline for (.{ 0, 8, 16 }) |shift| {
        const channel = (((before >> shift) & 255) * (255 - alpha) +
            ((color >> shift) & 255) * alpha + 127) / 255;
        pixel |= channel << shift;
    }
    return pixel;
}

fn clipAxis(origin: f64, delta: f64, low: f64, high: f64, entry: *f64, exit: *f64) bool {
    if (delta == 0) return origin >= low and origin <= high;
    const a = (low - origin) / delta;
    const b = (high - origin) / delta;
    entry.* = @max(entry.*, @min(a, b));
    exit.* = @min(exit.*, @max(a, b));
    return entry.* <= exit.*;
}

fn clip(a: Point, b: Point, width: i32, height: i32, radius: i32) ?Segment {
    // Limit work for pointers outside the drawable area, including a brush
    // whose center is outside but whose edge still touches the canvas.
    const x: f64 = @floatFromInt(a.x);
    const y: f64 = @floatFromInt(a.y);
    const dx: f64 = @floatFromInt(@as(i64, b.x) - a.x);
    const dy: f64 = @floatFromInt(@as(i64, b.y) - a.y);
    const low: f64 = @floatFromInt(-radius);
    const max_x: f64 = @floatFromInt(width - 1 + radius);
    const max_y: f64 = @floatFromInt(height - 1 + radius);
    var entry: f64 = 0;
    var exit: f64 = 1;
    if (!clipAxis(x, dx, low, max_x, &entry, &exit) or
        !clipAxis(y, dy, low, max_y, &entry, &exit)) return null;
    return .{
        .first = .{
            .x = @intFromFloat(@round(std.math.clamp(x + entry * dx, low, max_x))),
            .y = @intFromFloat(@round(std.math.clamp(y + entry * dy, low, max_y))),
        },
        .last = .{
            .x = @intFromFloat(@round(std.math.clamp(x + exit * dx, low, max_x))),
            .y = @intFromFloat(@round(std.math.clamp(y + exit * dy, low, max_y))),
        },
    };
}

test "pencil interpolates both sides and eraser is one history step" {
    const t = std.testing;
    var canvas = try Canvas.init(t.allocator, 7, 7);
    defer canvas.deinit();
    const blue: u32 = 0xff254a91;
    try canvas.beginStroke(0, 6, .pencil, blue);
    canvas.extendStroke(6, 0);
    canvas.endStroke();
    for (0..7) |x| {
        const xi: i32 = @intCast(x);
        try t.expectEqual(blue, canvas.sample(xi, 6 - xi).?);
    }
    try t.expect(canvas.sample(-1, 0) == null and canvas.sample(7, 1) == null);
    try canvas.beginStroke(3, 3, .eraser, blue);
    canvas.endStroke();
    try t.expectEqual(white, canvas.sample(3, 3).?);
    try t.expect(canvas.undo());
    try t.expectEqual(blue, canvas.sample(3, 3).?);
    try t.expect(canvas.undo());
    try t.expectEqual(white, canvas.sample(3, 3).?);
    try t.expect(canvas.redo());
    try t.expectEqual(blue, canvas.sample(3, 3).?);
    try t.expect(canvas.redo());
    try t.expectEqual(white, canvas.sample(3, 3).?);
}

test "overlapping dabs apply opacity once and new strokes clear redo" {
    const t = std.testing;
    var canvas = try Canvas.init(t.allocator, 7, 7);
    defer canvas.deinit();
    canvas.brush_size = 3;
    canvas.brush_opacity = 128;
    try canvas.beginStroke(2, 3, .pencil, 0x00000000);
    canvas.extendStroke(3, 3);
    canvas.extendStroke(2, 3);
    canvas.endStroke();
    try t.expectEqual(@as(u32, 0xff7f7f7f), canvas.sample(2, 3).?);
    try t.expectEqual(@as(u32, 0xff7f7f7f), canvas.sample(4, 3).?);
    try t.expectEqual(white, canvas.sample(5, 3).?);
    try t.expect(canvas.undo());
    try t.expect(canvas.canRedo());
    try canvas.beginStroke(2, 3, .eraser, 0);
    canvas.endStroke();
    try t.expect(canvas.canRedo());
    try canvas.beginStroke(1, 3, .pencil, 0);
    canvas.endStroke();
    try t.expect(!canvas.canRedo());
}

test "off-canvas motion clips without smearing parallel edges" {
    const t = std.testing;
    var canvas = try Canvas.init(t.allocator, 8, 8);
    defer canvas.deinit();
    try canvas.beginStroke(std.math.minInt(i32), 2, .pencil, 0);
    canvas.extendStroke(std.math.maxInt(i32), 2);
    canvas.endStroke();
    try canvas.beginStroke(-100, -2, .pencil, 0);
    canvas.extendStroke(100, -2);
    canvas.endStroke();
    for (0..8) |i| {
        const x: i32 = @intCast(i);
        try t.expectEqual(@as(u32, 0xff000000), canvas.sample(x, 2).?);
        try t.expectEqual(white, canvas.sample(x, 0).?);
    }
}

test "history retains only its bounded number of changes" {
    const t = std.testing;
    var canvas = try Canvas.init(t.allocator, 1, 1);
    defer canvas.deinit();
    for (0..max_steps + 3) |i| {
        try canvas.beginStroke(0, 0, .pencil, @intCast(i));
        canvas.endStroke();
    }
    for (0..max_steps) |_| try t.expect(canvas.undo());
    try t.expect(!canvas.undo());
    try t.expectEqual(@as(u32, 0xff000002), canvas.pixels[0]);
    for (0..max_steps) |_| try t.expect(canvas.redo());
    try t.expect(!canvas.redo());
    try t.expectError(error.InvalidCanvasSize, Canvas.init(t.allocator, 0, 1));
    try t.expectError(error.InvalidCanvasSize, Canvas.init(t.allocator, max_side, max_side));
}
