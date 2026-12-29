//! The Files main content admission and integer-offset adapter. It is not a
//! second momentum engine. All launch, decay and timing live in AppKit.
const std = @import("std");

pub const Exclusions = struct {
    unavailable: bool = false,
    nonfolder: bool = false,
    modifiers: bool = false,
    selection: bool = false,
    drag: bool = false,
    menu: bool = false,
    preview: bool = false,
    scrollbar: bool = false,
    wheel: bool = false,
    layout: bool = false,
    search: bool = false,
    terminal: bool = false,

    pub fn any(self: Exclusions) bool {
        inline for (@typeInfo(Exclusions).@"struct".field_names) |field|
            if (@field(self, field)) return true;
        return false;
    }
};

/// All state which gives the main vertical viewport its identity. Offset is
/// deliberately not included: active scroll and an admitted tick change it.
pub const View = struct {
    revision: u64,
    snapshot: usize,
    request: u64,
    tab: usize,
    w: i32,
    h: i32,
    scale: i32,
    titlebar: i32,
    left: i32,
    right: i32,
    top: i32,
    bottom: i32,
    max_y: i32,
    horizontal: f64,
    row_height: i32,
    columns: i32,
    list: bool,

    pub fn admits(self: View, x: f64, y: f64, offset: i32, excluded: Exclusions) bool {
        // Scope.offset is f32 in the shared ABI lease; every accepted
        // integral offset must be exactly representable, even in huge lists.
        return !excluded.any() and std.math.isFinite(x) and std.math.isFinite(y) and
            std.math.isFinite(self.horizontal) and self.max_y > 0 and self.max_y <= (1 << 24) and
            offset >= 0 and offset <= self.max_y and
            x >= @as(f64, @floatFromInt(self.left)) and x < @as(f64, @floatFromInt(self.right)) and
            y >= @as(f64, @floatFromInt(self.top)) and y < @as(f64, @floatFromInt(self.bottom));
    }
};

/// Exact structural comparison, not a hash or the stable address of App.
pub const Tracker = struct {
    view: ?View = null,
    generation: u64 = 0,

    pub fn observe(self: *Tracker, current: ?View) ?u64 {
        if (self.view == null and current == null) return null;
        if (self.view == null or current == null or !std.meta.eql(self.view.?, current.?)) {
            self.view = current;
            self.generation +%= 1;
        }
        return if (current != null) self.generation else null;
    }
};

/// The real Files scroll offset is integral. Accumulate fractional coast
/// deltas instead of rounding each tick (which introduces visible drift).
/// Round the final remainder once. No fractional residual outlives its coast.
pub const Pixels = struct {
    residual: f64 = 0,

    pub fn clear(self: *Pixels) void {
        self.residual = 0;
    }

    pub fn take(self: *Pixels, delta: f64, final: bool) i32 {
        if (!std.math.isFinite(delta) or @abs(delta) > 4096) {
            self.clear();
            return 0;
        }
        self.residual += delta;
        const pixels: i32 = @intFromFloat(if (final) @round(self.residual) else @trunc(self.residual));
        self.residual -= @floatFromInt(pixels);
        if (final) self.clear();
        return pixels;
    }
};

pub const Step = struct { offset: i32, clipped: bool };

pub fn applyStep(offset: i32, max_y: i32, delta: i32) Step {
    const raw = @as(i64, offset) + delta;
    const next: i32 = @intCast(std.math.clamp(raw, 0, @as(i64, @max(0, max_y))));
    return .{ .offset = next, .clipped = raw != next };
}

pub const fixture: View = .{
    .revision = 1,
    .snapshot = 42,
    .request = 2,
    .tab = 5,
    .w = 1000,
    .h = 640,
    .scale = 1,
    .titlebar = 42,
    .left = 208,
    .right = 986,
    .top = 100,
    .bottom = 600,
    .max_y = 2000,
    .horizontal = 0,
    .row_height = 32,
    .columns = 1,
    .list = true,
};

test "only main file rows admit physical scroll, not sidebar, header, bar or footer" {
    const t = std.testing;
    try t.expect(fixture.admits(400, 300, 100, .{}));
    for ([_][2]f64{ .{ 207, 300 }, .{ 986, 300 }, .{ 400, 99 }, .{ 400, 600 } }) |point|
        try t.expect(!fixture.admits(point[0], point[1], 100, .{}));
    inline for (@typeInfo(Exclusions).@"struct".field_names) |field| {
        var prohibited: Exclusions = .{};
        @field(prohibited, field) = true;
        try t.expect(!fixture.admits(400, 300, 100, prohibited));
    }
    var too_large = fixture;
    too_large.max_y = (1 << 24) + 1;
    try t.expect(!too_large.admits(400, 300, 100, .{}));
}

test "same viewport generation holds only across admitted offsets, not replacement or relayout" {
    const t = std.testing;
    var tracker: Tracker = .{};
    const first_generation = tracker.observe(fixture).?;
    try t.expectEqual(first_generation, tracker.observe(fixture).?);
    var changed = fixture;
    changed.revision += 1;
    const second = tracker.observe(changed).?;
    try t.expect(first_generation != second);
    changed.tab += 1;
    const third = tracker.observe(changed).?;
    try t.expect(second != third);
    changed.right -= 1;
    const fourth = tracker.observe(changed).?;
    try t.expect(third != fourth);
    try t.expectEqual(@as(?u64, null), tracker.observe(null));
    try t.expect(fourth != tracker.observe(changed).?);
}

test "fractional coast accumulates without per-frame drift, final and bounds" {
    const t = std.testing;
    for ([_]f64{ 1, -1 }) |sign| {
        var p: Pixels = .{};
        var total: i32 = 0;
        for ([_]f64{ 0.4, 0.4, 0.4, 0.4, 0.4 }, 0..) |delta, i|
            total += p.take(delta * sign, i == 4);
        try t.expectEqual(@as(i32, @intFromFloat(2 * sign)), total);
        try t.expectEqual(@as(f64, 0), p.residual);
        try t.expectEqual(@as(i32, 0), p.take(0.3 * sign, false));
        p.clear();
        try t.expectEqual(@as(i32, 0), p.take(0.3 * sign, true));
    }
    try t.expectEqual(Step{ .offset = 20, .clipped = true }, applyStep(19, 20, 3));
    try t.expectEqual(Step{ .offset = 0, .clipped = true }, applyStep(1, 20, -3));
    try t.expectEqual(Step{ .offset = 14, .clipped = false }, applyStep(10, 20, 4));
}
