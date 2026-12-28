//! Geometry for circular switcher cards. Angles start at twelve o'clock and
//! increase clockwise. Both curved edges are exact, analytic circular arcs.
const std = @import("std");
const SectorSpec = @import("../scene_sector.zig").Spec;

pub const Sector = struct {
    x: i32,
    y: i32,
    width: i32,
    height: i32,
    /// Relative to the bounding box. The circle's center can be outside it.
    arc: SectorSpec,
};

pub const page_size = 8;

pub fn slotCount(total: usize, page: usize) usize {
    return @min(page_size, total -| (page *| page_size));
}

pub fn slotAngle(group: usize, slots: usize) f64 {
    return @as(f64, @floatFromInt(group % page_size)) * (2 * std.math.pi) / @as(f64, @floatFromInt(slots));
}

pub fn stackDepth(member: usize, count: usize, front: usize) usize {
    return (member + count - front) % count;
}

/// The hub appears first and is the last thing to fade on close.
pub fn hubFade(appear: f64) f32 {
    return @floatCast(std.math.clamp(appear / 0.3, 0, 1));
}

pub const inSector = contains;

pub const CardPlacement = struct {
    sector: Sector,
    depth: f64,
    progress: f64,
};

/// One sampled circular presentation. Both the scene writer and hit test use
/// the same state and sector geometry. A future backend may retain this value
/// with its published scene revision instead of sampling a different clock.
pub const Frame = struct {
    size: i32,
    page: usize,
    slots: usize,
    arc: f64,
    selected_group: usize,
    rotation: f64,
    expand: f64,
    growth: f64,

    pub fn init(size: i32, group_count: usize, page: usize, selected_group: usize, rotation: f64, expand: f64, appear: f64) Frame {
        const slots = slotCount(group_count, page);
        return .{
            .size = size,
            .page = page,
            .slots = slots,
            .arc = span(slots),
            .selected_group = selected_group,
            .rotation = rotation,
            .expand = expand,
            .growth = cardGrowth(appear),
        };
    }

    /// Hidden groups and the fourth or later card in a stack are absent
    /// from both paint and input even if their old tree still exists.
    pub fn place(self: Frame, group: usize, depth: f64) ?CardPlacement {
        if (self.slots == 0 or group / page_size != self.page or group % page_size >= self.slots or !(depth < 3)) return null;
        const angle = slotAngle(group, self.slots) - self.rotation;
        const progress = if (group == self.selected_group) self.expand else 0;
        return .{
            .sector = makeSector(self.size, angle, self.arc, depth, progress, self.growth),
            .depth = depth,
            .progress = progress,
        };
    }
};

/// The hub appears first, before the card grows out of it. Preserve Classic's
/// existing opening/closing curve and sampling cadence.
pub fn cardGrowth(appear: f64) f64 {
    return std.math.clamp((appear - 0.15) / 0.85, 0, 1);
}

/// The exact analytic sector written to the projection clip also owns the
/// selection boundary. Keep Classic's angular tolerance at the radial edges.
pub fn contains(sector: Sector, lx: f64, ly: f64) bool {
    const dx = lx - @as(f64, @floatFromInt(sector.x)) - sector.arc.center[0];
    const dy = ly - @as(f64, @floatFromInt(sector.y)) - sector.arc.center[1];
    const radius = @sqrt(dx * dx + dy * dy);
    if (radius < sector.arc.radii[0] or radius > sector.arc.radii[1] or radius == 0) return false;
    const dot = (dx / radius) * sector.arc.axis[0] + (dy / radius) * sector.arc.axis[1];
    return dot >= sector.arc.half_angle[0] - 1e-9;
}

/// Stable input identity for overlapping sectors: frontmost depth wins;
/// coincident depth keeps the original MRU order, exactly as Classic.
pub const Hit = struct {
    index: ?usize = null,
    depth: f64 = std.math.inf(f64),

    pub fn consider(self: *Hit, frame: Frame, group: usize, depth: f64, index: usize, lx: f64, ly: f64) void {
        if (depth >= self.depth) return;
        const card = frame.place(group, depth) orelse return;
        if (!contains(card.sector, lx, ly)) return;
        self.index = index;
        self.depth = depth;
    }
};

pub fn diameter(width: i32, height: i32) i32 {
    return @min(720, width - 32, height - 32);
}

