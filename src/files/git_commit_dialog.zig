//! The "Commit changes" window's model and geometry: a title bar with Close,
//! like Properties, then the branch, the selected files with their line
//! counts, a multi-line message field and Cancel/Commit. The window can be
//! dragged by its title bar (`placement`). Painting and input are in
//! `app_git.zig`, which calls `geometry` for both so the two cannot drift.

const std = @import("std");
const git = @import("git.zig");
const Editor = @import("editor.zig").Editor;
const text_area = @import("ui").text_area;
const header = @import("header.zig");
const ui_dialog = @import("ui").widgets.dialog;
const chrome = @import("ui").window_chrome;

pub const File = struct {
    /// Relative to the repository root. Owned.
    path: []u8,
    status: git.Status,
    lines: ?git.LineCounts,
};

pub const State = struct {
    allocator: std.mem.Allocator,
    /// Where the window has been dragged to.
    placement: ui_dialog.Placement = .{},
    /// Owned.
    root: []u8,
    branch: []u8,
    /// What the dialog lists.
    files: []File,
    /// What the commit takes: the listed paths plus renames' old paths. Owned.
    paths: [][]u8,
    message: Editor = .{ .multiline = true, .limit = @import("git_ops.zig").max_message },
    layout: text_area.Layout = .{},
    /// The message with a composition in it, and its lines. `Shown` fills both.
    composed_text: std.ArrayList(u8) = .empty,
    composed_layout: text_area.Layout = .{},
    /// Pixels the message is scrolled down.
    message_scroll: f64 = 0,
    /// Column kept by a run of Up/Down presses.
    goal_x: ?f64 = null,
    /// First file row shown when the list is longer than its box.
    list_scroll: usize = 0,
    /// The window's scale at the last paint, so keys measure text as drawn.
    scale: f32 = 1,
    /// Waiting for the service's reply: the dialog takes no input.
    busy: bool = false,
    error_buf: [200]u8 = undefined,
    error_len: usize = 0,

    pub fn deinit(self: *State) void {
        const a = self.allocator;
        for (self.files) |file| a.free(file.path);
        a.free(self.files);
        for (self.paths) |path| a.free(path);
        a.free(self.paths);
        a.free(self.root);
        a.free(self.branch);
        self.message.deinit(a);
        self.layout.deinit(a);
        self.composed_text.deinit(a);
        self.composed_layout.deinit(a);
    }

    pub fn errorText(self: *const State) ?[]const u8 {
        return if (self.error_len == 0) null else self.error_buf[0..self.error_len];
    }

    pub fn setError(self: *State, text: []const u8) void {
        var length = @min(text.len, self.error_buf.len);
        while (length > 0 and length < text.len and text[length] & 0xc0 == 0x80) length -= 1;
        @memcpy(self.error_buf[0..length], text[0..length]);
        self.error_len = length;
    }

    /// A press or release of the primary button: true when it grabbed or let
    /// go of the title bar.
    pub fn pointerButton(self: *State, w: i32, h: i32, x: f64, y: f64, pressed: bool) bool {
        return self.placement.button(centeredPanel(w, h, self.files.len).ui(), w, h, x, y, pressed);
    }

    /// Pointer motion: true when a drag moved the window.
    pub fn motion(self: *State, w: i32, h: i32, x: f64, y: f64) bool {
        return self.placement.motion(centeredPanel(w, h, self.files.len).ui(), w, h, x, y);
    }

    /// Commit is offered once the message has something besides spaces.
    pub fn canCommit(self: *const State) bool {
        if (self.busy) return false;
        return std.mem.trim(u8, self.message.text.items, " \t\r\n").len > 0;
    }
};

pub const Geometry = struct {
    panel: header.Rect,
    /// The panel before it was dragged; `Placement` works from this.
    centered: header.Rect,
    /// Height of the title bar along the top of `panel`.
    titlebar: f64,
    close: header.Rect,
    branch_y: f64,
    first_rule_y: f64,
    count_y: f64,
    list: header.Rect,
    /// How many file rows fit in `list`.
    rows: usize,
    second_rule_y: f64,
    label_y: f64,
    field: header.Rect,
    note_y: f64,
    cancel: header.Rect,
    commit: header.Rect,
};

pub const row_height: f64 = 26;
const pad: f64 = 20;

fn titlebarHeight() f64 {
    return @floatFromInt((chrome.Metrics{}).titlebarHeight());
}

/// The undragged panel, centered in the window.
pub fn centeredPanel(w: i32, h: i32, file_count: usize) header.Rect {
    return panelAndRows(w, h, file_count).panel;
}

fn panelAndRows(w: i32, h: i32, file_count: usize) struct { panel: header.Rect, rows: f64 } {
    const window_width: f64 = @floatFromInt(w);
    const window_height: f64 = @floatFromInt(h);
    const panel_w = @min(560, window_width - 24);
    // Up to six file rows, fewer when the window is short.
    const fixed: f64 = 302 + titlebarHeight();
    const wanted_rows: f64 = @floatFromInt(@max(1, @min(file_count, 6)));
    const room_rows = @max(1, @floor((window_height - 24 - fixed) / row_height));
    const rows = @min(wanted_rows, room_rows);
    const panel_h = @min(window_height - 24, fixed + rows * row_height);
    return .{
        .panel = .{ .x = @round((window_width - panel_w) / 2), .y = @round((window_height - panel_h) / 2), .w = panel_w, .h = panel_h },
        .rows = rows,
    };
}

