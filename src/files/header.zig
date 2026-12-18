// Header geometry is shared by painting and pointer hit testing. One
// navigation row at every width: Back, Forward, Up, the location field
// with the Search control embedded at its left end — glyph, then scope
// chevron, inside the border — then New, Sort and the connected
// Grid/Details toggle group, with the contextual Empty Trash control and
// the overflow chevron at the right edge. Controls fold right-to-left
// into an overflow chevron as the width shrinks, and the field never
// drops below its approved minimum.
const std = @import("std");
const IconId = @import("ui").layout.IconId;
pub const Action = enum { back, forward, up, search, grid, list, sort, new, trash, overflow };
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
const nav_y = (nav_height - button_side) / 2;
const nav_span = 3 * button_side + 2 * 2;
const field_left = row_pad + nav_span + cluster_gap;
/// The approved minimum for the location/search field: secondary controls
/// fold into the overflow before the field gives up another pixel.
pub const field_min = 170;
/// With Git integration built in, the Details (list) button is a split
/// button: its chevron opens the View menu (File View, Git View, Initialize
/// Git repository). The layout never depends on the folder, so the row
/// does not move when a repository is entered.
pub const split_details = @import("install_paths").git_integration;
const list_w_split = 48;
/// The chevron end of the split buttons. Public as the shared geometry of
/// the chevron sub-controls (hit zone and the inspection snapshot).
pub const chevron_w = 24;
/// Search is a split button embedded at the field's left end, inside the
/// border: the glyph toggles the query, the chevron end opens the scope
/// menu, at every width the window can reach.
pub const search_w_split = 48;
/// The embedded control's height inside the 30 px field.
const search_inset = 4;
const search_h = field_height - 6;
const list_w: i32 = if (split_details) list_w_split else button_side;
/// Grid and Details form one connected toggle group: Grid sits a button
/// pitch to the left of Details, so the pair reads as one segmented
/// control while each half keeps its own hit rect.
const group_w = button_side + 2 + list_w;
/// Bands, each the width where the field still keeps `field_min` with what
/// stays inline: all four controls, then only the Details toggle beside
/// the overflow chevron, then only the overflow chevron itself.
pub const full_min = field_left + field_min + cluster_gap + 2 * button_side + 2 * cluster_gap + group_w + row_pad;
pub const toggle_min = field_left + field_min + cluster_gap + list_w + cluster_gap + button_side + row_pad;
pub const split_min = field_left + field_min + cluster_gap + button_side + row_pad;

pub const Band = enum { full, toggle, split };

pub fn band(width: i32, trash: bool) Band {
    // A folded Trash control costs the row its overflow chevron: the full
    // band then needs that room too, or the field would fall below its
    // minimum.
    const overflow_cost: i32 = if (trash and !trashInline(width, trash)) button_side + cluster_gap else 0;
    if (width >= full_min + overflow_cost) return .full;
    if (width >= toggle_min) return .toggle;
    return .split;
}

/// The Trash context gains its inline Empty Trash control only while the
/// field keeps its minimum with it; narrower, it lives in the overflow.
pub fn trashInline(width: i32, trash: bool) bool {
    return trash and width >= full_min + button_side + cluster_gap;
}

pub fn overflowShown(width: i32, trash: bool) bool {
    return band(width, trash) != .full or (trash and !trashInline(width, trash));
}

pub fn height(width: i32) i32 {
    _ = width;
    return nav_height;
}

pub fn rect(width: i32, trash: bool, action: Action) Rect {
    return layoutRect(width, split_details, trash, action);
}

