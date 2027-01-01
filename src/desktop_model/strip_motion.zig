//! What a swipe does to a scrolling strip's view: the direction it moves,
//! where a release lands and which member it focuses, and whether a later
//! reveal may stop the glide. Hosts own the input, the clock, the measured
//! speed and the animation. A `strip` is a `scroll_layout.Strip`.
const std = @import("std");

/// How far a release carries the view, in seconds of its speed: about what
/// a deceleration of 0.997 per millisecond covers.
pub const projection_s = 0.3;

/// The part of a pointer motion (dx, dy) that runs along the strip, as a
/// view change at `scale`: content follows the fingers.
pub fn viewDelta(horizontal: bool, dx: f64, dy: f64, scale: f64) f64 {
    return -(if (horizontal) dx else dy) / scale;
}

/// Scrolling under a drag at `at` along a display that is `length` long, in
/// px/s: none in the middle, faster the nearer either end.
pub fn edgeSpeed(length: f64, at: f64) f64 {
    const zone = std.math.clamp(length / 12, 32, 120);
    const depth = std.math.clamp(if (at < zone) -(zone - at) / zone else if (at > length - zone) (at - (length - zone)) / zone else 0, -1, 1);
    return 1600 * depth * @abs(depth);
}

pub const Release = struct {
    /// The view to settle on, and the speed to start toward it with.
    target: f64,
    velocity: f64,
    /// The column that view shows; none on an empty strip.
    column: ?usize,
};

/// Fingers lifted while the view moved at `velocity` px/s (0 when canceled):
/// settle on the column edge nearest where that speed would carry it.
pub fn release(strip: anytype, velocity: f64, center: anytype) Release {
    const snap = strip.snapView(strip.view + velocity * projection_s, center) orelse
        return .{ .target = std.math.clamp(strip.view, 0, strip.maxView()), .velocity = 0, .column = null };
    return .{ .target = snap.view, .velocity = velocity, .column = snap.column };
}

/// The member to focus for `released`, or null to keep `focused` (an
/// optional key): its column shows at the settled view. Otherwise the member
/// of the settled column nearest it. Centering always, focus must be a column
/// the settled view centers, or the next reveal would move the view again.
pub fn focusAfter(strip: anytype, focused: anytype, released: Release, center: anytype) @TypeOf(focused) {
    const column = released.column orelse return null;
    if (focused) |key| if (strip.locate(key)) |at| {
        if (if (center == .always) strip.revealView(key, center) == released.target else strip.columnCovers(at.column, released.target)) return null;
    };
    return strip.memberNear(column, if (focused) |key| strip.rectangle(key) else null);
}

/// Whether a view settling on `target` already ends with `column` in view, so
/// revealing it must not stop the glide between columns.
pub fn endsShowing(strip: anytype, column: usize, target: f64) bool {
    return target <= strip.maxView() and strip.columnCovers(column, target);
}

const testing = std.testing;

/// Columns 100 long, two to a view; member `n` is alone in column `n`.
const TestStrip = struct {
    view: f64 = 0,
    columns: usize = 4,

    const Center = enum { never, always };

    fn maxView(strip: TestStrip) f64 {
        return @floatFromInt(strip.columns * 100 -| 200);
    }
    fn snapView(strip: TestStrip, projected: f64, _: Center) ?struct { view: f64, column: usize } {
        if (strip.columns == 0) return null;
        const view = std.math.clamp(@round(projected / 100) * 100, 0, strip.maxView());
        return .{ .view = view, .column = @intFromFloat(view / 100) };
    }
    fn locate(strip: TestStrip, key: u32) ?struct { column: usize } {
        return if (key < strip.columns) .{ .column = key } else null;
    }
    fn revealView(_: TestStrip, key: u32, _: Center) f64 {
        return @as(f64, @floatFromInt(key)) * 100;
    }
    fn columnCovers(_: TestStrip, column: usize, view: f64) bool {
        const start = @as(f64, @floatFromInt(column)) * 100;
        return start >= view and start + 100 <= view + 200;
    }
    fn rectangle(_: TestStrip, key: u32) ?u32 {
        return key;
    }
    fn memberNear(_: TestStrip, column: usize, _: ?u32) ?u32 {
        return @intCast(column);
    }
};

test "a release carries the view by its speed, and a canceled one does not" {
    const strip: TestStrip = .{ .view = 20 };
    try testing.expectEqual(Release{ .target = 200, .velocity = 500, .column = 2 }, release(strip, 500, .never));
    try testing.expectEqual(Release{ .target = 0, .velocity = 0, .column = 0 }, release(strip, 0, .never));
    const empty: TestStrip = .{ .view = -30, .columns = 0 };
    try testing.expectEqual(Release{ .target = 0, .velocity = 0, .column = null }, release(empty, -900, .never));
}

test "a drag scrolls only near either end, and fastest at the very end" {
    try testing.expectEqual(@as(f64, 0), edgeSpeed(1200, 600));
    try testing.expectEqual(@as(f64, -1600), edgeSpeed(1200, 0));
    try testing.expectEqual(@as(f64, 400), edgeSpeed(1200, 1150));
    try testing.expectEqual(@as(f64, 1600), edgeSpeed(1200, 1300));
}

test "focus stays while its column shows, and otherwise follows the view" {
    const strip: TestStrip = .{};
    const settled: Release = .{ .target = 100, .velocity = 0, .column = 1 };
    try testing.expectEqual(@as(?u32, null), focusAfter(strip, @as(?u32, 2), settled, .never));
    try testing.expectEqual(@as(?u32, 1), focusAfter(strip, @as(?u32, 2), settled, .always));
    try testing.expectEqual(@as(?u32, 1), focusAfter(strip, @as(?u32, 0), settled, .never));
    try testing.expectEqual(@as(?u32, 1), focusAfter(strip, @as(?u32, null), settled, .never));
    try testing.expectEqual(@as(?u32, null), focusAfter(strip, @as(?u32, 0), .{ .target = 0, .velocity = 0, .column = null }, .never));
}

test "a reveal lets a glide finish only where it shows the column" {
    const strip: TestStrip = .{};
    try testing.expect(endsShowing(strip, 1, 100));
    try testing.expect(!endsShowing(strip, 0, 100));
    // The strip shrank under the glide.
    try testing.expect(!endsShowing(strip, 3, 300));
}
