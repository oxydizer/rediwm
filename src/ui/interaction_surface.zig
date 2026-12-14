//! Query-driven interaction state shared by retained and hand-laid UI.
//! Hosts own hit-testing and button enumeration; the surface retains no
//! widget pointers, region collection, or allocated storage.

const std = @import("std");
const button_widget = @import("widgets/button.zig");
const theme = @import("theme.zig");
const paint_mod = @import("paint.zig");

pub const Rect = button_widget.Rect;
pub const ProximitySample = button_widget.ProximitySample;

pub const Role = enum {
    button,
    interactive,
    passive,
};

/// A point-query result supplied by the host's own hit-testing implementation.
pub const Hit = struct {
    id: u64,
    rect: Rect,
    clip: Rect,
    role: Role,
    enabled: bool = true,
};

/// The last known visible bounds for an interaction target.
/// This is a damage snapshot, not an authoritative geometry reference.
pub const Target = struct {
    id: u64,
    rect: Rect,
};

pub const Change = struct {
    previous: ?Target,
    current: ?Target,
    hover_changed: bool,

    pub fn changed(self: Change) bool {
        return self.hover_changed;
    }
};

/// Allocation-free interaction state. The host performs hit-testing and
/// enumerates only the buttons relevant to its own proximity sampling.
pub const Surface = struct {
    hovered: ?Target = null,

    /// Applies the host's point-query result. The host is responsible for
    /// returning the topmost hit at the supplied pointer position.
    ///
    /// The cached rectangle is clipped to the visible portion. When the same
    /// ID moves, its snapshot is refreshed, but geometry invalidation remains
    /// the host's responsibility.
    pub fn pointerMotion(self: *Surface, hit: ?Hit) Change {
        const previous = self.hovered;
        const current = targetFromHit(hit);
        self.hovered = current;

        return .{
            .previous = previous,
            .current = current,
            .hover_changed = !sameTargetId(previous, current),
        };
    }

    /// Clears the hover target and returns its last visible rectangle so the
    /// host can invalidate it.
    pub fn pointerLeave(self: *Surface) Change {
        const previous = self.hovered;
        self.hovered = null;
        return .{
            .previous = previous,
            .current = null,
            .hover_changed = previous != null,
        };
    }
};

fn targetFromHit(hit: ?Hit) ?Target {
    const value = hit orelse return null;
    if (!value.enabled or value.role == .passive) return null;

    const visible = button_widget.intersectRect(value.rect, value.clip);
    if (visible.w <= 0 or visible.h <= 0) return null;

    return .{ .id = value.id, .rect = visible };
}

fn sameTargetId(first: ?Target, second: ?Target) bool {
    if (first) |left| {
        if (second) |right| return left.id == right.id;
    }
    return first == null and second == null;
}

/// Samples a button using the shared widget geometry, suppressing changes
/// beyond the configured glow reach. All out-of-reach positions produce the
/// same inactive sample, so distant pointer motion cannot dirty every button.
pub fn sampleButtonProximity(
    rect: Rect,
    pointer_x: f32,
    pointer_y: f32,
    clip: Rect,
    reach: f32,
) ProximitySample {
    const inactive = ProximitySample{
        .distance = std.math.inf(f32),
        .x = 0,
        .y = 0,
    };
    if (reach <= 0) return inactive;

    const sample = button_widget.sampleProximity(rect, pointer_x, pointer_y, clip);
    return if (sample.distance <= reach) sample else inactive;
}

/// The sample a control keeps whenever it is not lit.
pub const inactive_sample: ProximitySample = .{
    .distance = std.math.inf(f32),
    .x = 0,
    .y = 0,
};

/// The glow surface of one hand-laid control: the box its edge light
/// follows, the corner radius that light is painted with, whether the
/// control is eligible right now, the visible bounds the sample respects
/// (null keeps the whole box) and the sample its painter last consumed.
/// Hand-laid hosts re-derive rect, radius, eligibility and clip at each
/// paint; the sample is what pointer motion compares against.
pub const GlowEntry = struct {
    rect: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    radius: f32 = 0,
    enabled: bool = true,
    clip: ?Rect = null,
    sample: ProximitySample = inactive_sample,
};