fn layoutRect(width: i32, split: bool, trash: bool, action: ?Action) Rect {
    const w: f64 = @floatFromInt(width);
    const the_band = band(width, trash);
    const show_grid = the_band == .full;
    const show_toggle = the_band != .split;
    const show_controls = the_band == .full;
    const trash_inline = trashInline(width, trash);
    const overflow = overflowShown(width, trash);

    // The controls march right-to-left; `right` is the next item's right
    // edge, each item followed by a cluster gap. The owner's row order
    // after the field: New, Sort, then Grid beside Details.
    var right = w - row_pad;
    if (overflow) {
        if (action == .overflow) return .{ .x = right - button_side, .y = nav_y, .w = button_side, .h = button_side };
        right -= button_side + cluster_gap;
    }
    if (trash_inline) {
        if (action == .trash) return .{ .x = right - button_side, .y = nav_y, .w = button_side, .h = button_side };
        right -= button_side + cluster_gap;
    }
    if (show_toggle) {
        const list_width: f64 = if (split) list_w_split else button_side;
        if (action == .list) return .{ .x = right - list_width, .y = nav_y, .w = list_width, .h = button_side };
        if (show_grid) {
            // The connected group: Grid a button pitch left of Details.
            right -= list_width + 2;
            if (action == .grid) return .{ .x = right - button_side, .y = nav_y, .w = button_side, .h = button_side };
            right -= button_side + cluster_gap;
        } else right -= list_width + cluster_gap;
    }
    if (show_controls) {
        if (action == .sort) return .{ .x = right - button_side, .y = nav_y, .w = button_side, .h = button_side };
        right -= button_side + cluster_gap;
        if (action == .new) return .{ .x = right - button_side, .y = nav_y, .w = button_side, .h = button_side };
        right -= button_side + cluster_gap;
    }
    const box: Rect = .{ .x = field_left, .y = row_pad_y, .w = right - field_left, .h = field_height };
    const item = action orelse return box;
    return switch (item) {
        .search => searchControl(box),
        .back, .forward, .up => .{ .x = @floatFromInt(row_pad + @as(i32, @backingInt(item)) * button_pitch), .y = nav_y, .w = button_side, .h = button_side },
        else => .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    };
}

/// Whether (`x`, `y`) is on the chevron of the split Details button, which
/// opens the View menu instead of switching to Details.
pub fn chevronHit(width: i32, trash: bool, x: f64, y: f64) bool {
    return chevronAt(width, split_details, trash, x, y);
}

/// The chevron end of the embedded Search opens the search-scope menu.
pub fn searchChevronHit(width: i32, trash: bool, x: f64, y: f64) bool {
    const area = layoutRect(width, split_details, trash, .search);
    return area.contains(x, y) and x >= area.x + area.w - chevron_w;
}

fn chevronAt(width: i32, split: bool, trash: bool, x: f64, y: f64) bool {
    if (!split) return false;
    const area = layoutRect(width, split, trash, .list);
    return area.contains(x, y) and x >= area.x + area.w - chevron_w;
}

/// The location/search field, shared by painting, editing and hit testing.
/// One border wraps the text area and the embedded Search control.
fn fieldWith(width: i32, split: bool, trash: bool) Rect {
    return layoutRect(width, split, trash, null);
}

pub fn searchControl(box: Rect) Rect {
    return .{ .x = box.x + search_inset, .y = box.y + (box.h - search_h) / 2, .w = search_w_split, .h = search_h };
}

/// Text and breadcrumbs use the same space after the anchored search control.
pub fn fieldContent(box: Rect) Rect {
    const search = searchControl(box);
    const left = search.x + search.w + 6;
    return .{ .x = left, .y = box.y, .w = @max(0, box.x + box.w - field_pad_x - left), .h = box.h };
}

pub fn field(width: i32, trash: bool) Rect {
    return fieldWith(width, split_details, trash);
}

pub fn hit(width: i32, trash: bool, x: f64, y: f64) ?Action {
    return hitWith(width, split_details, trash, x, y);
}

fn hitWith(width: i32, split: bool, trash: bool, x: f64, y: f64) ?Action {
    inline for (std.meta.tags(Action)) |action| {
        if (layoutRect(width, split, trash, action).contains(x, y)) return action;
    }
    return null;
}

/// Each action's glyph in the shell's icon set (ui/layout.zig's IconId).
pub fn glyph(action: Action) IconId {
    return switch (action) {
        .back => .chevron_left,
        .forward => .chevron_right,
        .up => .chevron_up,
        .search => .search,
        .grid => .view_grid,
        .list => .view_list,
        .sort => .sort,
        .new => .plus,
        .trash => .trash,
        .overflow => .chevron_down,
    };
}

