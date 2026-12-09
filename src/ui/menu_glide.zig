//! Dropdown and context-menu highlight. It fades in on the row under the
//! pointer and, while it is still visible, glides to the next row on the
//! start menu's curves (`start_glide`, `start_glide_fade`).
//!
//! Positions are row indexes, not pixels, so a scrolled list keeps the
//! highlight on its item. The caller maps `frame` to a rect when it paints.
//! `follow` samples once per loop and says whether what would be drawn
//! changed, so a resting menu repaints nothing and, once `animating` is
//! false, needs no timer.
const std = @import("std");
const anim = @import("anim.zig");

/// What one paint draws: a fractional row and an opacity.
pub const Frame = struct { pos: f32 = 0, alpha: f32 = 0 };

/// Below this the highlight is gone: the next one appears where the pointer
/// is rather than gliding out of the old row.
const visible_alpha: f32 = 0.01;

pub const Glide = struct {
    pos: anim.Anim = .{},
    alpha: anim.Anim = .{ .property = .opacity },
    target: ?usize = null,
    /// What the last `step` sampled, which the caller paints and damages.
    frame: Frame = .{},

    /// Points the highlight at `row`, or fades it out for null (a disabled
    /// row, or a menu that stayed open with nothing highlighted). Cheap to
    /// call every loop: only a changed target starts anything.
    pub fn setTarget(self: *Glide, now_ms: i64, row: ?usize) void {
        if (std.meta.eql(self.target, row)) return;
        self.target = row;
        const fade = anim.curveFor(.start_glide_fade);
        const index = row orelse return self.alpha.retargetTo(now_ms, 0, fade);
        const pos: f32 = @floatFromInt(index);
        // Appear in place; only glide if the highlight is still visible.
        if (self.alpha.value(now_ms) <= visible_alpha) {
            self.pos.cancel(pos);
        } else {
            self.pos.retargetTo(now_ms, pos, anim.curveFor(.start_glide));
        }
        self.alpha.retargetTo(now_ms, 1, fade);
    }

    /// Samples the glide, snapped to the raster. `row_q` is one device pixel
    /// in rows. True when what would be drawn changed; moving an invisible
    /// highlight is not a change.
    pub fn step(self: *Glide, now_ms: i64, row_q: f32) bool {
        const next: Frame = .{
            .pos = quantised(self.pos, now_ms, row_q),
            .alpha = quantised(self.alpha, now_ms, anim.rasterAlphaQuantum()),
        };
        const drawn = self.frame.alpha > 0 or next.alpha > 0;
        const changed = drawn and !std.meta.eql(next, self.frame);
        self.frame = next;
        return changed;
    }

    /// Retargets, then samples. `pitch` is one row in pixels and `scale` the
    /// output scale, so the sample lands on device pixels.
    pub fn follow(self: *Glide, now_ms: i64, row: ?usize, pitch: f32, scale: f32) bool {
        self.setTarget(now_ms, row);
        const quantum = if (pitch > 0) anim.rasterPixelQuantum(scale) / pitch else 1;
        return self.step(now_ms, quantum);
    }

    /// Whether the position or opacity is still in flight at `now_ms`.
    pub fn animating(self: Glide, now_ms: i64) bool {
        return !self.pos.settled(now_ms) or !self.alpha.settled(now_ms);
    }

    /// Forgets the highlight. A menu that closed does this instead of fading:
    /// the popup is already gone.
    pub fn reset(self: *Glide) void {
        self.* = .{};
    }

    /// Rests on `row` at full opacity, for a menu restored already open.
    pub fn snap(self: *Glide, row: usize) void {
        const pos: f32 = @floatFromInt(row);
        self.target = row;
        self.pos.cancel(pos);
        self.alpha.cancel(1);
        self.frame = .{ .pos = pos, .alpha = 1 };
    }
};

/// The two rows a fractional position sits between, and how far toward the next.
pub const Ends = struct { index: usize = 0, next: usize = 0, fraction: f32 = 0 };

pub fn ends(count: usize, pos: f32) Ends {
    if (count == 0) return .{};
    const last: f32 = @floatFromInt(count - 1);
    const clamped = std.math.clamp(pos, 0, last);
    const index: usize = @intFromFloat(@floor(clamped));
    return .{
        .index = index,
        .next = @min(index + 1, count - 1),
        .fraction = clamped - @as(f32, @floatFromInt(index)),
    };
}

