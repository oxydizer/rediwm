//! Conservative per-grab eligibility model. A real compositor can abandon a
//! promoted scene instantly; never replace a partially covered window with
//! an unconditional topmost overlay.
const std = @import("std");
pub const Box = struct { x: i32, y: i32, width: i32, height: i32 };

pub fn contains(output: Box, window: Box) bool {
    if (output.width <= 0 or output.height <= 0 or window.width <= 0 or window.height <= 0) return false;
    return window.x >= output.x and window.y >= output.y and
        @as(i64, window.x) + window.width <= @as(i64, output.x) + output.width and
        @as(i64, window.y) + window.height <= @as(i64, output.y) + output.height;
}

pub const Gate = struct {
    map_id: u64 = 0,

    pub fn observe(self: *Gate, id: u64) bool {
        if (id == 0) {
            self.map_id = 0;
            return false;
        }
        if (self.map_id == id) return false;
        self.map_id = id;
        return true;
    }
};

test "one expensive preflight per observed grab" {
    var gate: Gate = .{};
    try std.testing.expect(!gate.observe(0));
    try std.testing.expect(gate.observe(1));
    try std.testing.expect(!gate.observe(1));
    try std.testing.expect(!gate.observe(0));
    try std.testing.expect(gate.observe(1));
    try std.testing.expect(gate.observe(2));
}

test "reject clipping and integer overflow" {
    const screen: Box = .{ .x = 0, .y = 0, .width = 1920, .height = 1200 };
    try std.testing.expect(contains(screen, .{ .x = 10, .y = 10, .width = 320, .height = 240 }));
    try std.testing.expect(!contains(screen, .{ .x = -1, .y = 10, .width = 320, .height = 240 }));
    try std.testing.expect(!contains(screen, .{ .x = 1800, .y = 10, .width = 320, .height = 240 }));
    try std.testing.expect(!contains(screen, .{ .x = std.math.maxInt(i32), .y = 10, .width = 320, .height = 240 }));
}

// A cursor sprite can be visible even when its padded hardware buffer
// overhangs the screen. Preserve the original hotspot: do not clamp or
// crop the source. The driver is the authority on signed plane placement.
pub const CursorPlacement = enum { contained, clipped };

pub fn cursorPlacement(output: Box, sprite: Box, width: u32, height: u32, allow_edge: bool) ?CursorPlacement {
    if (output.width <= 0 or output.height <= 0 or sprite.width <= 0 or sprite.height <= 0 or
        sprite.width > width or sprite.height > height or width > std.math.maxInt(i32) or height > std.math.maxInt(i32)) return null;
    const plane: Box = .{ .x = sprite.x, .y = sprite.y, .width = @intCast(width), .height = @intCast(height) };
    if (contains(output, plane)) return .contained;
    if (!allow_edge or sprite.x >= @as(i64, output.x) + output.width or sprite.y >= @as(i64, output.y) + output.height or
        @as(i64, sprite.x) + sprite.width <= output.x or @as(i64, sprite.y) + sprite.height <= output.y) return null;
    return .clipped;
}

// DRM_MODE_PROP_SIGNED_RANGE coordinates are signed 64-bit values in
// the unsigned atomic property interface. Sign-extend before encoding.
pub fn signedCoordinate(value: i32) u64 {
    return @bitCast(@as(i64, value));
}

test "allow a visible cursor without clamping its padded buffer or hotspot" {
    const screen: Box = .{ .x = 0, .y = 0, .width = 1920, .height = 1200 };
    const internal: Box = .{ .x = 100, .y = 100, .width = 32, .height = 32 };
    try std.testing.expectEqual(CursorPlacement.contained, cursorPlacement(screen, internal, 256, 256, false).?);
    const right: Box = .{ .x = 1880, .y = 100, .width = 32, .height = 32 };
    try std.testing.expect(cursorPlacement(screen, right, 256, 256, false) == null);
    try std.testing.expectEqual(CursorPlacement.clipped, cursorPlacement(screen, right, 256, 256, true).?);
    const top_left: Box = .{ .x = -3, .y = -5, .width = 32, .height = 32 };
    try std.testing.expectEqual(CursorPlacement.clipped, cursorPlacement(screen, top_left, 256, 256, true).?);
    try std.testing.expect(cursorPlacement(screen, .{ .x = -32, .y = 0, .width = 32, .height = 32 }, 256, 256, true) == null);
    try std.testing.expect(cursorPlacement(screen, .{ .x = 1920, .y = 0, .width = 32, .height = 32 }, 256, 256, true) == null);
    try std.testing.expect(cursorPlacement(screen, internal, 16, 16, true) == null);
    try std.testing.expectEqual(std.math.maxInt(u64), signedCoordinate(-1));
    try std.testing.expectEqual(@as(u64, 1920), signedCoordinate(1920));
}