test "one navigation row keeps the field usable and the controls apart" {
    // The band thresholds are derived from the built Details button (a
    // 48 px split with Git integration, 28 px without): the unreachable
    // configuration is not a layout this build can show. The window's own
    // minimum is 360 px, so the probes start there.
    const trash_cost = button_side + cluster_gap;
    for ([_]bool{split_details}) |split| {
        for ([_]bool{ false, true }) |trash| {
            for ([_]i32{
                360,
                toggle_min - 1,
                toggle_min,
                full_min - 1,
                full_min,
                full_min + trash_cost - 1,
                full_min + trash_cost,
                700,
                960,
            }) |width| {
                try std.testing.expectEqual(@as(i32, 42), height(width));
                const the_band = band(width, trash);
                const trash_inline = trashInline(width, trash);
                const overflow = overflowShown(width, trash);
                for (std.meta.tags(Action), 0..) |action, i| {
                    const r = layoutRect(width, split, trash, action);
                    if (action == .trash and !trash_inline) continue;
                    if (action == .overflow and !overflow) continue;
                    if (r.w == 0) continue;
                    try std.testing.expect(r.x >= 0 and r.x + r.w <= @as(f64, @floatFromInt(width)));
                    try std.testing.expect(r.y + r.h <= @as(f64, @floatFromInt(height(width))));
                    try std.testing.expectEqual(@as(?Action, action), hitWith(width, split, trash, r.x + r.w / 2, r.y + r.h / 2));
                    try std.testing.expectEqual(@as(?Action, null), hitWith(width, split, trash, r.x + r.w, r.y + r.h / 2));
                    for (std.meta.tags(Action)[i + 1 ..]) |other| {
                        const b = layoutRect(width, split, trash, other);
                        if (b.w == 0) continue;
                        try std.testing.expect(r.x + r.w <= b.x or b.x + b.w <= r.x or r.y + r.h <= b.y or b.y + b.h <= r.y);
                    }
                }
                // One border wraps the text area and the embedded Search:
                // the control stays at the same left inset, sits
                // inside the field's height, and the field keeps its
                // approved minimum at every width.
                const f = fieldWith(width, split, trash);
                const search = layoutRect(width, split, trash, .search);
                try std.testing.expect(f.w >= @as(f64, @floatFromInt(field_min)));
                try std.testing.expectEqual(f.x + search_inset, search.x);
                try std.testing.expectEqual(layoutRect(960, split, false, .search), search);
                const content = fieldContent(f);
                try std.testing.expect(search.x + search.w < content.x);
                try std.testing.expect(content.x + content.w < f.x + f.w);
                try std.testing.expect(search.y >= f.y and search.y + search.h <= f.y + f.h);
                // Grid and Details are one connected group at the full
                // band: a button pitch apart, nothing between them.
                if (the_band == .full) {
                    const grid = layoutRect(width, split, trash, .grid);
                    try std.testing.expectEqual(grid.x + grid.w + 2, layoutRect(width, split, trash, .list).x);
                }
                // The split Details chevron is its right end and nothing else.
                const list = layoutRect(width, split, trash, .list);
                if (the_band != .split) {
                    try std.testing.expectEqual(split, chevronAt(width, split, trash, list.x + list.w - 1, list.y + 1));
                    try std.testing.expect(!chevronAt(width, split, trash, list.x + 1, list.y + 1));
                    try std.testing.expect(!chevronAt(width, split, trash, list.x + list.w, list.y + 1));
                    try std.testing.expect(chevronAt(width, split, trash, list.x + list.w - chevron_w, list.y + 1) == split);
                    try std.testing.expect(!chevronAt(width, split, trash, list.x + list.w - chevron_w - 1, list.y + 1));
                } else try std.testing.expectEqual(@as(f64, 0), list.w);
                // The search chevron exists at every width: the control is
                // embedded in the border, never folded away.
                try std.testing.expect(searchChevronHit(width, trash, search.x + search.w - 1, search.y + 1));
                try std.testing.expect(!searchChevronHit(width, trash, search.x + search.w - chevron_w - 1, search.y + 1));
                try std.testing.expect(!searchChevronHit(width, trash, search.x + search.w, search.y + 1));
                // A folded Trash control never starves the field: the band
                // gives up its controls first.
                if (trash and !trash_inline) try std.testing.expect(the_band != .full or overflow);
            }
        }
    }
}