pub fn geometry(w: i32, h: i32, file_count: usize, placement: ui_dialog.Placement) Geometry {
    const sized = panelAndRows(w, h, file_count);
    const placed = placement.box(sized.panel.ui(), w, h);
    const x: f64 = placed.x;
    const y: f64 = placed.y;
    const panel_w = sized.panel.w;
    const panel_h = sized.panel.h;
    const rows = sized.rows;
    const bar = titlebarHeight();
    const top = y + bar;
    const close = ui_dialog.closeBox(@floatCast(panel_w));
    const list_y = top + 76;
    const list_h = rows * row_height;
    const field_y = list_y + list_h + 52;
    const buttons_y = y + panel_h - pad - 30;
    const field_h = @max(48, buttons_y - 34 - field_y);
    const buttons = @import("app_dialog_buttons.zig").cancelAndPrimary(x + pad, x + panel_w - pad, buttons_y, 30, 92, 96, 8, @import("ui").widgets.dialog_footer.preferred);
    return .{
        .panel = .{ .x = x, .y = y, .w = panel_w, .h = panel_h },
        .centered = sized.panel,
        .titlebar = bar,
        .close = .{ .x = x + close.x, .y = y + close.y, .w = close.w, .h = close.h },
        .branch_y = top + 30,
        .first_rule_y = top + 46,
        .count_y = top + 68,
        .list = .{ .x = x + pad, .y = list_y, .w = panel_w - 2 * pad, .h = list_h },
        .rows = @intFromFloat(rows),
        .second_rule_y = list_y + list_h + 10,
        .label_y = list_y + list_h + 36,
        .field = .{ .x = x + pad, .y = field_y, .w = panel_w - 2 * pad, .h = field_h },
        .note_y = field_y + field_h + 20,
        .cancel = buttons.cancel,
        .commit = buttons.primary,
    };
}

test "the dialog fits small and large windows and keeps its parts apart" {
    for ([_][2]i32{ .{ 420, 360 }, .{ 960, 540 }, .{ 1600, 1000 } }) |size| {
        for ([_]usize{ 1, 4, 30 }) |count| {
            const g = geometry(size[0], size[1], count, .{});
            try std.testing.expect(g.close.x > g.panel.x and g.close.x + g.close.w <= g.panel.x + g.panel.w);
            try std.testing.expect(g.close.y + g.close.h <= g.panel.y + g.titlebar);
            try std.testing.expect(g.panel.y + g.titlebar <= g.branch_y - 16);
            try std.testing.expect(g.panel.y >= 0 and g.panel.y + g.panel.h <= @as(f64, @floatFromInt(size[1])));
            try std.testing.expect(g.rows >= 1 and g.rows <= 6);
            try std.testing.expect(g.list.y + g.list.h <= g.field.y);
            try std.testing.expect(g.field.h >= 48);
            try std.testing.expect(g.field.y + g.field.h <= g.cancel.y);
            try std.testing.expect(g.cancel.x + g.cancel.w < g.commit.x);
            try std.testing.expect(g.commit.x + g.commit.w <= g.panel.x + g.panel.w);
        }
    }
}

test "the window moves with its title bar and stays inside the app" {
    var placement: ui_dialog.Placement = .{};
    const start = geometry(960, 540, 3, placement);
    // Grab the title bar left of Close and drag right and down.
    const gx = start.panel.x + 40;
    const gy = start.panel.y + start.titlebar / 2;
    try std.testing.expect(placement.button(start.centered.ui(), 960, 540, gx, gy, true));
    try std.testing.expect(placement.motion(start.centered.ui(), 960, 540, gx + 60, gy + 30));
    const moved = geometry(960, 540, 3, placement);
    try std.testing.expectEqual(start.panel.x + 60, moved.panel.x);
    try std.testing.expectEqual(start.panel.y + 30, moved.panel.y);
    // Every part moves with it.
    try std.testing.expectEqual(start.commit.x + 60, moved.commit.x);
    try std.testing.expectEqual(start.field.y + 30, moved.field.y);
    try std.testing.expectEqual(start.close.x + 60, moved.close.x);
    try std.testing.expect(placement.button(start.centered.ui(), 960, 540, 0, 0, false));
    // A drag far away is held inside the window.
    try std.testing.expect(placement.button(start.centered.ui(), 960, 540, moved.panel.x + 40, gy + 30, true));
    _ = placement.motion(start.centered.ui(), 960, 540, 5000, 5000);
    const clamped = geometry(960, 540, 3, placement);
    try std.testing.expect(clamped.panel.x + clamped.panel.w <= 960 and clamped.panel.y + clamped.panel.h <= 540);
    // A press in the body or on Close is not a grab.
    var fresh: ui_dialog.Placement = .{};
    try std.testing.expect(!fresh.button(start.centered.ui(), 960, 540, start.field.x + 5, start.field.y + 5, true));
    try std.testing.expect(!fresh.button(start.centered.ui(), 960, 540, start.close.x + 2, start.close.y + 2, true));
}
