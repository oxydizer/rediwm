//! X11 uses integer pixels, even when its rendering factor is fractional.
const std = @import("std");

/// One global X11 density per server lifetime. Match the effective primary
/// exactly by default. The old integer HiDPI mode remains an explicit
/// compatibility policy; a nonzero factor takes precedence over both.
pub fn renderFactor(explicit: f64, legacy_integer: bool, primary: f64, highest: f64) f64 {
    if (explicit != 0) return explicit;
    return if (legacy_integer) @max(1, @ceil(highest)) else @max(1, primary);
}

pub fn resourceManager(buffer: []u8, factor: f64, theme: ?[]const u8) ![]const u8 {
    const dpi = 96 * factor;
    return if (theme) |name|
        std.fmt.bufPrint(buffer, "Xft.dpi:\t{d}\nXcursor.size:\t24\nXcursor.theme:\t{s}\n", .{ dpi, name })
    else
        std.fmt.bufPrint(buffer, "Xft.dpi:\t{d}\nXcursor.size:\t24\n", .{dpi});
}

/// Native Xwayland always receives cursor preferences, even when DPI scaling
/// is not configured. Keep the ordinary scaling-only resource API unchanged.
pub fn nativeCursorResources(buffer: []u8, factor: ?f64, theme: []const u8, size: u32) ![]const u8 {
    if (std.mem.indexOfAny(u8, theme, "\r\n\x00") != null) return error.InvalidCursorTheme;
    return if (factor) |value|
        std.fmt.bufPrint(buffer, "Xft.dpi:\t{d}\nXcursor.size:\t{d}\nXcursor.theme:\t{s}\n", .{ 96 * value, size, theme })
    else
        std.fmt.bufPrint(buffer, "Xcursor.size:\t{d}\nXcursor.theme:\t{s}\n", .{ size, theme });
}

test "native X11 cursor preferences do not depend on configured scaling" {
    var buffer: [256]u8 = undefined;
    try std.testing.expectEqualStrings("Xcursor.size:\t48\nXcursor.theme:\tphinger-cursors-dark-left\n", try nativeCursorResources(&buffer, null, "phinger-cursors-dark-left", 48));
    try std.testing.expectEqualStrings("Xft.dpi:\t192\nXcursor.size:\t48\nXcursor.theme:\tphinger-cursors-dark-left\n", try nativeCursorResources(&buffer, 2, "phinger-cursors-dark-left", 48));
    try std.testing.expectError(error.InvalidCursorTheme, nativeCursorResources(&buffer, null, "one\ntwo", 48));
}

// Round both edges against the combined origin so adjacent X outputs
// share an edge even with a fractional rendering factor.
pub fn outputBox(box: anytype, origin_x: f64, origin_y: f64, factor: f64) @TypeOf(box) {
    const lx: i32 = @intFromFloat(@round((@as(f64, @floatFromInt(box.x)) - origin_x) * factor));
    const ly: i32 = @intFromFloat(@round((@as(f64, @floatFromInt(box.y)) - origin_y) * factor));
    const right: i32 = @intFromFloat(@round((@as(f64, @floatFromInt(box.x + box.width)) - origin_x) * factor));
    const bottom: i32 = @intFromFloat(@round((@as(f64, @floatFromInt(box.y + box.height)) - origin_y) * factor));
    return .{ .x = lx, .y = ly, .width = right - lx, .height = bottom - ly };
}

pub fn surfacePosition(value: i32, factor: f64) i32 {
    return @intFromFloat(@round(@as(f64, @floatFromInt(value)) * factor));
}

// Floor requested sizes so converting the committed size back with ceil does
// not grow a window by one logical pixel on each resize/restore cycle.
pub fn surfaceLength(value: i32, factor: f64) i32 {
    return @intFromFloat(@floor(@as(f64, @floatFromInt(value)) * factor + 1e-9));
}

pub fn worldLength(value: i32, factor: f64) i32 {
    return @intFromFloat(@ceil(@as(f64, @floatFromInt(value)) / factor - 1e-9));
}

/// ICCCM's size increments: `base` and as many whole steps as fit.
pub fn wholeSteps(length: anytype, base: @TypeOf(length), step: @TypeOf(length)) @TypeOf(length) {
    if (step <= 1 or length <= base) return length;
    return base + @divTrunc(length - base, step) * step;
}

pub fn worldFloor(value: i32, factor: f64) i32 {
    return @intFromFloat(@floor(@as(f64, @floatFromInt(value)) / factor + 1e-9));
}

test "fractional X11 sizes round trip without cumulative growth" {
    for (10..41) |tenth| {
        const factor = @as(f64, @floatFromInt(tenth)) / 10;
        for (1..2001) |size| {
            const logical: i32 = @intCast(size);
            try std.testing.expectEqual(logical, worldLength(surfaceLength(logical, factor), factor));
        }
    }
    try std.testing.expectEqual(@as(i32, -3), worldFloor(-3, 1.1));
    try std.testing.expectEqual(@as(i32, -141), surfacePosition(-128, 1.1));
}


test "automatic X11 density follows primary exactly; explicit and legacy overrides preserve policy" {
    const t = std.testing;
    try t.expectEqual(@as(f64, 1.25), renderFactor(0, false, 1.25, 1.5));
    try t.expectEqual(@as(f64, 1.0), renderFactor(0, false, 1, 2.0));
    try t.expectEqual(@as(f64, 2.0), renderFactor(0, true, 1.25, 1.5));
    try t.expectEqual(@as(f64, 1.0), renderFactor(1.0, true, 1.25, 1.5));
    try t.expectEqual(@as(f64, 1.25), renderFactor(1.25, true, 1.5, 2.0));
    try t.expectEqual(@as(f64, 1), renderFactor(0, false, 0, 0));
}