/// Exact-comparison invariant: `sampleButtonProximity` collapses every
/// position beyond glow reach to the one canonical inactive sample, so
/// out-of-reach motion compares equal and never repaints. Movement within
/// reach intentionally changes the distance and the box-local coordinates;
/// that change is what drives the repaint that follows the pointer.
fn sameSample(first: ProximitySample, second: ProximitySample) bool {
    return first.distance == second.distance and first.x == second.x and first.y == second.y;
}

/// Samples `entry`'s control for `pointer` (logical, popup-local; null once
/// the pointer has left), storing the result and returning it. A missing
/// pointer, a disabled control or an invisible glow keep the inactive
/// sample, so motion under a disabled glow can never request a repaint.
pub fn glowEntrySample(entry: *GlowEntry, pointer: ?[2]f32) ProximitySample {
    const p = pointer orelse {
        entry.sample = inactive_sample;
        return entry.sample;
    };
    if (!entry.enabled or !button_widget.proximityGlowVisible(theme.global)) {
        entry.sample = inactive_sample;
        return entry.sample;
    }
    entry.sample = sampleButtonProximity(entry.rect, p[0], p[1], entry.clip orelse entry.rect, theme.global.border_glow_reach);
    return entry.sample;
}

/// Resamples every entry against `pointer` and returns true only when a
/// stored sample changed. The host repaints then; its paint sites call
/// `glowEntrySample` again, so the painted glow always follows current
/// geometry even after a scroll, expansion or asynchronous relayout.
pub fn resampleGlow(entries: []GlowEntry, pointer: ?[2]f32) bool {
    var changed = false;
    for (entries) |*entry| {
        const before = entry.sample;
        _ = glowEntrySample(entry, pointer);
        if (!sameSample(before, entry.sample)) changed = true;
    }
    return changed;
}

/// Paints one hand-laid control's edge light above its background, from
/// the sample `glowEntrySample` returned at its paint site. A sample
/// beyond reach paints nothing; `paintProximityGlowAt` itself decides
/// whether the theme shows a glow at all. The Cairo hosts (the tray menu)
/// keep their own path through `cairo.drawProximityGlow`.
pub fn paintGlow(renderer: *paint_mod.Renderer, surface: Rect, radius: f32, sample: ProximitySample) void {
    if (sample.distance >= std.math.inf(f32)) return;
    button_widget.paintProximityGlowAt(renderer, surface, radius, sample.distance, sample.x, sample.y);
}

test "surface stores the host hit and returns visible damage bounds" {
    var surface: Surface = .{};
    const change = surface.pointerMotion(.{
        .id = 7,
        .rect = .{ .x = 10, .y = 10, .w = 40, .h = 30 },
        .clip = .{ .x = 20, .y = 15, .w = 20, .h = 10 },
        .role = .interactive,
    });

    try std.testing.expect(change.hover_changed);
    try std.testing.expectEqual(@as(?u64, 7), surface.hovered.?.id);
    try std.testing.expectEqual(Rect{
        .x = 20, .y = 15, .w = 20, .h = 10,
    }, change.current.?.rect);
}

test "surface rejects disabled passive and fully clipped hits" {
    var surface: Surface = .{};

    const bounds = Rect{ .x = 0, .y = 0, .w = 20, .h = 20 };
    const disabled = surface.pointerMotion(.{
        .id = 1, .rect = bounds, .clip = bounds,
        .role = .interactive, .enabled = false,
    });
    try std.testing.expect(disabled.current == null);

    const passive = surface.pointerMotion(.{
        .id = 2, .rect = bounds, .clip = bounds, .role = .passive,
    });
    try std.testing.expect(passive.current == null);

    const clipped = surface.pointerMotion(.{
        .id = 3,
        .rect = bounds,
        .clip = .{ .x = 30, .y = 30, .w = 10, .h = 10 },
        .role = .interactive,
    });
    try std.testing.expect(clipped.current == null);
    try std.testing.expect(surface.hovered == null);
}

