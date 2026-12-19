//! Checkbox geometry and state without a renderer or widget tree.
const Rect = @import("geometry.zig").Rect;

pub const box_size: f32 = 18;
/// Space between the indicator, optional icon, and label.
pub const gap: f32 = 10;

pub const Layout = struct {
    indicator: Rect,
    icon: ?Rect,
    label: Rect,

    pub fn compute(box: Rect, has_icon: bool) Layout {
        const y = box.y + (box.h - box_size) / 2;
        var left = box.x + box_size + gap;
        const icon: ?Rect = if (has_icon) .{ .x = left, .y = y, .w = box_size, .h = box_size } else null;
        if (has_icon) left += box_size + gap;
        return .{
            .indicator = .{ .x = box.x, .y = y, .w = box_size, .h = box_size },
            .icon = icon,
            .label = .{ .x = left, .y = box.y, .w = @max(0, box.x + box.w - left), .h = box.h },
        };
    }
};

pub const Mark = enum { empty, check, dash, question };

/// Mixed state takes precedence over checked. The host chooses its mixed mark.
pub fn mark(checked: bool, mixed: bool, mixed_question: bool) Mark {
    if (mixed) return if (mixed_question) .question else .dash;
    return if (checked) .check else .empty;
}

/// A disabled checkbox does not request a value change.
pub fn activate(checked: bool, disabled: bool) ?bool {
    return if (disabled) null else !checked;
}

test "checkbox uses one centered indicator and reserves space for an icon" {
    const testing = @import("std").testing;
    const box: Rect = .{ .x = 10, .y = 20, .w = 100, .h = 32 };
    const plain = Layout.compute(box, false);
    const with_icon = Layout.compute(box, true);
    try testing.expectEqual(Rect{ .x = 10, .y = 27, .w = 18, .h = 18 }, plain.indicator);
    try testing.expectEqual(plain.indicator, with_icon.indicator);
    try testing.expectEqual(@as(?Rect, null), plain.icon);
    try testing.expectEqual(Rect{ .x = 38, .y = 27, .w = 18, .h = 18 }, with_icon.icon.?);
    try testing.expectEqual(Rect{ .x = 38, .y = 20, .w = 72, .h = 32 }, plain.label);
    try testing.expectEqual(Rect{ .x = 66, .y = 20, .w = 44, .h = 32 }, with_icon.label);
    try testing.expectEqual(@as(f32, 0), Layout.compute(.{ .x = 10, .y = 20, .w = 30, .h = 32 }, true).label.w);
}

test "mixed marks override checked without changing activation" {
    const testing = @import("std").testing;
    for ([_]bool{ false, true }) |checked| {
        try testing.expectEqual(if (checked) Mark.check else Mark.empty, mark(checked, false, true));
        try testing.expectEqual(Mark.dash, mark(checked, true, false));
        try testing.expectEqual(Mark.question, mark(checked, true, true));
        try testing.expectEqual(@as(?bool, !checked), activate(checked, false));
        try testing.expectEqual(@as(?bool, null), activate(checked, true));
    }
}
