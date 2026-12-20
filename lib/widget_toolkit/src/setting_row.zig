//! Adaptive label and control layout in logical pixels.
const std = @import("std");

/// Cap a fixed control before measuring it. Lift a narrow cap when it fits again.
pub fn controlLimit(preferred: f32, current: ?f32, available: f32) ?f32 {
    if (available <= 0) return current;
    if (preferred > available) return available;
    if (current) |limit| {
        if (limit < preferred) return null;
    }
    return current;
}

pub const Fit = struct { stacked: bool, label_width: f32 };

/// Decide how much space to measure the label in once the control is measured.
pub fn fit(available: f32, measured_control: f32, gap: f32, desired_label: f32) Fit {
    const remaining = @max(0, available - @min(measured_control, available) - gap);
    const stacked = remaining < desired_label;
    return .{ .stacked = stacked, .label_width = if (stacked) available else remaining };
}

test "a retained control recovers its preferred width and the label fits at equality" {
    const expectEqual = std.testing.expectEqual;
    const cap = controlLimit(281, null, 200);
    try expectEqual(@as(?f32, 200), cap);
    try expectEqual(cap, controlLimit(281, cap, 0));
    try expectEqual(@as(?f32, null), controlLimit(281, cap, 281));
    try expectEqual(@as(?f32, 300), controlLimit(281, 300, 400));
    try expectEqual(Fit{ .stacked = true, .label_width = 388 }, fit(388, 281, 8, 100));
    try expectEqual(Fit{ .stacked = false, .label_width = 100 }, fit(389, 281, 8, 100));
}
