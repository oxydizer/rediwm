//! Moving a strip's view in Clint, as Classic's `scroll_motion.zig` does: by
//! hand 1:1 with a rubber band past either end, after a release to a column's
//! edge with the speed it had, along the strip while a tile is dragged near the
//! end of its display, and to a newly focused column. Windows are only moved,
//! never resized. Each display showing a frame is the clock for its strip: a
//! view that still moves asks for the next frame, one that rests for none.
const std = @import("std");
const anim = @import("ui").anim;
const rules = @import("desktop_model").strip_motion;
const scroll = @import("scroll_layout.zig");

pub const Source = enum { none, swipe, finger };

/// Two fingers that sent nothing for this long have lifted: their stop event
/// can go elsewhere.
const finger_idle_ms = 400;

pub const Motion = struct {
    /// Fingers are down and the view follows them.
    source: Source = .none,
    /// The view the fingers ask for, before the rubber band.
    raw: f64 = 0,
    velocity: anim.VelocityTracker = .{},
    last_ms: i64 = 0,
    /// Toward `target`.
    glide: anim.Anim = .{},
    target: f64 = 0,
    /// Scrolling along the strip under a drag, in px/s, and when it last did.
    edge: f64 = 0,
    edge_ms: i64 = 0,
    /// A drag scrolled the view and still holds it.
    dragged: bool = false,
    /// The view moved since the windows were placed.
    pending: bool = false,
    /// The next frame of its display carries the last step.
    awaited: bool = false,

    pub fn holds(self: *const Motion) bool {
        return self.source != .none or self.dragged;
    }

    /// The view it is gliding to, when nothing holds it.
    pub fn settlingTo(self: *const Motion) ?f64 {
        return if (self.holds() or !self.glide.active()) null else self.target;
    }

    fn moves(self: *const Motion) bool {
        return self.pending or self.glide.active() or self.edge != 0;
    }

    /// Whether a step waits for no frame.
    pub fn due(self: *const Motion) bool {
        return self.moves() and !self.awaited;
    }

    pub fn begin(self: *Motion, strip: *scroll.Strip, source: Source, now: i64) void {
        // Catch a gliding view where it is.
        if (self.glide.active()) {
            strip.view = self.glide.value(now);
            self.glide.cancel(@floatCast(strip.view));
            self.pending = true;
        }
        self.source = source;
        self.raw = strip.view;
        self.last_ms = now;
        self.velocity.reset();
        self.velocity.push(now, @floatCast(strip.view));
        // A frame that never came must not hold up a new gesture.
        self.awaited = false;
    }

    /// Moves the view by `delta` (positive: toward the strip's end).
    pub fn by(self: *Motion, strip: *scroll.Strip, delta: f64, now: i64) void {
        if (self.source == .none or delta == 0) return;
        self.last_ms = now;
        self.raw += delta;
        strip.view = anim.rubberBand(self.raw, 0, strip.maxView(), @floatFromInt(@max(1, strip.content)));
        self.velocity.push(now, @floatCast(strip.view));
        self.pending = true;
    }

    /// Fingers lifted: glide to a column's edge with the speed they had (none
    /// when canceled). Returns the member to focus, null to keep `focused`.
    pub fn end(self: *Motion, strip: *scroll.Strip, canceled: bool, focused: ?scroll.Key, center: scroll.Center, now: i64) ?scroll.Key {
        if (self.source == .none) return null;
        self.source = .none;
        const released = rules.release(strip, if (canceled) 0 else self.velocity.velocity(now), center);
        self.glideTo(strip, released.target, released.velocity, .camera_pan, now);
        return rules.focusAfter(strip, focused, released, center);
    }

    pub fn quiet(self: *const Motion, now: i64) bool {
        return self.source == .finger and now - self.last_ms > finger_idle_ms;
    }

    fn glideTo(self: *Motion, strip: *scroll.Strip, target: f64, velocity: f64, curve: anim.Target, now: i64) void {
        self.target = target;
        self.pending = true;
        // Reduced motion: the view jumps; a gesture stays 1:1.
        if (!anim.enabled() or anim.speed() <= 0 or anim.reducedMotion() or strip.view == target) {
            strip.view = target;
            self.glide.cancel(@floatCast(target));
            return;
        }
        if (!self.glide.active()) {
            const from: f32 = @floatCast(strip.view);
            self.glide = .{ .from = from, .to = from };
        }
        self.glide.retargetWith(now, @floatCast(target), anim.curveFor(curve), @floatCast(velocity));
    }

    fn stop(self: *Motion, strip: *scroll.Strip, view: f64) void {
        strip.view = view;
        self.glide.cancel(@floatCast(view));
    }

    /// Shows the column of `key`, unless the view is held or already glides to
    /// where that column shows. `glide`: not at once.
    pub fn show(self: *Motion, strip: *scroll.Strip, key: scroll.Key, center: scroll.Center, glide: bool, now: i64) void {
        if (self.holds()) return;
        const at = strip.locate(key) orelse return;
        const drawn = strip.view;
        var moving = glide;
        if (self.settlingTo()) |target| {
            if (rules.endsShowing(strip, at.column, target)) return;
            // From its target, so that the view still rests on a column edge.
            strip.view = std.math.clamp(target, 0, strip.maxView());
            moving = true;
        }
        const target = strip.revealView(key, center);
        strip.view = drawn;
        if (!moving) return self.stop(strip, target);
        if (target != drawn or self.glide.active()) self.glideTo(strip, target, 0, .window_move, now);
    }

    /// With nothing to show the view only stays within the strip.
    pub fn fit(self: *Motion, strip: *scroll.Strip) void {
        if (self.settlingTo()) |target| {
            if (target > strip.maxView()) self.stop(strip, strip.maxView());
        } else if (!self.holds()) strip.clampView();
    }

    /// Before the windows are placed: where the view is by now.
    pub fn step(self: *Motion, strip: *scroll.Strip, now: i64) void {
        if (self.edge != 0) {
            const elapsed = std.math.clamp(@as(f64, @floatFromInt(now - self.edge_ms)) / 1000, 0, 0.05);
            self.edge_ms = now;
            const next = std.math.clamp(strip.view + self.edge * elapsed, 0, strip.maxView());
            // At the end of the strip there is nothing to ask a frame for.
            if (next == strip.view and elapsed != 0) self.edge = 0;
            strip.view = next;
        }
        if (self.glide.active()) {
            if (self.glide.settled(now)) self.stop(strip, self.target) else strip.view = self.glide.value(now);
        }
    }

    /// The windows were placed for a frame. True if it wants that frame shown
    /// before the next step. A frame can take several passes.
    pub fn placed(self: *Motion) bool {
        const moved = self.moves();
        self.pending = false;
        if (moved) self.awaited = true;
        return moved;
    }

    /// Edge scrolling under a drag at `speed`; it holds the view until `drop`.
    pub fn scrollEdge(self: *Motion, strip: *scroll.Strip, speed: f64, now: i64) void {
        if (speed != 0 and self.edge == 0) {
            const end_of = if (speed < 0) strip.view <= 0 else strip.view >= strip.maxView();
            if (end_of) return;
            if (self.glide.active()) self.stop(strip, self.glide.value(now));
            self.edge_ms = now;
            self.awaited = false;
            self.dragged = true;
        }
        self.edge = speed;
    }

    pub fn drop(self: *Motion) void {
        self.edge = 0;
        self.dragged = false;
    }
};