/// In flight, snapped to `quantum`; at rest, the exact endpoint.
fn quantised(animation: anim.Anim, now_ms: i64, quantum: f32) f32 {
    const value = animation.value(now_ms);
    return if (animation.settled(now_ms)) value else @round(value / quantum) * quantum;
}

test "the highlight appears in place and fades in without moving" {
    const before = anim.currentSettings();
    defer anim.applySettings(before);
    anim.applySettings(.{ .reduced_motion = .off });

    var glide: Glide = .{};
    glide.setTarget(1000, 3);
    // Nothing is drawn until the fade has started.
    try std.testing.expect(!glide.step(1000, 0.1));
    try std.testing.expectEqual(@as(f32, 0), glide.frame.alpha);
    try std.testing.expect(glide.animating(1000));
    try std.testing.expect(glide.step(1040, 0.1));
    try std.testing.expect(glide.frame.alpha > 0 and glide.frame.alpha < 1);
    try std.testing.expectEqual(@as(f32, 3), glide.frame.pos);
    try std.testing.expect(glide.step(3000, 0.1));
    try std.testing.expectEqual(@as(f32, 1), glide.frame.alpha);
    try std.testing.expect(!glide.animating(3000));
}

test "a visible highlight glides between rows, then rests without repainting" {
    const before = anim.currentSettings();
    defer anim.applySettings(before);
    anim.applySettings(.{ .reduced_motion = .off });

    var glide: Glide = .{};
    glide.setTarget(1000, 0);
    _ = glide.step(3000, 0.01);
    glide.setTarget(3000, 3);
    try std.testing.expect(glide.step(3060, 0.01));
    try std.testing.expect(glide.frame.pos > 0 and glide.frame.pos < 3);
    try std.testing.expectEqual(@as(f32, 1), glide.frame.alpha);
    try std.testing.expect(glide.animating(3060));
    try std.testing.expect(glide.step(6000, 0.01));
    try std.testing.expectEqual(@as(f32, 3), glide.frame.pos);
    try std.testing.expect(!glide.animating(6000));
    try std.testing.expect(!glide.step(6500, 0.01));
    glide.setTarget(7000, 3);
    try std.testing.expect(!glide.animating(7000));
}

test "a cleared row fades out in place and the next highlight appears where the pointer is" {
    const before = anim.currentSettings();
    defer anim.applySettings(before);
    anim.applySettings(.{ .reduced_motion = .off });

    var glide: Glide = .{};
    glide.setTarget(1000, 1);
    _ = glide.step(3000, 0.1);
    glide.setTarget(3000, null);
    try std.testing.expect(glide.step(3060, 0.1));
    try std.testing.expect(glide.frame.alpha < 1);
    try std.testing.expectEqual(@as(f32, 1), glide.frame.pos);
    try std.testing.expect(glide.step(6000, 0.1));
    try std.testing.expectEqual(@as(f32, 0), glide.frame.alpha);
    try std.testing.expect(!glide.animating(6000));
    glide.setTarget(7000, 4);
    try std.testing.expect(!glide.step(7000, 0.1));
    try std.testing.expectEqual(@as(f32, 4), glide.frame.pos);
}

test "with animations off the highlight snaps" {
    const before = anim.currentSettings();
    defer anim.applySettings(before);
    anim.applySettings(.{ .enabled = false, .reduced_motion = .off });

    var glide: Glide = .{};
    glide.setTarget(1000, 0);
    try std.testing.expect(glide.step(1000, 0.1));
    try std.testing.expectEqual(@as(f32, 1), glide.frame.alpha);
    try std.testing.expect(!glide.animating(1000));
    glide.setTarget(1000, 2);
    try std.testing.expect(glide.step(1000, 0.1));
    try std.testing.expectEqual(@as(f32, 2), glide.frame.pos);
}

test "ends clamps a fractional row onto the list" {
    try std.testing.expectEqual(@as(usize, 0), ends(0, 3).index);
    const mid = ends(4, 1.25);
    try std.testing.expectEqual(@as(usize, 1), mid.index);
    try std.testing.expectEqual(@as(usize, 2), mid.next);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), mid.fraction, 0.001);
    try std.testing.expectEqual(@as(usize, 3), ends(4, 9).index);
    try std.testing.expectEqual(@as(f32, 0), ends(4, 9).fraction);
}
