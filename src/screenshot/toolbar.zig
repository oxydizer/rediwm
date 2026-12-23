//! The capture toolbar's logical geometry, shared by paint, pointer and IPC.
const std = @import("std");
const Toolbar = @This();

pub const Mode = enum { screenshot, recording };
pub const Control = enum { screenshot, destination, video, window, monitor, cancel };
pub const Destination = enum { save_to_disk, clipboard_only };
pub const destinations = std.enums.values(Destination);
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

const min_width = 410;
pub const hint_inset = 12;
const button_height = 42;
pub const bar_height = 58;
pub const height = 88;

box: Box,
modes: [2]Box,
window: Box,
monitor: Box,
cancel: Box,
destination: Box,

/// Only the remaining textual controls and hint need translated room.
pub const Room = struct { window: i32 = 0, monitor: i32 = 0, hint: i32 = 0 };

pub fn layout(output_width: i32, room: Room) Toolbar {
    const desired_window = @max(100, room.window);
    const desired_monitor = @max(100, room.monitor);
    const preferred = @max(min_width, 6 * 8 + 3 * 42 + 22 + desired_window + desired_monitor, room.hint + 2 * hint_inset);
    const width = @min(preferred, output_width);
    const gap: i32 = @min(8, @divTrunc(width, 14));
    const usable = width - 6 * gap;
    const icon_width = @min(42, @divTrunc(usable, 6));
    const chevron_width = @min(24, @divTrunc(icon_width, 2) + 1);
    const label_width = usable - 3 * icon_width - chevron_width;
    const window_width = if (label_width >= desired_window + desired_monitor)
        desired_window + @divTrunc(label_width - desired_window - desired_monitor, 2)
    else
        @divTrunc(label_width * desired_window, desired_window + desired_monitor);
    const monitor_width = label_width - window_width;
    const video_x = 2 * gap + icon_width + chevron_width;
    const window_x = video_x + icon_width + gap;
    const monitor_x = window_x + window_width + gap;
    return .{
        .box = .{ .x = @divTrunc(output_width - width, 2), .y = 20, .width = width, .height = height },
        .modes = .{ buttonBox(gap, icon_width), buttonBox(video_x, icon_width) },
        .destination = buttonBox(gap + icon_width, chevron_width),
        .window = buttonBox(window_x, window_width),
        .monitor = buttonBox(monitor_x, monitor_width),
        .cancel = buttonBox(width - gap - icon_width, icon_width),
    };
}

/// Screenshot-only host: no recording button until its
/// host implements that action. The existing full toolbar is unchanged.
pub fn layoutScreenshot(output_width: i32, room: Room) Toolbar {
    const desired_window = @max(100, room.window);
    const desired_monitor = @max(100, room.monitor);
    const width = @min(output_width, @max(310, desired_window + desired_monitor + 2 * 42 + 22 + 5 * 8, room.hint + 2 * hint_inset));
    const gap = @min(8, @divTrunc(width, 12));
    const available = width - 5 * gap;
    const icon = @min(42, @divTrunc(available, 5));
    const chevron = @min(24, @divTrunc(icon, 2) + 1);
    const labels = available - 2 * icon - chevron;
    const window_width = @divTrunc(labels * desired_window, desired_window + desired_monitor);
    const monitor_width = labels - window_width;
    const window_x = icon + chevron + 2 * gap;
    return .{
        .box = .{ .x = @divTrunc(output_width - width, 2), .y = 20, .width = width, .height = height },
        .modes = .{ buttonBox(gap, icon), buttonBox(0, 0) },
        .destination = buttonBox(gap + icon, chevron),
        .window = buttonBox(window_x, window_width),
        .monitor = buttonBox(window_x + window_width + gap, monitor_width),
        .cancel = buttonBox(width - gap - icon, icon),
    };
}

/// The split button shares a single visual background; its two segments keep
/// independent pointer targets. The chevron opens a temporary menu, not a
/// second permanent row.
pub fn screenshotSplit(toolbar: Toolbar) Box {
    var box = toolbar.modes[0];
    box.width += toolbar.destination.width;
    return box;
}

pub const DestinationMenu = struct {
    box: Box,
    const padding = 4;
    const row_height = 34;
    pub const menu_height = 2 * row_height + 2 * padding;

    pub fn layout(toolbar: Toolbar, output_width: i32, output_height: i32) ?DestinationMenu {
        const width = @min(240, output_width);
        const y = toolbar.box.y + bar_height + 4;
        if (width <= 2 * padding or y + menu_height > output_height) return null;
        const x = std.math.clamp(toolbar.box.x + toolbar.modes[0].x, 0, output_width - width);
        return .{ .box = .{ .x = x, .y = y, .width = width, .height = menu_height } };
    }

    pub fn optionBox(menu: DestinationMenu, option: Destination) Box {
        return .{
            .x = menu.box.x + padding,
            .y = menu.box.y + padding + @as(i32, @intCast(@backingInt(option))) * row_height,
            .width = menu.box.width - 2 * padding,
            .height = row_height,
        };
    }

    pub fn optionAt(menu: DestinationMenu, x: f64, y: f64) ?Destination {
        for (destinations) |option| if (menu.optionBox(option).containsPoint(x, y)) return option;
        return null;
    }
};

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
        .destination => toolbar.destination,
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
    for ([_]i32{ 1920, 320, 1920, 320 }, [_]Room{ .{}, .{}, .{ .window = 150, .monitor = 170, .hint = 460 }, .{ .window = 150, .monitor = 170, .hint = 460 } }) |output_width, room| {
        const toolbar = layout(output_width, room);
        if (output_width == 1920) {
            try std.testing.expect(toolbar.window.width >= room.window and toolbar.monitor.width >= room.monitor);
            try std.testing.expect(toolbar.box.width >= room.hint + 2 * hint_inset);
        }
        try std.testing.expect(toolbar.box.x >= 0);
        try std.testing.expect(toolbar.box.x + toolbar.box.width <= output_width);
        try std.testing.expectEqual(toolbar.modes[0].x + toolbar.modes[0].width, toolbar.destination.x);
        try std.testing.expect(toolbar.destination.x + toolbar.destination.width < toolbar.modes[1].x);
        try std.testing.expectEqual(toolbar.modes[0].width + toolbar.destination.width, toolbar.screenshotSplit().width);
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

test "destination menu anchors under screenshot and keeps its two choices distinct" {
    for ([_]i32{ 320, 1920 }) |width| {
        const toolbar = layout(width, .{});
        const menu = DestinationMenu.layout(toolbar, width, 600).?;
        try std.testing.expect(menu.box.x >= 0 and menu.box.x + menu.box.width <= width);
        try std.testing.expect(menu.box.y >= toolbar.box.y + bar_height);
        for (destinations) |option| {
            const box = menu.optionBox(option);
            try std.testing.expectEqual(@as(?Destination, option), menu.optionAt(@floatFromInt(box.x + 1), @floatFromInt(box.y + 1)));
        }
        try std.testing.expect(menu.optionAt(@floatFromInt(menu.box.x), @floatFromInt(menu.box.y)) == null);
        try std.testing.expect(DestinationMenu.layout(toolbar, width, 80) == null);
    }
}
