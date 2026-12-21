//! A movable selection preview. The document owns the edit transaction and
//! supplies its original active layer. Captured pixels stay immutable so
//! overlapping moves and repeated pointer reports cannot smear the preview.
const std = @import("std");
const tools = @import("raster_tools.zig");
const brush = @import("brush_tools.zig");

pub const State = struct {
    source: tools.OwnedRaster,
    original: tools.Rect,
    anchor: tools.Point,
    current: tools.Rect,
    offset_x: i64 = 0,
    offset_y: i64 = 0,
    width: u32,
    height: u32,

    /// Snapshot the intersection with the document. A wholly outside or
    /// empty selection fails without touching the source raster.
    pub fn init(allocator: std.mem.Allocator, raster: tools.Raster, selection: tools.Rect, anchor: tools.Point) !State {
        const source = try tools.crop(allocator, raster, selection);
        const clipped: tools.Rect = .{
            .x = @intCast(std.math.clamp(@as(i64, selection.x), 0, raster.width)),
            .y = @intCast(std.math.clamp(@as(i64, selection.y), 0, raster.height)),
            .w = source.width,
            .h = source.height,
        };
        return .{
            .source = source,
            .original = clipped,
            .anchor = anchor,
            .current = clipped,
            .width = raster.width,
            .height = raster.height,
        };
    }

    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        self.source.deinit(allocator);
        self.* = undefined;
    }

    /// Use i64 deltas to avoid overflow at the pointer's signed limits.
    /// A saturated rectangle origin is still well outside the canvas.
    pub fn update(self: *State, point: tools.Point) bool {
        self.offset_x = @as(i64, point.x) - self.anchor.x;
        self.offset_y = @as(i64, point.y) - self.anchor.y;
        const x: i32 = @intCast(std.math.clamp(@as(i64, self.original.x) + self.offset_x, std.math.minInt(i32), std.math.maxInt(i32)));
        const y: i32 = @intCast(std.math.clamp(@as(i64, self.original.y) + self.offset_y, std.math.minInt(i32), std.math.maxInt(i32)));
        const changed = x != self.current.x or y != self.current.y;
        self.current.x = x;
        self.current.y = y;
        return changed;
    }

    /// Restore the original layer, then erase and composite the selection.
    /// Transparent selected pixels preserve the new destination beneath them.
    /// The immutable original and captured source must not alias the preview.
    /// Return true only if final destination differs from the original.
    pub fn renderInto(self: *const State, original: []const u32, dest: tools.Raster) bool {
        if (!dest.valid() or dest.width != self.width or dest.height != self.height or original.len != dest.pixels.len) return false;
        if (overlap(original, dest.pixels) or overlap(self.source.pixels, dest.pixels)) return false;
        @memcpy(dest.pixels, original);
        if (self.current.x == self.original.x and self.current.y == self.original.y) return false;
        _ = brush.eraseRect(dest, self.original);
        _ = tools.paste(dest, self.source.raster(), .{ .x = self.current.x, .y = self.current.y }, 255);
        return !std.mem.eql(u32, original, dest.pixels);
    }
};

fn overlap(first: []const u32, second: []const u32) bool {
    const first_start = @intFromPtr(first.ptr);
    const second_start = @intFromPtr(second.ptr);
    // Subtract the smaller address to avoid overflowing an end pointer.
    return if (first_start <= second_start)
        second_start - first_start < first.len * @sizeOf(u32)
    else
        first_start - second_start < second.len * @sizeOf(u32);
}

fn testRaster(width: u32, height: u32, pixels: []u32) tools.Raster {
    return .{ .width = width, .height = height, .pixels = pixels };
}

const red: u32 = 0xffff0000;
const semi_blue: u32 = 0x80000080;
const green: u32 = 0xff00ff00;
const white: u32 = 0xffffffff;

