//! Owned opaque-region snapshots, in wl_surface-local logical coordinates.
//! NULL represents the empty region. Never inspect or sample client pixels here.
const std = @import("std");
const c = @import("native_scene");
const Region = c.pixman_region32_t;
const alloc = std.heap.c_allocator;

pub fn clone(region: ?*const Region) error{OutOfMemory}!?*Region {
    const source = region orelse return null;
    if (c.pixman_region32_not_empty(source) == 0) return null;
    const result = try alloc.create(Region);
    c.pixman_region32_init(result);
    errdefer drop(result);
    if (c.pixman_region32_copy(result, source) == 0) return error.OutOfMemory;
    return result;
}

pub fn drop(region: ?*Region) void {
    const owned = region orelse return;
    c.pixman_region32_fini(owned);
    alloc.destroy(owned);
}

pub fn same(a: ?*const Region, b: ?*const Region) bool {
    if (a == null or b == null) return a == b;
    return c.pixman_region32_equal(a.?, b.?) != 0;
}

pub fn replace(target: *[*c]Region, owned: ?*Region) bool {
    const previous: ?*Region = target.*;
    const changed = !same(previous, owned);
    target.* = owned;
    drop(previous);
    return changed;
}

pub const Coverage = enum { empty, partial, full };

pub fn coverage(region: ?*const Region, width: i32, height: i32) Coverage {
    const value = region orelse return .empty;
    if (width <= 0 or height <= 0) return .partial;
    // No client-supplied coordinate addition or narrowing. The validated
    // committed surface dimensions define the entire surface-local rectangle.
    const box: c.pixman_box32_t = .{ .x1 = 0, .y1 = 0, .x2 = width, .y2 = height };
    return if (c.pixman_region32_contains_rectangle(value, &box) == c.PIXMAN_REGION_IN) .full else .partial;
}

// Only for the strip-resize visual backing hint. A fractional viewport can
// round one logical pixel wider than its declared opaque right edge. This
// is not full opacity for scanout or occlusion. The backing still starts
// outside the actual child's bounds, so the edge itself is not painted.
pub fn coversSeamBody(region: ?*const Region, width: i32, height: i32) bool {
    if (coverage(region, width, height) == .full) return true;
    return width > 1 and coverage(region, width - 1, height) == .full;
}

// A previously qualified, size-changing content body can commit its viewport
// before the new pixels/opaque region. Only a complete anchored rectangle
// across the unchanged axis establishes coverage; holes, irregular shapes
// and empty declarations cannot authorize backing. This is visual-only,
// and must never be used for occlusion, input or direct scanout.
pub const SeamExtent = struct { width: i32, height: i32 };

pub fn seamBackingExtent(region: ?*Region, width: i32, height: i32, horizontal: bool) ?SeamExtent {
    if (width <= 0 or height <= 0) return null;
    if (coversSeamBody(region, width, height)) return .{ .width = width, .height = height };
    const value = region orelse return null;
    const extents = c.pixman_region32_extents(value);
    if (extents == null) return null;
    const end = if (horizontal) extents.*.x2 else extents.*.y2;
    if (end <= 0 or end >= (if (horizontal) width else height)) return null;
    const known: SeamExtent = .{
        .width = if (horizontal) end else width,
        .height = if (horizontal) height else end,
    };
    if (coverage(region, known.width, known.height) != .full) return null;
    return known;
}

test "seam backing follows an anchored opaque extent without admitting holes" {
    var value: Region = undefined;
    c.pixman_region32_init_rect(&value, 0, 0, 497, 902);
    defer c.pixman_region32_fini(&value);
    try std.testing.expectEqual(SeamExtent{ .width = 497, .height = 902 }, seamBackingExtent(&value, 593, 902, true).?);
    try std.testing.expect(seamBackingExtent(&value, 593, 902, false) == null);
    try std.testing.expect(seamBackingExtent(null, 593, 902, true) == null);
    var hole: Region = undefined;
    c.pixman_region32_init_rect(&hole, 200, 400, 3, 3);
    defer c.pixman_region32_fini(&hole);
    try std.testing.expect(c.pixman_region32_subtract(&value, &value, &hole) != 0);
    try std.testing.expect(seamBackingExtent(&value, 593, 902, true) == null);
}

test "seam body tolerates only the trailing one-pixel opacity discrepancy" {
    var value: Region = undefined;
    c.pixman_region32_init_rect(&value, 0, 0, 752, 902);
    defer c.pixman_region32_fini(&value);
    try std.testing.expect(coversSeamBody(&value, 752, 902));
    try std.testing.expect(coversSeamBody(&value, 753, 902));
    try std.testing.expectEqual(Coverage.partial, coverage(&value, 753, 902));
    try std.testing.expect(!coversSeamBody(&value, 754, 902));
    try std.testing.expect(!coversSeamBody(&value, 752, 903));
    try std.testing.expect(!coversSeamBody(null, 753, 902));
    var hole: Region = undefined;
    c.pixman_region32_init_rect(&hole, 300, 400, 1, 1);
    defer c.pixman_region32_fini(&hole);
    try std.testing.expect(c.pixman_region32_subtract(&value, &value, &hole) != 0);
    try std.testing.expect(!coversSeamBody(&value, 753, 902));
}

test "opaque request is copied, updates retain their own snapshots, null clears" {
    var client: Region = undefined;
    c.pixman_region32_init_rect(&client, 0, 0, 1536, 960);
    var pending: [*c]Region = null;
    var applied: [*c]Region = null;
    defer drop(pending);
    defer drop(applied);
    try std.testing.expect(replace(&pending, try clone(&client)));
    const queued = try clone(pending);
    // A request-then-destroy must not change pending or captured state.
    c.pixman_region32_fini(&client);
    try std.testing.expectEqual(Coverage.full, coverage(pending, 1536, 960));
    try std.testing.expectEqual(Coverage.empty, coverage(applied, 1536, 960));
    try std.testing.expect(replace(&pending, null));
    try std.testing.expect(replace(&applied, queued));
    try std.testing.expectEqual(Coverage.full, coverage(applied, 1536, 960));
    try std.testing.expectEqual(Coverage.partial, coverage(applied, 1920, 1200));
    try std.testing.expect(!replace(&applied, try clone(applied)));
    try std.testing.expect(replace(&applied, try clone(pending)));
    try std.testing.expectEqual(Coverage.empty, coverage(applied, 1536, 960));
}

test "partial, holes, disjoint rectangles and empty region do not claim full coverage" {
    var value: Region = undefined;
    c.pixman_region32_init_rect(&value, 0, 0, 1536, 960);
    defer c.pixman_region32_fini(&value);
    var hole: Region = undefined;
    c.pixman_region32_init_rect(&hole, 700, 400, 5, 5);
    defer c.pixman_region32_fini(&hole);
    try std.testing.expect(c.pixman_region32_subtract(&value, &value, &hole) != 0);
    try std.testing.expectEqual(Coverage.partial, coverage(&value, 1536, 960));
    try std.testing.expectEqual(Coverage.partial, coverage(&value, 0, 960));
    c.pixman_region32_clear(&value);
    try std.testing.expect((try clone(&value)) == null);
}
