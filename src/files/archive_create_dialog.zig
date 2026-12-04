//! State and geometry for the Create Archive window.
const std = @import("std");
const header = @import("header.zig");
const ui_dialog = @import("ui").widgets.dialog;
const chrome = @import("ui").window_chrome;
const archive_create = @import("archive_create.zig");
const secret_input = @import("ui").widgets.secret_input;

pub const InputFocus = enum { name, password, password_confirm };

pub const State = struct {
    allocator: std.mem.Allocator,
    paths: [][]u8,
    navigation: u32,
    placement: ui_dialog.Placement = .{},
    format: archive_create.Format = .zip,
    compression: archive_create.Compression = .normal,
    open_dropdown: ?Dropdown = null,
    password: secret_input.Input,
    password_confirm: secret_input.Input,
    input_focus: InputFocus = .name,
    password_revealed: bool = false,
    password_confirm_revealed: bool = false,

    pub fn deinit(self: *State) void {
        self.password.clear();
        self.password_confirm.clear();
        self.allocator.free(self.password.storage);
        self.allocator.free(self.password_confirm.storage);
        for (self.paths) |path| self.allocator.free(path);
        self.allocator.free(self.paths);
    }

    pub fn pointerButton(self: *State, w: i32, h: i32, x: f64, y: f64, pressed: bool) bool {
        return self.placement.button(toUi(centeredPanel(w, h)), w, h, x, y, pressed);
    }

    pub fn motion(self: *State, w: i32, h: i32, x: f64, y: f64) bool {
        return self.placement.motion(toUi(centeredPanel(w, h)), w, h, x, y);
    }
};

pub const Dropdown = enum { format, compression };

pub const Geometry = struct {
    panel: header.Rect,
    centered: header.Rect,
    titlebar: f64,
    close: header.Rect,
    selection_y: f64,
    name_label_y: f64,
    name: header.Rect,
    format_label_y: f64,
    format: header.Rect,
    format_options: [2]header.Rect,
    compression_label_y: f64,
    compression: header.Rect,
    compression_options: [4]header.Rect,
    password_label_y: f64,
    password: header.Rect,
    password_confirm: header.Rect,
    note_y: f64,
    cancel: header.Rect,
    create: header.Rect,
};

const pad: f64 = 20;
fn titlebarHeight() f64 {
    return @floatFromInt((chrome.Metrics{}).titlebarHeight());
}

fn toUi(rect: header.Rect) @import("ui").widgets.field.Rect {
    return .{ .x = @floatCast(rect.x), .y = @floatCast(rect.y), .w = @floatCast(rect.w), .h = @floatCast(rect.h) };
}

pub fn centeredPanel(w: i32, h: i32) header.Rect {
    const window_width: f64 = @floatFromInt(w);
    const window_height: f64 = @floatFromInt(h);
    const width = @min(540, window_width - 24);
    const height = @min(440, window_height - 24);
    return .{
        .x = @round((window_width - width) / 2),
        .y = @round((window_height - height) / 2),
        .w = width,
        .h = height,
    };
}