test "overlapping selection move uses snapshot, preserves alpha and can return to anchor" {
    var original = [_]u32{ red, semi_blue, green, white, white, white };
    const saved = original;
    var preview: [6]u32 = undefined;
    var move = try State.init(std.testing.allocator, testRaster(3, 2, &original), .{ .x = 0, .y = 0, .w = 2, .h = 1 }, .{ .x = 1, .y = 0 });
    defer move.deinit(std.testing.allocator);
    try std.testing.expect(move.update(.{ .x = 2, .y = 0 }));
    try std.testing.expect(move.renderInto(&original, testRaster(3, 2, &preview)));
    try std.testing.expectEqualSlices(u32, &.{ 0, red, 0xff007f80, white, white, white }, &preview);
    try std.testing.expectEqualSlices(u32, &saved, &original);
    const once = preview;
    try std.testing.expect(!move.update(.{ .x = 2, .y = 0 }));
    try std.testing.expect(move.renderInto(&original, testRaster(3, 2, &preview)));
    try std.testing.expectEqualSlices(u32, &once, &preview);
    try std.testing.expect(move.update(.{ .x = 1, .y = 0 }));
    try std.testing.expect(!move.renderInto(&original, testRaster(3, 2, &preview)));
    try std.testing.expectEqualSlices(u32, &original, &preview);
}

test "initial selection and moved destination clip to the document" {
    var original = [_]u32{ red, semi_blue, green, white };
    var preview: [4]u32 = undefined;
    var move = try State.init(std.testing.allocator, testRaster(4, 1, &original), .{ .x = -2, .y = 0, .w = 4, .h = 1 }, .{ .x = 0, .y = 0 });
    defer move.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(i32, 0), move.original.x);
    try std.testing.expectEqual(@as(u32, 2), move.original.w);
    try std.testing.expect(move.update(.{ .x = -1, .y = 0 }));
    try std.testing.expect(move.renderInto(&original, testRaster(4, 1, &preview)));
    try std.testing.expectEqualSlices(u32, &.{ semi_blue, 0, green, white }, &preview);
    try std.testing.expect(move.update(.{ .x = 3, .y = 0 }));
    try std.testing.expect(move.renderInto(&original, testRaster(4, 1, &preview)));
    try std.testing.expectEqualSlices(u32, &.{ 0, 0, green, red }, &preview);
}

test "integer-limit motion cannot wrap the moved rectangle" {
    var original = [_]u32{ red, green };
    var preview: [2]u32 = undefined;
    var move = try State.init(std.testing.allocator, testRaster(2, 1, &original), .{ .x = 1, .y = 0, .w = 1, .h = 1 }, .{ .x = std.math.minInt(i32), .y = 0 });
    defer move.deinit(std.testing.allocator);
    try std.testing.expect(move.update(.{ .x = std.math.maxInt(i32), .y = 0 }));
    try std.testing.expectEqual(@as(i64, std.math.maxInt(u32)), move.offset_x);
    try std.testing.expectEqual(@as(i32, std.math.maxInt(i32)), move.current.x);
    try std.testing.expect(move.renderInto(&original, testRaster(2, 1, &preview)));
    try std.testing.expectEqualSlices(u32, &.{ red, 0 }, &preview);
}

test "transparent selection is a no-op and aliasing cannot change original" {
    var original = [_]u32{ 0, green };
    var preview: [2]u32 = undefined;
    var move = try State.init(std.testing.allocator, testRaster(2, 1, &original), .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .{ .x = 0, .y = 0 });
    defer move.deinit(std.testing.allocator);
    try std.testing.expect(move.update(.{ .x = 1, .y = 0 }));
    try std.testing.expect(!move.renderInto(&original, testRaster(2, 1, &preview)));
    try std.testing.expectEqualSlices(u32, &original, &preview);
    try std.testing.expect(!move.renderInto(&original, testRaster(2, 1, &original)));
    try std.testing.expectEqualSlices(u32, &.{ 0, green }, &original);
}

test "invalid selection or allocation failure cannot mutate the source" {
    var original = [_]u32{ red, green };
    const target = testRaster(2, 1, &original);
    try std.testing.expectError(error.EmptySelection, State.init(std.testing.allocator, target, .{ .x = 4, .y = 0, .w = 1, .h = 1 }, .{ .x = 4, .y = 0 }));
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, State.init(failing.allocator(), target, .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .{ .x = 0, .y = 0 }));
    try std.testing.expectEqualSlices(u32, &.{ red, green }, &original);

    var move = try State.init(std.testing.allocator, target, .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .{ .x = 0, .y = 0 });
    defer move.deinit(std.testing.allocator);
    var wrong = [_]u32{ white, white };
    try std.testing.expect(!move.renderInto(&original, testRaster(1, 2, &wrong)));
    try std.testing.expectEqualSlices(u32, &.{ white, white }, &wrong);
}
