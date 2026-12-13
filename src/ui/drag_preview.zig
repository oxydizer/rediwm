//! Host-independent drag preview geometry in logical coordinates.
const std = @import("std");

const cursor_variants = @import("../cursor_variants.zig");
pub const Hand = cursor_variants.Hand;

/// Resolve a bundled theme ID without importing compositor or Cairo state.
/// Unknown themes preserve the legacy right-handed preview.
pub fn handForTheme(id: []const u8) Hand {
    return cursor_variants.handFor(id);
}

/// Surface offset relative to its pointer hotspot; independent of scale.
pub fn surfaceOffsetX(hand: Hand, width: i32) i32 {
    return reflectX(hand, 0, width, 0);
}

/// Logical Cairo transform for mirroring artwork without mirroring text.
/// Hosts save the context, translate by translate_x, scale by scale_x,
/// paint the artwork, and restore before drawing readable labels.
pub const ArtworkTransform = struct {
    translate_x: i32,
    scale_x: i32,
};

pub fn artworkTransform(hand: Hand, preview_width: i32) ArtworkTransform {
    return switch (hand) {
        .right => .{ .translate_x = 0, .scale_x = 1 },
        .left => .{ .translate_x = preview_width, .scale_x = -1 },
    };
}

/// Reflect a horizontal interval about an axis. The width is unchanged.
/// Use an axis of zero for hotspot-relative surface placement.
pub fn reflectX(hand: Hand, x: i32, width: i32, axis: i32) i32 {
    return switch (hand) {
        .right => x,
        .left => @intCast(2 * @as(i64, axis) - @as(i64, x) - @as(i64, width)),
    };
}

/// Reflect an interval within a preview buffer without changing its width.
/// Suitable for badge placement before drawing readable text.
pub fn localX(hand: Hand, x: i32, width: i32, preview_width: i32) i32 {
    return switch (hand) {
        .right => x,
        .left => @intCast(@as(i64, preview_width) - @as(i64, x) - @as(i64, width)),
    };
}

test "right handed geometry is unchanged" {
    try std.testing.expectEqual(@as(i32, 0), reflectX(.right, 0, 48, 0));
    try std.testing.expectEqual(@as(i32, 28), localX(.right, 28, 16, 48));
}

test "left handed surface and badge reflect about hotspot" {
    try std.testing.expectEqual(@as(i32, -48), reflectX(.left, 0, 48, 0));
    try std.testing.expectEqual(@as(i32, 4), localX(.left, 28, 16, 48));
    try std.testing.expectEqual(@as(i32, -44), reflectX(.left, 28, 16, 0));
}

test "reflection is involutive including odd widths" {
    for ([_]i32{ 47, 48, 49, 97 }) |width| {
        const x = -@divTrunc(width, 2);
        const reflected = reflectX(.left, x, width, 0);
        try std.testing.expectEqual(x, reflectX(.left, reflected, width, 0));
        try std.testing.expectEqual(@as(i32, 8), localX(.left, localX(.left, 8, 16, width), 16, width));
    }
}

test "theme registry and renderer agree on handedness" {
    try std.testing.expectEqual(Hand.left, handForTheme("phinger-cursors-dark-left"));
    try std.testing.expectEqual(Hand.right, handForTheme("phinger-cursors-dark-left-custom"));
    try std.testing.expectEqual(Hand.right, handForTheme(""));
}

test "artwork transform mirrors only on the left" {
    try std.testing.expectEqual(ArtworkTransform{ .translate_x = 0, .scale_x = 1 }, artworkTransform(.right, 48));
    try std.testing.expectEqual(ArtworkTransform{ .translate_x = 48, .scale_x = -1 }, artworkTransform(.left, 48));
    try std.testing.expectEqual(@as(i32, -48), surfaceOffsetX(.left, 48));
    try std.testing.expectEqual(@as(i32, 0), surfaceOffsetX(.right, 48));
}
