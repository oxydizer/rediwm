//! Clockwise determinate ring sweep in radians, starting at twelve o'clock.
//! A null arc leaves only the track. Hosts handle unknown progress separately.
const std = @import("std");
const ProgressArc = @This();

pub const start = -std.math.pi / 2.0;
end: f64,

pub fn fromFraction(fraction: f64) ?ProgressArc {
    return sweep(std.math.clamp(fraction, 0, 1));
}

/// Report percentages are already bounded by the host.
pub fn fromPercent(percent: i8) ?ProgressArc {
    return sweep(@as(f64, @floatFromInt(percent)) / 100.0);
}

fn sweep(amount: f64) ?ProgressArc {
    if (!(amount > 0)) return null;
    return .{ .end = start + amount * (2.0 * std.math.pi) };
}

test "empty, quarter and full rings agree for fractions and reports" {
    try std.testing.expect(fromFraction(-0.1) == null);
    try std.testing.expect(fromFraction(0) == null);
    try std.testing.expect(fromPercent(0) == null);
    try std.testing.expectEqual(@as(f64, 0), fromPercent(25).?.end);
    try std.testing.expectEqual(@as(f64, 1.5 * std.math.pi), fromFraction(1.2).?.end);
    for (1..101) |percent| {
        const fraction = @as(f64, @floatFromInt(percent)) / 100;
        try std.testing.expectEqual(fromFraction(fraction).?.end, fromPercent(@intCast(percent)).?.end);
    }
}