// Visible logical region only. The complete group retains its original
// source size and position so clipping never shifts its cursor anchor.
pub fn intersection(a: Box, b: Box) ?Box {
    if (a.width <= 0 or a.height <= 0 or b.width <= 0 or b.height <= 0) return null;
    const x = @max(a.x, b.x);
    const y = @max(a.y, b.y);
    const right = @min(@as(i64, a.x) + a.width, @as(i64, b.x) + b.width);
    const bottom = @min(@as(i64, a.y) + a.height, @as(i64, b.y) + b.height);
    if (right <= x or bottom <= y) return null;
    return .{ .x = x, .y = y, .width = @intCast(right - x), .height = @intCast(bottom - y) };
}

pub fn enclose(a: Box, b: Box, limit: i32) ?Box {
    if (a.width <= 0 or a.height <= 0 or b.width <= 0 or b.height <= 0 or limit <= 0) return null;
    const x = @min(a.x, b.x);
    const y = @min(a.y, b.y);
    const right = @max(@as(i64, a.x) + a.width, @as(i64, b.x) + b.width);
    const bottom = @max(@as(i64, a.y) + a.height, @as(i64, b.y) + b.height);
    if (right - x > limit or bottom - y > limit) return null;
    return .{ .x = x, .y = y, .width = @intCast(right - x), .height = @intCast(bottom - y) };
}

test "visible clipped region preserves original full group and rejects oversized unions" {
    const screen: Box = .{ .x = 0, .y = 0, .width = 1920, .height = 1200 };
    const full: Box = .{ .x = -100, .y = 1100, .width = 320, .height = 240 };
    const visible = intersection(screen, full).?;
    try std.testing.expectEqualDeep(Box{ .x = 0, .y = 1100, .width = 220, .height = 100 }, visible);
    try std.testing.expect(!contains(screen, full));
    try std.testing.expect(intersection(screen, .{ .x = -320, .y = 0, .width = 320, .height = 240 }) == null);
    const group = enclose(full, .{ .x = -120, .y = 1090, .width = 350, .height = 270 }, 8192).?;
    try std.testing.expectEqualDeep(Box{ .x = -120, .y = 1090, .width = 350, .height = 270 }, group);
    try std.testing.expect(enclose(full, .{ .x = std.math.maxInt(i32), .y = 0, .width = 32, .height = 32 }, 8192) == null);
}

// Only committed client geometry may be scanned out. The opposite edge of
// the original grab remains fixed. A slow client's requested size is not a
// framebuffer size; track the disagreement rather than stretching its image.
pub const ResizeFrame = struct { box: Box, gap_px: u64 };
pub fn resizeFrame(initial: Box, requested: Box, committed: Box, edges: u32) ?ResizeFrame {
    // xdg_toplevel.resize_edge: top=1 bottom=2 left=4 right=8.
    if (edges == 0 or edges & ~@as(u32, 15) != 0 or edges & 3 == 3 or edges & 12 == 12) return null;
    for ([_]Box{ initial, requested, committed }) |box| {
        if (box.width <= 0 or box.height <= 0) return null;
    }
    for ([_]Box{ requested, committed }) |box| {
        if (edges & 4 != 0) {
            if (@as(i64, box.x) + box.width != @as(i64, initial.x) + initial.width) return null;
        } else if (box.x != initial.x or (edges & 8 == 0 and box.width != initial.width)) return null;
        if (edges & 1 != 0) {
            if (@as(i64, box.y) + box.height != @as(i64, initial.y) + initial.height) return null;
        } else if (box.y != initial.y or (edges & 2 == 0 and box.height != initial.height)) return null;
    }
    return .{
        .box = committed,
        .gap_px = @max(@abs(@as(i64, requested.width) - committed.width), @abs(@as(i64, requested.height) - committed.height)),
    };
}

