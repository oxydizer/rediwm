//! The "Commit changes" dialog's model and geometry: the branch, the
//! selected files with their line counts, a multi-line message field and
//! Cancel/Commit. Painting and input are in `app_git.zig`, which calls
//! `geometry` for both so the two cannot drift.

const std = @import("std");
const git = @import("git.zig");
const Editor = @import("editor.zig").Editor;
const text_area = @import("ui").text_area;
const header = @import("header.zig");

pub const File = struct {
    /// Relative to the repository root. Owned.
    path: []u8,
    status: git.Status,
    lines: ?git.LineCounts,
};

pub const State = struct {
    allocator: std.mem.Allocator,
    /// Owned.
    root: []u8,
    branch: []u8,
    /// What the dialog lists.
    files: []File,
    /// What the commit takes: the listed paths plus renames' old paths. Owned.
    paths: [][]u8,
    message: Editor = .{ .multiline = true, .limit = @import("git_ops.zig").max_message },
    layout: text_area.Layout = .{},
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
        for (self.files) |f| a.free(f.path);
        a.free(self.files);
        for (self.paths) |p| a.free(p);
        a.free(self.paths);
        a.free(self.root);
        a.free(self.branch);
        self.message.deinit(a);
        self.layout.deinit(a);
    }

    pub fn errorText(self: *const State) ?[]const u8 {
        return if (self.error_len == 0) null else self.error_buf[0..self.error_len];
    }

    pub fn setError(self: *State, text: []const u8) void {
        var n = @min(text.len, self.error_buf.len);
        while (n > 0 and n < text.len and text[n] & 0xc0 == 0x80) n -= 1;
        @memcpy(self.error_buf[0..n], text[0..n]);
        self.error_len = n;
    }

    /// Commit is offered once the message has something besides spaces.
    pub fn canCommit(self: *const State) bool {
        if (self.busy) return false;
        return std.mem.trim(u8, self.message.text.items, " \t\r\n").len > 0;
    }
};

pub const Geometry = struct {
    panel: header.Rect,
    title_y: f64,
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

pub fn geometry(w: i32, h: i32, file_count: usize) Geometry {
    const wf: f64 = @floatFromInt(w);
    const hf: f64 = @floatFromInt(h);
    const panel_w = @min(560, wf - 24);
    // Up to six file rows, fewer when the window is short.
    const fixed: f64 = 330;
    const wanted_rows: f64 = @floatFromInt(@max(1, @min(file_count, 6)));
    const room_rows = @max(1, @floor((hf - 24 - fixed) / row_height));
    const rows = @min(wanted_rows, room_rows);
    const panel_h = @min(hf - 24, fixed + rows * row_height);
    const x = @round((wf - panel_w) / 2);
    const y = @round((hf - panel_h) / 2);
    const list_y = y + 104;
    const list_h = rows * row_height;
    const field_y = list_y + list_h + 52;
    const buttons_y = y + panel_h - pad - 30;
    const field_h = @max(48, buttons_y - 34 - field_y);
    return .{
        .panel = .{ .x = x, .y = y, .w = panel_w, .h = panel_h },
        .title_y = y + 32,
        .branch_y = y + 58,
        .first_rule_y = y + 74,
        .count_y = y + 96,
        .list = .{ .x = x + pad, .y = list_y, .w = panel_w - 2 * pad, .h = list_h },
        .rows = @intFromFloat(rows),
        .second_rule_y = list_y + list_h + 10,
        .label_y = list_y + list_h + 36,
        .field = .{ .x = x + pad, .y = field_y, .w = panel_w - 2 * pad, .h = field_h },
        .note_y = field_y + field_h + 20,
        .cancel = .{ .x = x + panel_w - pad - 196, .y = buttons_y, .w = 92, .h = 30 },
        .commit = .{ .x = x + panel_w - pad - 96, .y = buttons_y, .w = 96, .h = 30 },
    };
}

test "the dialog fits small and large windows and keeps its parts apart" {
    for ([_][2]i32{ .{ 420, 360 }, .{ 960, 540 }, .{ 1600, 1000 } }) |size| {
        for ([_]usize{ 1, 4, 30 }) |count| {
            const g = geometry(size[0], size[1], count);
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