const testing = std.testing;

fn testStrip(columns: usize) !scroll.Strip {
    var strip: scroll.Strip = .{};
    errdefer strip.deinit(testing.allocator);
    var members: [8]scroll.Member = undefined;
    for (members[0..columns], 1..) |*member, id| member.* = .{ .key = .{ .id = id }, .order = id };
    try strip.sync(testing.allocator, members[0..columns], .{ .x = 0, .y = 0, .width = 1000, .height = 600 }, 0, .{});
    strip.view = 0;
    strip.place();
    return strip;
}

test "a swipe follows the fingers, gives way at the end, and glides to an edge" {
    var strip = try testStrip(4);
    defer strip.deinit(testing.allocator);
    var motion: Motion = .{};
    motion.begin(&strip, .swipe, 1000);
    try testing.expect(!motion.due());
    motion.by(&strip, 240, 1010);
    try testing.expectEqual(@as(f64, 240), strip.view);
    try testing.expect(motion.due() and motion.placed());
    // Once per frame, however many events there are.
    motion.by(&strip, 20, 1012);
    try testing.expect(!motion.due());
    motion.awaited = false;
    try testing.expect(motion.due() and motion.placed());
    // Fingers that rest ask for no frame.
    motion.awaited = false;
    try testing.expect(!motion.due() and !motion.placed());
    motion.by(&strip, 2000, 1020);
    try testing.expect(strip.view > strip.maxView() and strip.view < strip.maxView() + 1000);
    // Held for a while and lifted: no speed, the nearest edge, and its column.
    const focus = motion.end(&strip, false, .{ .id = 1 }, .never, 2000);
    try testing.expectEqual(strip.maxView(), motion.target);
    try testing.expect(focus != null and focus.?.id >= 3);
    var now: i64 = 2000;
    var steps: usize = 0;
    while (motion.due()) : (steps += 1) {
        now += 16;
        motion.step(&strip, now);
        if (motion.placed()) motion.awaited = false;
        try testing.expect(steps < 200);
    }
    try testing.expect(steps > 2);
    try testing.expectEqual(strip.maxView(), strip.view);
    try testing.expect(!motion.moves());
}