test "resize preserves fixed edges and never substitutes requested geometry for committed content" {
    const initial: Box = .{ .x = 100, .y = 200, .width = 400, .height = 300 };
    const requested: Box = .{ .x = 60, .y = 170, .width = 440, .height = 330 };
    const committed: Box = .{ .x = 80, .y = 190, .width = 420, .height = 310 };
    const pending = resizeFrame(initial, requested, committed, 5).?;
    try std.testing.expectEqualDeep(committed, pending.box);
    try std.testing.expectEqual(@as(u64, 20), pending.gap_px);
    try std.testing.expectEqual(@as(u64, 0), resizeFrame(initial, requested, requested, 5).?.gap_px);
    var bad = committed;
    bad.x += 1;
    try std.testing.expect(resizeFrame(initial, requested, bad, 5) == null);
    try std.testing.expect(resizeFrame(initial, requested, committed, 15) == null);
    try std.testing.expect(resizeFrame(initial, requested, committed, 0) == null);
}

test "resize checks ungrabbed dimensions and right bottom anchors" {
    const initial: Box = .{ .x = 100, .y = 200, .width = 400, .height = 300 };
    const request: Box = .{ .x = 100, .y = 200, .width = 500, .height = 300 };
    try std.testing.expect(resizeFrame(initial, request, request, 8) != null);
    var bad = request;
    bad.height += 1;
    try std.testing.expect(resizeFrame(initial, request, bad, 8) == null);
    bad = request;
    bad.y -= 1;
    try std.testing.expect(resizeFrame(initial, request, bad, 8) == null);
    const corner: Box = .{ .x = 100, .y = 200, .width = 500, .height = 350 };
    try std.testing.expect(resizeFrame(initial, corner, corner, 10) != null);
}

// A larger allocation may be retained only in the writable auxiliary slot.
// The scanout source is always the exact committed extent, starting at zero.
// A 128 px bucket bounds the extra extent of new allocations. Existing
// capacity may remain larger while shrinking within a grab.
pub const Extent = struct {
    width: u32 = 0,
    height: u32 = 0,

    pub fn fits(self: Extent, needed: Extent) bool {
        return self.width >= needed.width and self.height >= needed.height;
    }

    pub fn area(self: Extent) u64 {
        return @as(u64, self.width) * self.height;
    }
};

pub fn bufferExtent(previous: Extent, needed: Extent, limit: u32, reuse_capacity: bool, active: bool) ?Extent {
    if (needed.width == 0 or needed.height == 0 or needed.width > limit or needed.height > limit) return null;
    if (!reuse_capacity) return needed;
    const rounded: Extent = .{
        .width = @intCast(@min(@as(u64, limit), (@as(u64, needed.width) + 127) / 128 * 128)),
        .height = @intCast(@min(@as(u64, limit), (@as(u64, needed.height) + 127) / 128 * 128)),
    };
    // Do not retain a huge previous grab for a new tiny window.
    if (previous.fits(needed) and previous.width <= limit and previous.height <= limit and
        (active or previous.area() <= rounded.area() *| 2)) return previous;
    return rounded;
}

test "capacity buckets retain a writable slot across shrink and growth without scaling" {
    const initial: Extent = .{ .width = 320, .height = 240 };
    const first = bufferExtent(.{}, initial, 4096, true, false).?;
    try std.testing.expectEqualDeep(Extent{ .width = 384, .height = 256 }, first);
    try std.testing.expectEqualDeep(first, bufferExtent(first, .{ .width = 380, .height = 250 }, 4096, true, true).?);
    const grown = bufferExtent(first, .{ .width = 385, .height = 257 }, 4096, true, true).?;
    try std.testing.expectEqualDeep(Extent{ .width = 512, .height = 384 }, grown);
    try std.testing.expectEqualDeep(grown, bufferExtent(grown, initial, 4096, true, true).?);
    try std.testing.expectEqualDeep(initial, bufferExtent(grown, initial, 4096, false, true).?);
    try std.testing.expectEqualDeep(first, bufferExtent(.{ .width = 4096, .height = 4096 }, initial, 4096, true, false).?);
    try std.testing.expectEqualDeep(Extent{ .width = 4096, .height = 4096 }, bufferExtent(.{}, .{ .width = 4095, .height = 4096 }, 4096, true, false).?);
    try std.testing.expect(bufferExtent(.{}, .{ .width = 4097, .height = 1 }, 4096, true, true) == null);
    try std.testing.expect(bufferExtent(.{}, .{ .width = 0, .height = 1 }, 4096, true, true) == null);
}
