//! Device-independent premultiplied ARGB crop and transparent padding check.
const std = @import("std");

pub const Counts = struct { opaque_count: u64 = 0, translucent: u64 = 0, transparent: u64 = 0, padding: u64 = 0 };

pub fn compare(actual: []const u32, stride: usize, width: usize, height: usize, reference: []const u32, ref_stride: usize, w: usize, h: usize) ?Counts {
    if (w == 0 or h == 0 or w > width or h > height or stride < width or ref_stride < w or
        stride == 0 or ref_stride == 0 or height > actual.len / stride or h > reference.len / ref_stride) return null;
    var counts: Counts = .{};
    for (0..height) |y| {
        for (0..width) |x| {
            const pixel = actual[y * stride + x];
            if (x >= w or y >= h) {
                if (pixel != 0) return null;
                counts.padding += 1;
                continue;
            }
            if (pixel != reference[y * ref_stride + x]) return null;
            const alpha = pixel >> 24;
            if (((pixel >> 16) & 255) > alpha or ((pixel >> 8) & 255) > alpha or (pixel & 255) > alpha) return null;
            switch (alpha) {
                0 => counts.transparent += 1,
                255 => counts.opaque_count += 1,
                else => counts.translucent += 1,
            }
        }
    }
    if (counts.opaque_count + counts.translucent == 0) return null;
    return counts;
}

test "crop with different strides retains exact premultiplied alpha and cleared padding" {
    const reference = [_]u32{ 0xff112233, 0x80402010, 0xdeadbeef, 0, 0xff553322, 0xdeadbeef };
    var actual = [_]u32{ 0xff112233, 0x80402010, 0, 0xdeadbeef, 0, 0xff553322, 0, 0xdeadbeef, 0, 0, 0, 0xdeadbeef };
    const counts = compare(&actual, 4, 3, 3, &reference, 3, 2, 2).?;
    try std.testing.expectEqual(Counts{ .opaque_count = 2, .translucent = 1, .transparent = 1, .padding = 5 }, counts);
    actual[6] = 0xff000000; // shrink exposed stale content
    try std.testing.expect(compare(&actual, 4, 3, 3, &reference, 3, 2, 2) == null);
    actual[6] = 0;
    actual[1] = 0x81402010;
    try std.testing.expect(compare(&actual, 4, 3, 3, &reference, 3, 2, 2) == null);
}

test "refuses non-premultiplied or transparent-only input and invalid geometry" {
    const bad = [_]u32{0x10400000};
    try std.testing.expect(compare(&bad, 1, 1, 1, &bad, 1, 1, 1) == null);
    const empty = [_]u32{0};
    try std.testing.expect(compare(&empty, 1, 1, 1, &empty, 1, 1, 1) == null);
    try std.testing.expect(compare(&bad, 1, 2, 1, &bad, 1, 1, 1) == null);
}
