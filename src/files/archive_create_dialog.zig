//! State and geometry for the Create Archive window.
const std = @import("std");
const header = @import("header.zig");
const ui_dialog = @import("ui").widgets.dialog;
const chrome = @import("ui").window_chrome;
const archive_create = @import("archive_create.zig");

pub const State = struct {
    allocator: std.mem.Allocator,
    paths: [][]u8,
    navigation: u32,
    placement: ui_dialog.Placement = .{},
    compression: archive_create.Compression = .normal,

    pub fn deinit(self: *State) void {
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

pub const Geometry = struct {
    panel: header.Rect,
    centered: header.Rect,
    titlebar: f64,
    close: header.Rect,
    selection_y: f64,
    name_label_y: f64,
    name: header.Rect,
    format_label_y: f64,
    formats: [3]header.Rect,
    compression_label_y: f64,
    compressions: [4]header.Rect,
    password_label_y: f64,
    password: header.Rect,
    password_confirm: header.Rect,
    note_y: f64,
    cancel: header.Rect,
    create: header.Rect,
};

const pad: f64 = 20;
const format_gap: f64 = 8;
const compression_gap: f64 = 8;

fn titlebarHeight() f64 {
    return @floatFromInt((chrome.Metrics{}).titlebarHeight());
}

fn toUi(r: header.Rect) @import("ui").widgets.field.Rect {
    return .{ .x = @floatCast(r.x), .y = @floatCast(r.y), .w = @floatCast(r.w), .h = @floatCast(r.h) };
}

pub fn centeredPanel(w: i32, h: i32) header.Rect {
    const wf: f64 = @floatFromInt(w);
    const hf: f64 = @floatFromInt(h);
    const width = @min(540, wf - 24);
    const height = @min(440, hf - 24);
    return .{
        .x = @round((wf - width) / 2),
        .y = @round((hf - height) / 2),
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
    const format_w = (content_w - 2 * format_gap) / 3;
    const compression_w = (content_w - 3 * compression_gap) / 4;
    const buttons_y = panel.y + panel.h - 50;
    const has_password_space = panel.h >= 440;
    const close = ui_dialog.closeBox(@floatCast(panel.w));

    return .{
        .panel = panel,
        .centered = centered,
        .titlebar = titlebarHeight(),
        .close = .{ .x = panel.x + close.x, .y = panel.y + close.y, .w = close.w, .h = close.h },
        .selection_y = top + 28,
        .name_label_y = top + 67,
        .name = .{ .x = panel.x + pad, .y = top + 76, .w = content_w, .h = 34 },
        .format_label_y = top + 139,
        .formats = .{
            .{ .x = panel.x + pad, .y = top + 148, .w = format_w, .h = 32 },
            .{ .x = panel.x + pad + format_w + format_gap, .y = top + 148, .w = format_w, .h = 32 },
            .{ .x = panel.x + pad + 2 * (format_w + format_gap), .y = top + 148, .w = format_w, .h = 32 },
        },
        .compression_label_y = top + 207,
        .compressions = .{
            .{ .x = panel.x + pad, .y = top + 216, .w = compression_w, .h = 32 },
            .{ .x = panel.x + pad + compression_w + compression_gap, .y = top + 216, .w = compression_w, .h = 32 },
            .{ .x = panel.x + pad + 2 * (compression_w + compression_gap), .y = top + 216, .w = compression_w, .h = 32 },
            .{ .x = panel.x + pad + 3 * (compression_w + compression_gap), .y = top + 216, .w = compression_w, .h = 32 },
        },
        .password_label_y = top + 275,
        .password = if (has_password_space)
            .{ .x = panel.x + pad, .y = top + 284, .w = (content_w - 12) / 2, .h = 32 }
        else
            .{ .x = 0, .y = 0, .w = 0, .h = 0 },
        .password_confirm = if (has_password_space)
            .{ .x = panel.x + pad + (content_w - 12) / 2 + 12, .y = top + 284, .w = (content_w - 12) / 2, .h = 32 }
        else
            .{ .x = 0, .y = 0, .w = 0, .h = 0 },
        .note_y = if (has_password_space) top + 337 else top + 270,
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
        try std.testing.expect(g.name.y + g.name.h < g.formats[0].y);
        try std.testing.expect(g.formats[0].y + g.formats[0].h < g.compressions[0].y);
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
