//! AppKit combines a logical client header and content in one raster buffer.
//! The device row at their shared edge must belong to exactly one painter.
//! Keep logical surface geometry unchanged; use the same partition for the
//! two transforms and for partial damage in a recycled buffer.
const std = @import("std");

fn number(value: i32) f64 {
    return @floatFromInt(value);
}

pub const Rect = struct { x: i32, y: i32, w: i32, h: i32 };

pub const Partition = struct {
    header: i32,
    body: i32,
    pixels: i32,
    seam: i32,

    pub fn init(header: i32, body: i32, pixels: i32) ?Partition {
        if (header < 0 or body <= 0 or pixels <= 0 or
            @as(i64, header) + body > std.math.maxInt(i32)) return null;
        if (header != 0 and pixels < 2) return null;
        const seam = if (header == 0) 0 else std.math.clamp(
            @as(i32, @intFromFloat(@round(number(header) * number(pixels) / number(header + body)))),
            1,
            pixels - 1,
        );
        return .{ .header = header, .body = body, .pixels = pixels, .seam = seam };
    }

    /// Logical titlebar dimensions are retained for painting/hit testing.
    pub fn headerScale(self: Partition) f64 {
        return if (self.header == 0) 1 else number(self.seam) / number(self.header);
    }

    pub fn bodyScale(self: Partition) f64 {
        return number(self.pixels - self.seam) / number(self.body);
    }

    /// Exact shared edge for damage too: do not floor one side and ceil the
    /// other side of an independently scaled logical seam.
    pub fn edgeY(self: Partition, logical: i32) f64 {
        if (logical <= 0) return 0;
        if (logical >= self.header + self.body) return number(self.pixels);
        if (logical == self.header) return number(self.seam);
        if (logical < self.header) return number(logical) * self.headerScale();
        return number(self.seam) + number(logical - self.header) * self.bodyScale();
    }

    /// One projection for local repaint and Wayland buffer damage.
    pub fn damageRect(self: Partition, logical_w: i32, device_w: i32, rect: Rect) ?Rect {
        if (logical_w <= 0 or device_w <= 0 or rect.w <= 0 or rect.h <= 0) return null;
        const sx = number(device_w) / number(logical_w);
        const x0 = @max(0, @floor(number(rect.x) * sx));
        const x1 = @min(number(device_w), @ceil(number(rect.x +| rect.w) * sx));
        const y0 = @floor(self.edgeY(rect.y));
        const y1 = @ceil(self.edgeY(rect.y +| rect.h));
        if (x1 <= x0 or y1 <= y0) return null;
        return .{ .x = @intFromFloat(x0), .y = @intFromFloat(y0), .w = @intFromFloat(x1 - x0), .h = @intFromFloat(y1 - y0) };
    }
};

test "raster partition uses one integer seam and exact end edges" {
    const t = std.testing;
    const p = Partition.init(42, 641, 854).?;
    try t.expectEqual(@as(i32, 53), p.seam);
    try t.expectEqual(@as(f64, 53), p.edgeY(42));
    try t.expectEqual(@as(f64, 0), p.edgeY(0));
    try t.expectEqual(@as(f64, 854), p.edgeY(683));
    try t.expectEqual(@as(f64, 854), p.edgeY(700));
    try t.expectEqual(@as(f64, 0), p.edgeY(-10));
    try t.expect(p.edgeY(41) < p.edgeY(42) and p.edgeY(43) > p.edgeY(42));
    const header_damage = p.damageRect(48, 60, .{ .x = 0, .y = 41, .w = 48, .h = 1 }).?;
    const body_damage = p.damageRect(48, 60, .{ .x = 0, .y = 42, .w = 48, .h = 1 }).?;
    try t.expectEqual(p.seam, header_damage.y + header_damage.h);
    try t.expectEqual(p.seam, body_damage.y);
    try t.expectEqual(@as(i32, 60), body_damage.w);
    try t.expect(p.damageRect(48, 60, .{ .x = -20, .y = 42, .w = 2, .h = 1 }) == null);

    const whole = Partition.init(0, 641, 801).?;
    try t.expectEqual(@as(i32, 0), whole.seam);
    try t.expectEqual(@as(f64, 801), whole.edgeY(641));
    try t.expectEqual(whole.bodyScale(), 801.0 / 641.0);
    try t.expect(Partition.init(1, 1, 1) == null);
    try t.expect(Partition.init(0, 0, 2) == null);
}
