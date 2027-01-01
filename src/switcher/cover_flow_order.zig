//! Snapshot adapter to the same taskbar ordering policy used by Classic.
//! Clients supply only real strip keys and actual chip IDs, not focus ranks.
const std = @import("std");
const scroll = @import("../scroll_layout.zig");
const list = @import("../taskbar/window_list.zig");

pub const Window = struct { id: u64, strip_key: scroll.Key };
const Order = struct {
    strip: *const scroll.Strip,
    chip_ids: []const u64,

    pub fn key(w: *Window) scroll.Key {
        return w.strip_key;
    }
    pub fn stripFor(order: *const Order) ?*const scroll.Strip {
        return order.strip;
    }
    pub fn chips(order: *const Order) []const u64 {
        return order.chip_ids;
    }
};
const Policy = list.Policy(Order, Window, scroll.Strip, Order);

/// Returns the same selected map ID's new index. The caller owns the frozen
/// membership and does not activate, filter, mutate the strip or allocate.
pub fn reorder(items: []*Window, strip: *const scroll.Strip, chip_ids: []const u64, selected: u64) ?usize {
    Policy.sortWindows(&.{ .strip = strip, .chip_ids = chip_ids }, items, true);
    for (items, 0..) |item, index| if (item.id == selected) return index;
    return null;
}

test "Cover Flow follows real strip columns and cells, then existing chips and stable IDs" {
    // A grouped owner and its dialog have one layout key but distinct map IDs.
    // A transferred tab's map ID also differs from its stable strip key.
    var cells0 = [_]scroll.Cell{ .{ .member = .{ .key = .{ .id = 14 } } }, .{ .member = .{ .key = .{ .id = 9 }, .active = false } } };
    var cells1 = [_]scroll.Cell{.{ .member = .{ .key = .{ .id = 7 } } }};
    var columns = [_]scroll.Column{
        .{ .width = 0.5, .cells = std.ArrayList(scroll.Cell).fromOwnedSlice(&cells0) },
        .{ .width = 0.5, .cells = std.ArrayList(scroll.Cell).fromOwnedSlice(&cells1) },
    };
    const strip: scroll.Strip = .{ .columns = std.ArrayList(scroll.Column).fromOwnedSlice(&columns) };
    var windows = [_]Window{
        .{ .id = 3, .strip_key = .{ .id = 7 } },
        .{ .id = 5, .strip_key = .{ .id = 0 } },
        .{ .id = 11, .strip_key = .{ .id = 9 } },
        .{ .id = 4, .strip_key = .{ .id = 14 } },
        .{ .id = 19, .strip_key = .{ .id = 14 } },
        .{ .id = 6, .strip_key = .{ .id = 0 } },
        .{ .id = 2, .strip_key = .{ .id = 0 } },
    };
    // Deliberately not strip or chip order, as after arbitrary raises.
    var row = [_]*Window{ &windows[0], &windows[1], &windows[2], &windows[3], &windows[4], &windows[5], &windows[6] };
    const selected = reorder(&row, &strip, &.{ 6, 5 }, 19);
    try std.testing.expectEqual(@as(?usize, 1), selected);
    for (row, [_]u64{ 4, 19, 11, 3, 6, 5, 2 }) |win, id|
        try std.testing.expectEqual(id, win.id);
    try std.testing.expectEqual(@as(?usize, null), reorder(&row, &strip, &.{}, 99));
}