test "a canceled swipe returns without speed, and a flung one goes on" {
    var strip = try testStrip(6);
    defer strip.deinit(testing.allocator);
    var motion: Motion = .{};
    for ([_]bool{ true, false }) |canceled| {
        motion.stop(&strip, 0);
        motion.begin(&strip, .swipe, 0);
        for (1..8) |i| motion.by(&strip, 25, @intCast(i * 10));
        _ = motion.end(&strip, canceled, .{ .id = 1 }, .never, 71);
        try testing.expectEqual(canceled, motion.target == 0);
    }
}

test "showing a column glides, leaves a gesture alone and lets a fitting glide finish" {
    var strip = try testStrip(6);
    defer strip.deinit(testing.allocator);
    var motion: Motion = .{};
    motion.show(&strip, .{ .id = 4 }, .never, false, 0);
    try testing.expectEqual(@as(f64, 1000), strip.view);
    motion.show(&strip, .{ .id = 1 }, .never, true, 0);
    try testing.expectEqual(@as(f64, 1000), strip.view);
    try testing.expectEqual(@as(?f64, 0), motion.settlingTo());
    // Its neighbor shows there as well.
    motion.show(&strip, .{ .id = 2 }, .never, true, 0);
    try testing.expectEqual(@as(?f64, 0), motion.settlingTo());
    // Caught by a gesture halfway; focus moves nothing meanwhile.
    motion.begin(&strip, .finger, 40);
    const caught = strip.view;
    try testing.expect(caught > 0 and caught < 1000);
    motion.show(&strip, .{ .id = 6 }, .never, true, 45);
    try testing.expectEqual(caught, strip.view);
    try testing.expect(!motion.quiet(100) and motion.quiet(1000));
}

test "scrolling under a drag stops at the end and holds the view until the drop" {
    var strip = try testStrip(4);
    defer strip.deinit(testing.allocator);
    var motion: Motion = .{};
    motion.scrollEdge(&strip, -800, 0);
    try testing.expect(!motion.due() and !motion.holds());
    motion.scrollEdge(&strip, 800, 0);
    var now: i64 = 0;
    while (motion.due()) {
        now += 20;
        motion.step(&strip, now);
        if (motion.placed()) motion.awaited = false;
        try testing.expect(now < 5000);
    }
    try testing.expectEqual(strip.maxView(), strip.view);
    try testing.expect(motion.holds());
    motion.drop();
    try testing.expect(!motion.holds());
}
