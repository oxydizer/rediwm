//! Value mapping and thumb placement for horizontal sliders.
const std = @import("std");

/// The range is ordered: min <= max. A nonpositive step is continuous.
pub const Range = struct {
    min: f32,
    max: f32,
    step: f32 = 0,

    /// Position of a value on the full track, from 0 to 1.
    pub fn fraction(self: Range, value: f32) f32 {
        return if (self.max > self.min) std.math.clamp((value - self.min) / (self.max - self.min), 0, 1) else 0;
    }

    /// Clamp a finite value, then snap to the nearest step measured from min.
    pub fn snap(self: Range, value: f32) f32 {
        const clamped = std.math.clamp(value, self.min, self.max);
        if (self.step <= 0) return clamped;
        const steps = @round((clamped - self.min) / self.step);
        return std.math.clamp(self.min + steps * self.step, self.min, self.max);
    }

    /// Map a pointer to a value before step snapping. Magnetic stops capture
    /// the nearest point strictly within four logical pixels.
    pub fn pointerValue(self: Range, x: f32, track_x: f32, width: f32, stops: []const f32) f32 {
        const at = if (width > 0) std.math.clamp((x - track_x) / width, 0, 1) else 0;
        const raw = self.min + at * (self.max - self.min);
        var value = raw;
        if (width > 0 and self.max > self.min) {
            var distance = 4 * (self.max - self.min) / width;
            for (stops) |point| {
                if (point < self.min or point > self.max) continue;
                const delta = @abs(raw - point);
                if (delta < distance) {
                    distance = delta;
                    value = point;
                }
            }
        }
        return value;
    }
};

/// Flat thumb's left edge relative to the track origin.
pub fn flatThumbOffset(fill_width: f32, track_width: f32, thumb_width: f32, keep_inside: bool) f32 {
    const offset = fill_width - thumb_width / 2;
    return if (keep_inside) std.math.clamp(offset, 0, @max(0, track_width - thumb_width)) else offset;
}

/// Shaded thumb's center. The caller fits the diameter inside the track
/// with room for a one-pixel inset at each end.
pub fn shadedThumbCenter(at: f32, track_width: f32, radius: f32) f32 {
    return std.math.clamp(at * track_width, radius + 1, track_width - radius - 1);
}

test "fraction and step snapping respect the range" {
    const range: Range = .{ .min = -5, .max = 5, .step = 2 };
    try std.testing.expectEqual(0, range.fraction(-9));
    try std.testing.expectEqual(0.5, range.fraction(0));
    try std.testing.expectEqual(1, range.fraction(9));
    try std.testing.expectEqual(-5, range.snap(-9));
    try std.testing.expectEqual(1, range.snap(0));
    try std.testing.expectEqual(5, range.snap(9));
    try std.testing.expectEqual(0.25, (Range{ .min = -1, .max = 1 }).snap(0.25));
    try std.testing.expectEqual(0, (Range{ .min = 5, .max = 5 }).fraction(5));
}

test "pointer mapping preserves the track origin and magnetic capture" {
    const range: Range = .{ .min = 0, .max = 100 };
    const stops: []const f32 = &.{ -1, 49, 50, 54, 101 };
    try std.testing.expectEqual(0, range.pointerValue(9, 10, 100, stops));
    try std.testing.expectEqual(100, range.pointerValue(111, 10, 100, stops));
    try std.testing.expectEqual(50, range.pointerValue(61, 10, 100, stops));
    try std.testing.expectEqual(50, range.pointerValue(62, 10, 100, stops));
    try std.testing.expectEqual(58, range.pointerValue(68, 10, 100, stops));
    try std.testing.expectEqual(0, range.pointerValue(50, 10, 0, stops));
}

test "thumb endpoints preserve each painter's inset" {
    try std.testing.expectEqual(-5, flatThumbOffset(0, 100, 10, false));
    try std.testing.expectEqual(0, flatThumbOffset(0, 100, 10, true));
    try std.testing.expectEqual(90, flatThumbOffset(100, 100, 10, true));
    try std.testing.expectEqual(6, shadedThumbCenter(0, 100, 5));
    try std.testing.expectEqual(50, shadedThumbCenter(0.5, 100, 5));
    try std.testing.expectEqual(94, shadedThumbCenter(1, 100, 5));
}