pub fn geometry(w: i32, h: i32, placement: ui_dialog.Placement) Geometry {
    const centered = centeredPanel(w, h);
    const placed = placement.box(toUi(centered), w, h);
    const panel = header.Rect{
        .x = placed.x,
        .y = placed.y,
        .w = placed.w,
        .h = placed.h,
    };
    const top = panel.y + titlebarHeight();
    const content_w = panel.w - 2 * pad;
    const buttons_y = panel.y + panel.h - 50;
    const has_password_space = panel.h >= 440;
    const close = ui_dialog.closeBox(@floatCast(panel.w));
    const field_gap: f64 = 12;
    const field_w = (content_w - field_gap) / 2;
    const format = header.Rect{
        .x = panel.x + pad,
        .y = top + 148,
        .w = field_w,
        .h = 34,
    };
    const compression = header.Rect{
        .x = format.x + field_w + field_gap,
        .y = format.y,
        .w = field_w,
        .h = 34,
    };
    const option_height: f64 = 28;
    const format_menu_y = @min(
        format.y + format.h + 4,
        panel.y + panel.h - 4 - 2 * option_height,
    );
    const compression_menu_y = @min(
        compression.y + compression.h + 4,
        panel.y + panel.h - 4 - 4 * option_height,
    );

    return .{
        .panel = panel,
        .centered = centered,
        .titlebar = titlebarHeight(),
        .close = .{ .x = panel.x + close.x, .y = panel.y + close.y, .w = close.w, .h = close.h },
        .selection_y = top + 28,
        .name_label_y = top + 67,
        .name = .{ .x = panel.x + pad, .y = top + 76, .w = content_w, .h = 34 },
        .format_label_y = top + 139,
        .format = format,
        .format_options = .{
            .{ .x = format.x, .y = format_menu_y, .w = format.w, .h = option_height },
            .{ .x = format.x, .y = format_menu_y + option_height, .w = format.w, .h = option_height },
        },
        .compression_label_y = top + 139,
        .compression = compression,
        .compression_options = .{
            .{ .x = compression.x, .y = compression_menu_y, .w = compression.w, .h = option_height },
            .{ .x = compression.x, .y = compression_menu_y + option_height, .w = compression.w, .h = option_height },
            .{ .x = compression.x, .y = compression_menu_y + 2 * option_height, .w = compression.w, .h = option_height },
            .{ .x = compression.x, .y = compression_menu_y + 3 * option_height, .w = compression.w, .h = option_height },
        },
        .password_label_y = top + 207,
        .password = if (has_password_space)
            .{ .x = panel.x + pad, .y = top + 216, .w = (content_w - 12) / 2, .h = 32 }
        else
            .{ .x = 0, .y = 0, .w = 0, .h = 0 },
        .password_confirm = if (has_password_space)
            .{ .x = panel.x + pad + (content_w - 12) / 2 + 12, .y = top + 216, .w = (content_w - 12) / 2, .h = 32 }
        else
            .{ .x = 0, .y = 0, .w = 0, .h = 0 },
        .note_y = if (has_password_space) top + 269 else top + 207,
        .cancel = .{ .x = panel.x + panel.w - pad - 196, .y = buttons_y, .w = 92, .h = 30 },
        .create = .{ .x = panel.x + panel.w - pad - 96, .y = buttons_y, .w = 96, .h = 30 },
    };
}

test "Create Archive window fits and separates its controls" {
    for ([_][2]i32{ .{ 420, 360 }, .{ 960, 540 }, .{ 1600, 1000 } }) |size| {
        const g = geometry(size[0], size[1], .{});
        try std.testing.expect(g.panel.x >= 0 and g.panel.y >= 0);
        try std.testing.expect(g.panel.x + g.panel.w <= @as(f64, @floatFromInt(size[0])));
        try std.testing.expect(g.panel.y + g.panel.h <= @as(f64, @floatFromInt(size[1])));
        try std.testing.expect(g.close.y + g.close.h <= g.panel.y + g.titlebar);
        try std.testing.expect(g.name.y + g.name.h < g.format.y);
        try std.testing.expectEqual(g.format.y, g.compression.y);
        try std.testing.expect(g.format.x + g.format.w < g.compression.x);
        try std.testing.expectEqual(g.format.w, g.compression.w);
        try std.testing.expect(g.compression.x + g.compression.w <= g.panel.x + g.panel.w - pad);
        try std.testing.expect(g.format_options[0].y >= g.panel.y);
        try std.testing.expect(g.format_options[1].y + g.format_options[1].h <= g.panel.y + g.panel.h);
        try std.testing.expect(g.compression_options[0].y >= g.panel.y);
        try std.testing.expect(g.compression_options[3].y + g.compression_options[3].h <= g.panel.y + g.panel.h);
        try std.testing.expect(g.cancel.x + g.cancel.w < g.create.x);
        try std.testing.expect(g.create.y + g.create.h <= g.panel.y + g.panel.h);
        if (g.password.h > 0)
            try std.testing.expect(g.password.y + g.password.h < g.cancel.y);
    }
}

test "Create Archive window title bar moves the whole window" {
    var placement: ui_dialog.Placement = .{};
    const start = geometry(960, 540, placement);
    const x = start.panel.x + 40;
    const y = start.panel.y + start.titlebar / 2;
    try std.testing.expect(placement.button(toUi(start.centered), 960, 540, x, y, true));
    try std.testing.expect(placement.motion(toUi(start.centered), 960, 540, x + 50, y + 30));
    const moved = geometry(960, 540, placement);
    try std.testing.expectEqual(start.panel.x + 50, moved.panel.x);
    try std.testing.expectEqual(start.panel.y + 30, moved.panel.y);
    try std.testing.expectEqual(start.name.y + 30, moved.name.y);
    try std.testing.expect(placement.button(toUi(start.centered), 960, 540, 0, 0, false));
}