test "surface reports old and new targets when hover changes" {
    var surface: Surface = .{};
    const first = Rect{ .x = 0, .y = 0, .w = 10, .h = 10 };
    const second = Rect{ .x = 20, .y = 0, .w = 10, .h = 10 };

    _ = surface.pointerMotion(.{
        .id = 1, .rect = first, .clip = first, .role = .interactive,
    });
    const change = surface.pointerMotion(.{
        .id = 2, .rect = second, .clip = second, .role = .interactive,
    });

    try std.testing.expect(change.hover_changed);
    try std.testing.expectEqual(@as(?u64, 1), change.previous.?.id);
    try std.testing.expectEqual(first, change.previous.?.rect);
    try std.testing.expectEqual(@as(?u64, 2), change.current.?.id);
    try std.testing.expectEqual(second, change.current.?.rect);
}

test "same target refreshes its damage snapshot without a hover transition" {
    var surface: Surface = .{};
    const first = Rect{ .x = 0, .y = 0, .w = 10, .h = 10 };
    const moved = Rect{ .x = 5, .y = 0, .w = 10, .h = 10 };

    _ = surface.pointerMotion(.{
        .id = 9, .rect = first, .clip = first, .role = .interactive,
    });
    const change = surface.pointerMotion(.{
        .id = 9, .rect = moved, .clip = moved, .role = .interactive,
    });

    try std.testing.expect(!change.hover_changed);
    try std.testing.expectEqual(first, change.previous.?.rect);
    try std.testing.expectEqual(moved, change.current.?.rect);
    try std.testing.expectEqual(moved, surface.hovered.?.rect);
}

test "pointer leave returns the previous target for invalidation" {
    var surface: Surface = .{};
    const bounds = Rect{ .x = 4, .y = 5, .w = 20, .h = 10 };

    _ = surface.pointerMotion(.{
        .id = 12, .rect = bounds, .clip = bounds, .role = .button,
    });
    const change = surface.pointerLeave();

    try std.testing.expect(change.hover_changed);
    try std.testing.expectEqual(@as(?u64, 12), change.previous.?.id);
    try std.testing.expectEqual(bounds, change.previous.?.rect);
    try std.testing.expect(change.current == null);
    try std.testing.expect(surface.hovered == null);

    const repeated = surface.pointerLeave();
    try std.testing.expect(!repeated.hover_changed);
}

test "proximity sampling reuses button geometry and respects glow reach" {
    const rect = Rect{ .x = 20, .y = 10, .w = 40, .h = 20 };
    const clip = Rect{ .x = 30, .y = 15, .w = 20, .h = 10 };

    const near = sampleButtonProximity(rect, 30, 10, clip, 5);
    try std.testing.expectEqual(@as(f32, 5), near.distance);
    try std.testing.expectEqual(@as(f32, 10), near.x);
    try std.testing.expectEqual(@as(f32, 0), near.y);

    const outside = sampleButtonProximity(rect, 30, 10, clip, 4);
    try std.testing.expect(std.math.isInf(outside.distance));

    const no_reach = sampleButtonProximity(rect, 30, 10, clip, 0);
    try std.testing.expect(std.math.isInf(no_reach.distance));
}

test "all pointer positions beyond glow reach produce the same inactive sample" {
    const rect = Rect{ .x = 0, .y = 0, .w = 20, .h = 20 };

    const first = sampleButtonProximity(rect, 100, 10, rect, 56);
    const second = sampleButtonProximity(rect, 500, 300, rect, 56);

    try std.testing.expect(std.math.isInf(first.distance));
    try std.testing.expectEqual(first, second);
}

