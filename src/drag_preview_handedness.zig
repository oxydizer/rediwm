//! Connect the exact bundled cursor registry to the host-independent drag geometry.
//! Keep this bridge outside src/ui so either module can be tested standalone.
const std = @import("std");
const variants = @import("cursor_variants.zig");
const preview = @import("ui/drag_preview.zig");

pub fn handForTheme(id: []const u8) preview.Hand {
    return switch (variants.handFor(id)) {
        .right => .right,
        .left => .left,
    };
}

test "registry and preview agree on handedness" {
    try std.testing.expectEqual(preview.Hand.left, handForTheme("phinger-cursors-dark-left"));
    try std.testing.expectEqual(preview.Hand.left, handForTheme("phinger-cursors-neumorph-light-left"));
    try std.testing.expectEqual(preview.Hand.right, handForTheme("phinger-cursors-dark"));
    try std.testing.expectEqual(preview.Hand.right, handForTheme("phinger-cursors-dark-left-custom"));
    try std.testing.expectEqual(preview.Hand.right, handForTheme(""));
}
