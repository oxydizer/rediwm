// Header geometry is shared by painting and pointer hit testing.
const std = @import("std");
const IconId = @import("ui").layout.IconId;
pub const Action = enum { back, forward, up, refresh, new, cut, copy, paste, trash, grid, list, sort, filter, search };
pub const Rect = struct {
    x: f64,
    y: f64,
    w: f64,
    h: f64,
    pub fn ui(area: Rect) @import("ui").cairo.Rect {
        return .{ .x = @floatCast(area.x), .y = @floatCast(area.y), .w = @floatCast(area.w), .h = @floatCast(area.h) };
    }
    pub fn contains(area: Rect, x: f64, y: f64) bool {
        return x >= area.x and x < area.x + area.w and y >= area.y and y < area.y + area.h;
    }
};
pub const Button = struct { action: Action, rect: Rect };
const row_pad = 12;
const row_pad_y = 6;
const cluster_gap = 8;
const button_side = 28;
const button_pitch = button_side + 2;
pub const field_height = 30;
pub const field_pad_x = 10;
pub const field_pad_y = 4;
pub const field_font = 13;
pub const nav_height = 2 * row_pad_y + field_height;
pub const action_height = 2 * row_pad_y + button_side;
const field_left = row_pad + 2 * button_pitch + button_side + cluster_gap;
const search_gap = 2;
const field_right = row_pad + button_side + search_gap;
/// With Git integration built in, the Details (list) button is a split
/// button: its chevron opens the View menu (File View, Git View, Initialize
/// Git repository). The layout never depends on the folder, so the toolbar
/// does not move when a repository is entered.
pub const split_details = @import("install_paths").git_integration;
const list_w_split = 48;
/// The chevron end of the split Details button.
const chevron_w = 24;
/// Search is always a split button, independent of Git integration.
pub const search_w_split = 48;

pub fn isNarrow(width: i32) bool {
    return width < 600;
}
pub fn height(width: i32) i32 {
    return nav_height + action_height * @as(i32, if (isNarrow(width)) 2 else 1);
}
pub fn rect(width: i32, action: Action) Rect {
    return layoutRect(width, split_details, action);
}
fn layoutRect(width: i32, split: bool, action: Action) Rect {
    const w: f64 = @floatFromInt(width);
    const narrow = isNarrow(width);
    const nav_y = (nav_height - button_side) / 2;
    const action_y = nav_height + row_pad_y;
    const controls_y: f64 = action_y + @as(f64, if (narrow) action_height else 0);
    const filter_w = 78;
    const sort_w = 104;
    const list_w: f64 = if (split) list_w_split else button_side;
    const filter_x = w - row_pad - filter_w;
    const sort_x = filter_x - cluster_gap - sort_w;
    const list_x = sort_x - cluster_gap - list_w;
    const grid_x = list_x - button_pitch;
    const new_w = 92;
    return switch (action) {
        .back, .forward, .up => .{ .x = row_pad + @as(f64, @floatFromInt(@backingInt(action))) * button_pitch, .y = nav_y, .w = button_side, .h = button_side },
        .refresh => .{ .x = w - row_pad - button_side, .y = nav_y, .w = button_side, .h = button_side },
        .search => .{ .x = w - row_pad - button_side - search_gap - search_w_split, .y = nav_y, .w = search_w_split, .h = button_side },
        .new => .{ .x = row_pad, .y = action_y, .w = new_w, .h = button_side },
        .cut, .copy, .paste, .trash => .{ .x = row_pad + new_w + cluster_gap + @as(f64, @floatFromInt(@backingInt(action) - @backingInt(Action.cut))) * button_pitch, .y = action_y, .w = button_side, .h = button_side },
        .grid => .{ .x = grid_x, .y = controls_y, .w = button_side, .h = button_side },
        .list => .{ .x = list_x, .y = controls_y, .w = list_w, .h = button_side },
        .sort => .{ .x = sort_x, .y = controls_y, .w = sort_w, .h = button_side },
        .filter => .{ .x = filter_x, .y = controls_y, .w = filter_w, .h = button_side },
    };
}
/// Whether (`x`, `y`) is on the chevron of the split Details button, which
/// opens the View menu instead of switching to Details.
pub fn chevronHit(width: i32, x: f64, y: f64) bool {
    return chevronAt(width, split_details, x, y);
}

