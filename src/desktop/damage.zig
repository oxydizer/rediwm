//! Logical-pixel damage, accumulated until a buffer is drawn. Each reusable
//! buffer keeps its own copy so alternating buffers never revive stale pixels.
const std = @import("std");
pub const Rect = @import("grid.zig").Rect;
/// Corner radius of the selection band (at most; App shrinks it for tiny bands).
pub const rubberband_radius = 4;

pub const Damage = struct {
    full: bool = true,
    rects: [64]Rect = undefined,
    len: usize = 0,

    pub fn clear(self: *Damage) void {
        self.full = false;
        self.len = 0;
    }

    pub fn all(self: *Damage) void {
        self.full = true;
        self.len = 0;
    }

    pub fn add(self: *Damage, rect: Rect) void {
        if (self.full or rect.w <= 0 or rect.h <= 0) return;
        // Containment is common when several pointer events arrive before the
        // next frame. Avoid coalescing intersecting strips into a large box:
        // the unchanged middle of a rubberband must remain undamaged.
        var i: usize = 0;
        while (i < self.len) {
            if (contains(self.rects[i], rect)) return;
            if (contains(rect, self.rects[i])) {
                self.len -= 1;
                self.rects[i] = self.rects[self.len];
            } else i += 1;
        }
        if (self.len == self.rects.len) return self.all();
        self.rects[self.len] = rect;
        self.len += 1;
    }

    pub fn accumulate(self: *Damage, other: *const Damage) void {
        if (other.full) return self.all();
        for (other.rects[0..other.len]) |rect| self.add(rect);
    }

    pub fn intersects(self: *const Damage, rect: Rect) bool {
        if (self.full) return true;
        for (self.rects[0..self.len]) |damaged| if (damaged.intersects(rect)) return true;
        return false;
    }

    /// Cairo strokes straddle the rectangle edge. Damage the changed fill and
    /// both old/new antialiased outlines, retaining the identical inner fill.
    /// The band's corners are rounded (`rubberband_radius`), so a corner that
    /// moves inside the other band also changes pixels within that fill.
    pub fn rubberband(self: *Damage, old: ?Rect, new: ?Rect) void {
        if (old != null and new != null and std.meta.eql(old.?, new.?)) return;
        if (old) |area| self.subtract(expand(area, 1), if (new) |next_area| expand(next_area, -1) else null);
        if (new) |area| self.subtract(expand(area, 1), if (old) |previous| expand(previous, -1) else null);
        if (old) |area| self.corners(expand(area, 1));
        if (new) |area| self.corners(expand(area, 1));
    }

    fn corners(self: *Damage, rect: Rect) void {
        // The arc plus its outline and antialiasing, clamped for small bands.
        const size = @min(rubberband_radius + 2, @divTrunc(rect.w + 1, 2), @divTrunc(rect.h + 1, 2));
        if (size <= 0) return;
        self.add(.{ .x = rect.x, .y = rect.y, .w = size, .h = size });
        self.add(.{ .x = rect.x + rect.w - size, .y = rect.y, .w = size, .h = size });
        self.add(.{ .x = rect.x, .y = rect.y + rect.h - size, .w = size, .h = size });
        self.add(.{ .x = rect.x + rect.w - size, .y = rect.y + rect.h - size, .w = size, .h = size });
    }

    fn subtract(self: *Damage, rect: Rect, retained: ?Rect) void {
        const keep = retained orelse return self.add(rect);
        if (keep.w <= 0 or keep.h <= 0 or !rect.intersects(keep)) return self.add(rect);
        const left = @max(rect.x, keep.x);
        const top = @max(rect.y, keep.y);
        const right = @min(rect.x + rect.w, keep.x + keep.w);
        const bottom = @min(rect.y + rect.h, keep.y + keep.h);
        self.add(.{ .x = rect.x, .y = rect.y, .w = rect.w, .h = top - rect.y });
        self.add(.{ .x = rect.x, .y = bottom, .w = rect.w, .h = rect.y + rect.h - bottom });
        self.add(.{ .x = rect.x, .y = top, .w = left - rect.x, .h = bottom - top });
        self.add(.{ .x = right, .y = top, .w = rect.x + rect.w - right, .h = bottom - top });
    }
};

pub fn expand(rect: Rect, amount: i32) Rect {
    return .{ .x = rect.x - amount, .y = rect.y - amount, .w = rect.w + 2 * amount, .h = rect.h + 2 * amount };
}

fn contains(outer: Rect, inner: Rect) bool {
    return outer.x <= inner.x and outer.y <= inner.y and outer.x + outer.w >= inner.x + inner.w and outer.y + outer.h >= inner.y + inner.h;
}

test "rubberband damage keeps unchanged fill and includes old and new edges" {
    var damage = Damage{};
    damage.clear();
    damage.rubberband(.{ .x = 10, .y = 10, .w = 100, .h = 100 }, .{ .x = 10, .y = 10, .w = 120, .h = 120 });
    try std.testing.expect(!damage.full);
    try std.testing.expect(!damage.intersects(.{ .x = 30, .y = 30, .w = 50, .h = 50 }));
    try std.testing.expect(damage.intersects(.{ .x = 109, .y = 40, .w = 2, .h = 2 }));
    try std.testing.expect(damage.intersects(.{ .x = 129, .y = 40, .w = 2, .h = 2 }));
    try std.testing.expect(damage.intersects(.{ .x = 119, .y = 40, .w = 2, .h = 2 }));
    damage.clear();
    damage.rubberband(.{ .x = 10, .y = 10, .w = 100, .h = 100 }, null);
    try std.testing.expect(damage.intersects(.{ .x = 30, .y = 30, .w = 50, .h = 50 }));
}

test "a shrinking rubberband damages its rounded corners inside the old fill" {
    var damage = Damage{};
    damage.clear();
    // Old band contains the new one; the new top-left corner lies in the old fill.
    damage.rubberband(.{ .x = 0, .y = 0, .w = 200, .h = 200 }, .{ .x = 50, .y = 50, .w = 100, .h = 100 });
    try std.testing.expect(damage.intersects(.{ .x = 51, .y = 51, .w = 1, .h = 1 }));
    try std.testing.expect(damage.intersects(.{ .x = 148, .y = 148, .w = 1, .h = 1 }));
    // The middle of the retained fill stays undamaged.
    try std.testing.expect(!damage.intersects(.{ .x = 90, .y = 90, .w = 20, .h = 20 }));
}

test "buffer damage accumulates intervening frames and overflow falls back to full" {
    var older = Damage{};
    var frame = Damage{};
    older.clear();
    frame.clear();
    older.add(.{ .x = 0, .y = 0, .w = 5, .h = 5 });
    frame.add(.{ .x = 10, .y = 0, .w = 5, .h = 5 });
    older.accumulate(&frame);
    try std.testing.expect(older.intersects(.{ .x = 0, .y = 0, .w = 1, .h = 1 }));
    try std.testing.expect(older.intersects(.{ .x = 10, .y = 0, .w = 1, .h = 1 }));
    for (0..65) |i| older.add(.{ .x = @intCast(i * 10), .y = 10, .w = 1, .h = 1 });
    try std.testing.expect(older.full);
}