test "glow entries follow the pointer within reach and compare equal outside it" {
    var entries = [_]GlowEntry{
        .{ .rect = .{ .x = 10, .y = 10, .w = 40, .h = 20 }, .radius = 5 },
        .{ .rect = .{ .x = 10, .y = 50, .w = 40, .h = 20 }, .radius = 5 },
    };

    // Entry into reach repaints; movement inside the same control repaints.
    try std.testing.expect(resampleGlow(&entries, .{ 60, 20 }));
    try std.testing.expect(resampleGlow(&entries, .{ 30, 20 }));
    try std.testing.expect(!resampleGlow(&entries, .{ 30, 20 }));
    // The nearest edge lights with a box-local sample.
    try std.testing.expectEqual(@as(f32, 20), entries[0].sample.x);
    try std.testing.expectEqual(@as(f32, 10), entries[0].sample.y);
    try std.testing.expectEqual(@as(f32, 0), entries[0].sample.distance);

    // Beyond reach every position is the same inactive sample: no repaint.
    try std.testing.expect(resampleGlow(&entries, .{ 300, 300 }));
    try std.testing.expect(std.math.isInf(entries[0].sample.distance));
    try std.testing.expect(!resampleGlow(&entries, .{ 340, 320 }));
    try std.testing.expect(!resampleGlow(&entries, .{ 20, 500 }));

    // An adjacent control beyond the reach of the first lights alone.
    entries[1].rect = .{ .x = 10, .y = 150, .w = 40, .h = 20 };
    try std.testing.expect(resampleGlow(&entries, .{ 30, 152 }));
    try std.testing.expect(std.math.isInf(entries[0].sample.distance));
    try std.testing.expectEqual(@as(f32, 0), entries[1].sample.distance);

    // Leave clears a lit glow exactly once.
    try std.testing.expect(resampleGlow(&entries, null));
    try std.testing.expect(std.math.isInf(entries[1].sample.distance));
    try std.testing.expect(!resampleGlow(&entries, null));

    // Disabled controls never light.
    entries[0].enabled = false;
    try std.testing.expect(!resampleGlow(&entries, .{ 30, 20 }));
    try std.testing.expect(std.math.isInf(entries[0].sample.distance));
}

test "resampleGlow never reports changes while the glow is invisible" {
    var entries = [_]GlowEntry{.{ .rect = .{ .x = 0, .y = 0, .w = 40, .h = 20 } }};
    const saved = theme.global;
    defer theme.global = saved;

    theme.global.button_hover_glow_enabled = false;
    try std.testing.expect(!resampleGlow(&entries, .{ 20, 10 }));
    try std.testing.expect(std.math.isInf(entries[0].sample.distance));

    theme.global = saved;
    theme.global.border_glow[3] = 0;
    try std.testing.expect(!resampleGlow(&entries, .{ 20, 10 }));
    theme.global = saved;
    theme.global.border_glow_reach = 0;
    try std.testing.expect(!resampleGlow(&entries, .{ 20, 10 }));
    theme.global = saved;

    // A lit sample under the enabled glow resets once when it turns off.
    try std.testing.expect(resampleGlow(&entries, .{ 20, 10 }));
    theme.global.button_hover_glow_enabled = false;
    try std.testing.expect(resampleGlow(&entries, .{ 20, 10 }));
    try std.testing.expect(std.math.isInf(entries[0].sample.distance));
    try std.testing.expect(!resampleGlow(&entries, .{ 25, 12 }));
    theme.global = saved;
}

test "clipped glow entries stay inactive outside the visible clip" {
    var entries = [_]GlowEntry{.{ .rect = .{ .x = 10, .y = 10, .w = 40, .h = 20 } }};
    entries[0].clip = .{ .x = 0, .y = 40, .w = 368, .h = 100 };

    // The control is fully outside the clip: no motion inside it repaints.
    try std.testing.expect(!resampleGlow(&entries, .{ 30, 20 }));
    try std.testing.expect(std.math.isInf(entries[0].sample.distance));

    // Partially visible: only the visible edge lights, from pointer
    // distance to the clipped box, never the hidden one.
    entries[0].rect = .{ .x = 10, .y = 30, .w = 40, .h = 20 };
    try std.testing.expect(resampleGlow(&entries, .{ 30, 20 }));
    try std.testing.expectEqual(@as(f32, 20), entries[0].sample.distance);
}