/// The right half of Search opens the search-scope menu.
pub fn searchChevronHit(width: i32, x: f64, y: f64) bool {
    const area = layoutRect(width, split_details, .search);
    return area.contains(x, y) and x >= area.x + area.w - chevron_w;
}
fn chevronAt(width: i32, split: bool, x: f64, y: f64) bool {
    if (!split) return false;
    const area = layoutRect(width, split, .list);
    return area.contains(x, y) and x >= area.x + area.w - chevron_w;
}
pub fn field(width: i32) Rect {
    return .{ .x = field_left, .y = row_pad_y, .w = @floatFromInt(width - field_left - field_right), .h = field_height };
}
pub fn hit(width: i32, x: f64, y: f64) ?Action {
    return hitWith(width, split_details, x, y);
}
fn hitWith(width: i32, split: bool, x: f64, y: f64) ?Action {
    inline for (std.meta.tags(Action)) |action| {
        if (layoutRect(width, split, action).contains(x, y)) return action;
    }
    return null;
}

/// Each action's glyph in the shell's icon set (ui/layout.zig's IconId).
pub fn glyph(action: Action) IconId {
    return switch (action) {
        .back => .chevron_left,
        .forward => .chevron_right,
        .up => .chevron_up,
        .refresh => .refresh,
        .new => .plus,
        .cut => .cut,
        .copy => .copy,
        .paste => .paste,
        .trash => .trash,
        .grid => .view_grid,
        .list => .view_list,
        .sort => .sort,
        .filter => .filter,
        .search => .search,
    };
}

test "header controls do not overlap at narrow and wide widths" {
    for ([_]bool{ false, true }) |split| {
        for ([_]i32{ 360, 417, 418, 500, 599, 600, 699, 700, 960 }) |width| {
            for (std.meta.tags(Action), 0..) |action, i| {
                const r = layoutRect(width, split, action);
                try std.testing.expectEqual(@as(f64, 28), r.h);
                switch (action) {
                    .new, .sort, .filter => {},
                    .list => try std.testing.expectEqual(@as(f64, if (split) list_w_split else 28), r.w),
                    .search => try std.testing.expectEqual(@as(f64, search_w_split), r.w),
                    else => try std.testing.expectEqual(@as(f64, 28), r.w),
                }
                try std.testing.expectEqual(@as(?Action, action), hitWith(width, split, r.x, r.y));
                try std.testing.expectEqual(@as(?Action, null), hitWith(width, split, r.x + r.w, r.y));
                try std.testing.expectEqual(@as(?Action, null), hitWith(width, split, r.x, r.y + r.h));
                const f = field(width);
                if (action == .search) {
                    try std.testing.expectEqual(r.x + r.w, f.x + f.w);
                    try std.testing.expect(r.x >= f.x and r.y >= f.y and r.y + r.h <= f.y + f.h);
                } else {
                    try std.testing.expect(r.x + r.w <= f.x or f.x + f.w <= r.x or r.y + r.h <= f.y or f.y + f.h <= r.y);
                }
                try std.testing.expect(r.x >= 0 and r.x + r.w <= @as(f64, @floatFromInt(width)));
                try std.testing.expect(r.y + r.h <= @as(f64, @floatFromInt(height(width))));
                for (std.meta.tags(Action)[i + 1 ..]) |other| {
                    const b = layoutRect(width, split, other);
                    try std.testing.expect(r.x + r.w <= b.x or b.x + b.w <= r.x or r.y + r.h <= b.y or b.y + b.h <= r.y);
                }
            }
            try std.testing.expectEqual(width < 600, height(width) == 122);
            const f = field(width);
            try std.testing.expectEqual(@as(f64, 30), f.h);
            const back = layoutRect(width, split, .back);
            try std.testing.expectEqual(back.y + back.h / 2, f.y + f.h / 2);
            // The chevron is the right end of the Details button and nothing else.
            const list = layoutRect(width, split, .list);
            try std.testing.expectEqual(split, chevronAt(width, split, list.x + list.w - 1, list.y + 1));
            try std.testing.expect(!chevronAt(width, split, list.x + 1, list.y + 1));
            try std.testing.expect(!chevronAt(width, split, list.x + list.w, list.y + 1));
            try std.testing.expect(chevronAt(width, split, list.x + list.w - chevron_w, list.y + 1) == split);
            try std.testing.expect(!chevronAt(width, split, list.x + list.w - chevron_w - 1, list.y + 1));

            const search = layoutRect(width, split, .search);
            const refresh = layoutRect(width, split, .refresh);
            try std.testing.expectEqual(search.x + search.w + search_gap, refresh.x);
            try std.testing.expectEqual(@as(f64, @floatFromInt(width - row_pad)), refresh.x + refresh.w);
            try std.testing.expectEqual(search.x + search.w, f.x + f.w);
            try std.testing.expect(searchChevronHit(width, search.x + search.w - 1, search.y + 1));
            try std.testing.expect(!searchChevronHit(width, search.x + 1, search.y + 1));
            try std.testing.expect(searchChevronHit(width, search.x + search.w - chevron_w, search.y + 1));
            try std.testing.expect(!searchChevronHit(width, search.x + search.w, search.y + 1));
        }
    }
}
