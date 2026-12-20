//! Place a toolbar's trailing controls in their host's coordinate precision.
const std = @import("std");

pub fn ToolbarEnd(comptime Scalar: type) type {
    return struct {
        right: Scalar,

        /// Return the item's left edge, then leave a fixed gap before the
        /// next item. Preserve positions past the clip edge on narrow rows.
        pub fn take(self: *@This(), width: Scalar, gap: Scalar) Scalar {
            const left = self.right - width;
            self.right = left - gap;
            return left;
        }
    };
}

test "a connected pair leaves its outer gap even across the clip edge" {
    inline for (.{ f32, f64 }) |Scalar| {
        var end: ToolbarEnd(Scalar) = .{ .right = 70.5 };
        try std.testing.expectEqual(@as(Scalar, 22.5), end.take(48, 2));
        try std.testing.expectEqual(@as(Scalar, -7.5), end.take(28, 8));
        try std.testing.expectEqual(@as(Scalar, -15.5), end.right);
    }
}
