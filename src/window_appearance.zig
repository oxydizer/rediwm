//! The frame's opacity and loss of brightness and saturation are independent.
//! Host trees decide which leaves belong to a frame and who owns keyboard focus.
const std = @import("std");

pub fn opacity(rule: ?f32, inactive: f32, focused: bool) f32 {
    return (rule orelse 1) * (if (focused) @as(f32, 1) else std.math.clamp(inactive, 0, 1));
}

pub fn eligible(enabled: bool, amount: f32, closing: bool, fullscreen: bool) bool {
    return enabled and amount > 0 and !closing and !fullscreen;
}

pub fn dim(level: f32, peek: f32, spread: f32, amount: f32) f32 {
    const loss = level * (1 - peek) * (1 - spread);
    return std.math.clamp(@round(loss * amount * 255) / 255, 0, 1);
}

test "Classic inactive frame policy, including independent opacity and preview exclusions" {
    for (0..256) |step| {
        const level = @as(f32, @floatFromInt(step)) / 255;
        for (0..64) |bits| {
            const focused = bits & 1 != 0;
            const enabled = bits & 2 != 0;
            const fullscreen = bits & 4 != 0;
            const closing = bits & 8 != 0;
            const peek: f32 = if (bits & 16 != 0) 1 else 0;
            const spread: f32 = if (bits & 32 != 0) 0.5 else 0;
            const old: f32 = if (!enabled or fullscreen or closing or focused) 0 else level;
            const expected = @round(old * (1 - peek) * (1 - spread) * 0.08 * 255) / 255;
            try std.testing.expectEqual(expected, dim(if (eligible(enabled, 0.08, closing, fullscreen) and !focused) level else 0, peek, spread, 0.08));
            try std.testing.expectEqual(if (focused) @as(f32, 0.75) else 0.75 * level, opacity(0.75, level, focused));
        }
    }
}
