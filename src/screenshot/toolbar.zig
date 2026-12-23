//! The capture toolbar's logical geometry, shared by paint, pointer and IPC.
const std = @import("std");
const Toolbar = @This();

pub const Mode = enum { screenshot, recording };
pub const Control = enum { screenshot, video, window, monitor, cancel, save_to_disk };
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

const max_width = 510;
const button_height = 42;
pub const bar_height = 58;
pub const height = 88;

box: Box,
modes: [2]Box,
window: Box,
monitor: Box,
cancel: Box,
save_to_disk: Box,

pub fn layout(output_width: i32) Toolbar {
    const width = @min(max_width, output_width);
    const gap: i32 = @min(8, @divTrunc(width, 14));
    const usable = width - 7 * gap;
    const icon_width = @min(36, @divTrunc(usable, 6));
    const mode_width = @divTrunc(usable - 2 * icon_width, 4);
    const monitor_width = usable - 2 * icon_width - 3 * mode_width;
    return .{
        .box = .{ .x = @divTrunc(output_width - width, 2), .y = 20, .width = width, .height = height },
        .modes = .{ buttonBox(gap, mode_width), buttonBox(2 * gap + mode_width, mode_width) },
        .window = buttonBox(3 * gap + 2 * mode_width, mode_width),
        .monitor = buttonBox(4 * gap + 3 * mode_width, monitor_width),
        .cancel = buttonBox(width - gap - icon_width, icon_width),
        .save_to_disk = buttonBox(width - 2 * gap - 2 * icon_width, icon_width),
    };
}

fn buttonBox(x: i32, width: i32) Box {
    return .{ .x = x, .y = @divTrunc(bar_height - button_height, 2), .width = width, .height = button_height };
}

pub fn controlBox(toolbar: Toolbar, control: Control) Box {
    return switch (control) {
        .screenshot => toolbar.modes[0],
        .video => toolbar.modes[1],
        .window => toolbar.window,
        .monitor => toolbar.monitor,
        .cancel => toolbar.cancel,
        .save_to_disk => toolbar.save_to_disk,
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
    for ([_]i32{ 1920, 320 }) |output_width| {
        const toolbar = layout(output_width);
        try std.testing.expect(toolbar.box.x >= 0);
        try std.testing.expect(toolbar.box.x + toolbar.box.width <= output_width);
        for (controls) |control| {
            const box = toolbar.controlBox(control);
            try std.testing.expect(box.width > 0 and box.height > 0);
            try std.testing.expect(box.x >= 0 and box.x + box.width <= toolbar.box.width);
            try std.testing.expectEqual(toolbar.modes[0].y, box.y);
            try std.testing.expectEqual(toolbar.modes[0].height, box.height);
            for (controls) |other| {
                if (other == control) continue;
                const next = toolbar.controlBox(other);
                try std.testing.expect(box.x + box.width <= next.x or next.x + next.width <= box.x);
            }
            const x: f64 = @floatFromInt(toolbar.box.x + box.x + @divTrunc(box.width, 2));
            const y: f64 = @floatFromInt(toolbar.box.y + box.y + @divTrunc(box.height, 2));
            try std.testing.expectEqual(@as(?Control, control), toolbar.controlAt(x, y));
            try std.testing.expectEqual(null, toolbar.controlAt(x, @floatFromInt(toolbar.box.y + box.y + box.height)));
        }
    }
}