pub fn span(group_count: usize) f64 {
    const slot = 2 * std.math.pi / @as(f64, @floatFromInt(@max(4, group_count)));
    return slot - @min(0.045, slot * 0.12);
}

/// `progress` is 0 for a group's ordinary idle stack (a thin 14px cascade)
/// rising to 1 while the switcher eases the *selected* group open, so its
/// windows fan out far enough to read individually. Callers pass 0 for any
/// group that is not currently selected. `depth` is fractional while a card
/// is sliding to a new stack slot (`Switcher.Card.stack`); callers pass a
/// whole number for an otherwise-idle card. `growth` is 1 once the switcher's
/// open/close animation has settled; below that it shrinks the sector's
/// outer radius toward `inner` so the card reads as still emerging from (or
/// collapsing into) the hub. `growth >= 1` takes the exact pre-existing path
/// so resting geometry is bit-for-bit unchanged.
pub fn makeSector(size: i32, angle: f64, arc: f64, depth: f64, progress: f64, growth: f64) Sector {
    const center = @as(f64, @floatFromInt(size)) / 2;
    const step = 14 + 46 * std.math.clamp(progress, 0, 1);
    const offset = @min(depth, 2) * step;
    const inner = @as(f64, @floatFromInt(size)) * 0.18 + offset;
    const full_outer = center - 36 + offset;
    const outer = if (growth >= 1) full_outer else inner + (full_outer - inner) * @max(growth, 0);
    const axis: [2]f64 = .{ @sin(angle), -@cos(angle) };
    const half: [2]f64 = .{ @cos(arc / 2), @sin(arc / 2) };
    var left: f64 = std.math.inf(f64);
    var top: f64 = std.math.inf(f64);
    var right: f64 = -std.math.inf(f64);
    var bottom: f64 = -std.math.inf(f64);
    // Exact bounds come from the four arc endpoints and any cardinal extrema
    // inside the angular span. Sampling a polygon would cut off the curve's peak.
    const angles = [_]f64{ angle - arc / 2, angle + arc / 2, 0, std.math.pi / 2.0, std.math.pi, std.math.pi * 1.5 };
    for (angles, 0..) |each, i| {
        const sx = @sin(each);
        const sy = -@cos(each);
        if (i >= 2 and sx * axis[0] + sy * axis[1] < half[0] - 1e-12) continue;
        for ([_]f64{ inner, outer }) |radius| {
            const px = center + sx * radius;
            const py = center + sy * radius;
            left = @min(left, px);
            top = @min(top, py);
            right = @max(right, px);
            bottom = @max(bottom, py);
        }
    }
    const x: i32 = @intFromFloat(@floor(left) - 1);
    const y: i32 = @intFromFloat(@floor(top) - 1);
    const width = @as(i32, @intFromFloat(@ceil(right) + 1)) - x;
    const height = @as(i32, @intFromFloat(@ceil(bottom) + 1)) - y;
    return .{
        .x = x,
        .y = y,
        .width = width,
        .height = height,
        .arc = .{
            .center = .{ center - @as(f64, @floatFromInt(x)), center - @as(f64, @floatFromInt(y)) },
            .radii = .{ inner, outer },
            .axis = axis,
            .half_angle = half,
        },
    };
}

/// Fit the full window width to the outer arc. Its top starts at that rim;
/// natural-height content extends toward the hub, which may hide its bottom.
/// This stays constant through rotation, unlike an upright bounding-box crop.
pub fn previewHeight(sector: Sector, aspect: f64) f64 {
    const arc = 2 * std.math.atan2(sector.arc.half_angle[1], sector.arc.half_angle[0]);
    return sector.arc.radii[1] * arc / aspect;
}

test {
    _ = @import("layout_tests.zig");
}

test "Classic circle paging, stack order, opening stages and sector hit" {
    try std.testing.expectEqual(@as(usize, 8), slotCount(10, 0));
    try std.testing.expectEqual(@as(usize, 2), slotCount(10, 1));
    try std.testing.expectEqual(@as(f64, std.math.pi), slotAngle(9, 2));
    try std.testing.expectEqual(@as(usize, 2), stackDepth(0, 3, 1));
    try std.testing.expectEqual(@as(f64, 0), cardGrowth(0.15));
    try std.testing.expectEqual(@as(f32, 1), hubFade(0.3));
    const sector = makeSector(720, 0, span(8), 0, 0, 1);
    try std.testing.expect(inSector(sector, 360, 100));
    try std.testing.expect(!inSector(sector, 360, 360));
}
