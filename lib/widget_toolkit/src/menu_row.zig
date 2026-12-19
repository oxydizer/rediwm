//! Horizontal layout in row-local coordinates. The host measures both strings.
const std = @import("std");

pub const Spacing = struct {
    label_start: f64,
    label_tail: f64,
    hint_tail: f64,
    gap: f64,
};

pub const TextColumns = struct {
    label_width: f64,
    hint_x: ?f64,
};

/// Keep the hint only when the full label and gap fit beside it.
pub fn textColumns(row_width: f64, label_width: f64, hint_width: ?f64, spacing: Spacing) TextColumns {
    if (hint_width) |hint| {
        const hint_x = row_width - spacing.hint_tail - hint;
        const room = hint_x - spacing.gap - spacing.label_start;
        if (room >= label_width) return .{ .label_width = room, .hint_x = hint_x };
    }
    return .{ .label_width = @max(0, row_width - spacing.label_start - spacing.label_tail), .hint_x = null };
}

test "an exact fit keeps the hint and a narrower row reclaims its space" {
    const spacing: Spacing = .{ .label_start = 36, .label_tail = 24, .hint_tail = 28, .gap = 8 };
    const fit = textColumns(172.5, 80.25, 20.25, spacing);
    try std.testing.expectEqual(@as(f64, 80.25), fit.label_width);
    try std.testing.expectEqual(@as(?f64, 124.25), fit.hint_x);

    const narrow = textColumns(172.25, 80.25, 20.25, spacing);
    try std.testing.expectEqual(@as(f64, 112.25), narrow.label_width);
    try std.testing.expect(narrow.hint_x == null);
    try std.testing.expectEqual(narrow, textColumns(172.25, 80.25, null, spacing));
    try std.testing.expectEqual(@as(f64, 0), textColumns(12, 80.25, 20.25, spacing).label_width);
}
