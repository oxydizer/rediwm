//! The capture toolbar's logical geometry, shared by paint, pointer and IPC.
const std = @import("std");
const Toolbar = @This();

pub const Mode = enum { screenshot, recording };
pub const Control = enum { screenshot, video, monitor, cancel };
pub const controls = std.enums.values(Control);
pub const Box = struct {
    x: i32,
    y: i32,
    width: i32,
    height: i32,

    pub fn containsPoint(box: Box, x: f64, y: f64) bool {
        return x >= @as(f64, @floatFromInt(box.x)) and x < @as(f64, @floatFromInt(box.x + box.width)) and
            y >= @as(f64, @floatFromInt(box.y)) and y < @as(f64, @floatFromInt(box.y + box.height));
    }
};

const min_width = 400;
pub const hint_inset = 12;
const button_height = 42;
pub const bar_height = 58;
pub const height = 88;

box: Box,
modes: [2]Box,
monitor: Box,
cancel: Box,

/// Widths the current language's texts need, logical px.
pub const Room = struct { mode: i32 = 0, monitor: i32 = 0, hint: i32 = 0 };

/// Longer translations widen the bar as far as the output allows.
pub fn layout(output_width: i32, room: Room) Toolbar {
    const preferred_mode = @max(97, room.mode);
    const preferred = @max(min_width, 5 * 8 + 36 + 2 * preferred_mode + room.monitor, room.hint + 2 * hint_inset);
    const width = @min(preferred, output_width);
    const gap: i32 = @min(8, @divTrunc(width, 12));
    const usable = width - 5 * gap;
    const close_width = @min(36, @divTrunc(usable, 5));
    const mode_width = if (width == preferred) preferred_mode else @divTrunc((usable - close_width) * 3, 10);
    const monitor_width = usable - close_width - 2 * mode_width;
    return .{
        .box = .{ .x = @divTrunc(output_width - width, 2), .y = 20, .width = width, .height = bar_height },
        .modes = .{ buttonBox(gap, mode_width), buttonBox(2 * gap + mode_width, mode_width) },
        .monitor = buttonBox(3 * gap + 2 * mode_width, monitor_width),
        .cancel = buttonBox(width - gap - close_width, close_width),
    };
}

fn buttonBox(x: i32, width: i32) Box {
    return .{ .x = x, .y = @divTrunc(bar_height - button_height, 2), .width = width, .height = button_height };
}

pub fn controlBox(toolbar: Toolbar, control: Control) Box {
    return switch (control) {
        .screenshot => toolbar.modes[0],
        .video => toolbar.modes[1],
        .monitor => toolbar.monitor,
        .cancel => toolbar.cancel,
    };
}

pub fn controlAt(toolbar: Toolbar, output_x: f64, output_y: f64) ?Control {
    const x = output_x - @as(f64, @floatFromInt(toolbar.box.x));
    const y = output_y - @as(f64, @floatFromInt(toolbar.box.y));
    for (controls) |control| {
        if (toolbar.controlBox(control).containsPoint(x, y)) return control;
    }
    return null;
}

test "capture toolbar input follows the same boxes on wide and narrow outputs" {
    for ([_]i32{ 1920, 320, 1920, 320 }, [_]Room{ .{}, .{}, .{ .mode = 150, .monitor = 170, .hint = 460 }, .{ .mode = 150, .monitor = 170, .hint = 460 } }) |output_width, room| {
        const toolbar = layout(output_width, room);
        if (output_width == 1920) {
            try std.testing.expect(toolbar.modes[0].width >= room.mode and toolbar.monitor.width >= room.monitor);
            try std.testing.expect(toolbar.box.width >= room.hint + 2 * hint_inset);
        }
        try std.testing.expect(toolbar.box.x >= 0);
        try std.testing.expect(toolbar.box.x + toolbar.box.width <= output_width);
        for (controls) |control| {
            const box = toolbar.controlBox(control);
            try std.testing.expect(box.width > 0 and box.height > 0);
            try std.testing.expect(box.x >= 0 and box.x + box.width <= toolbar.box.width);
            const x: f64 = @floatFromInt(toolbar.box.x + box.x + @divTrunc(box.width, 2));
            const y: f64 = @floatFromInt(toolbar.box.y + box.y + @divTrunc(box.height, 2));
            try std.testing.expectEqual(@as(?Control, control), toolbar.controlAt(x, y));
            try std.testing.expectEqual(null, toolbar.controlAt(x, @floatFromInt(toolbar.box.y + box.y + box.height)));
        }
    }
}
