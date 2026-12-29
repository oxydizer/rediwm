//! List inclusion and ordering for taskbar chips and taskbar-ordered switchers.
//! The host supplies live output, workspace, rule and strip queries.
const std = @import("std");

/// Returns a window's position in the taskbar-owned order, if present.
pub fn chipOrderIndex(order: []const u64, id: u64) ?usize {
    return std.mem.indexOfScalar(u64, order, id);
}

/// Moves an existing chip to another position without changing the relative
/// order of the other chips. Returns false for invalid or unchanged moves.
pub fn moveChipOrder(order: []u64, from: usize, to: usize) bool {
    if (from >= order.len or to >= order.len or from == to) return false;

    const id = order[from];
    if (from < to) {
        var i = from;
        while (i < to) : (i += 1) {
            order[i] = order[i + 1];
        }
    } else {
        var i = from;
        while (i > to) {
            order[i] = order[i - 1];
            i -= 1;
        }
    }
    order[to] = id;
    return true;
}

pub const drag_threshold: f64 = 6;

/// Whether pointer movement from the initial press is large enough to drag.
pub fn dragThresholdCrossed(press_x: f64, press_y: f64, x: f64, y: f64) bool {
    const dx = x - press_x;
    const dy = y - press_y;
    return dx * dx + dy * dy >= drag_threshold * drag_threshold;
}

/// A visible chip's horizontal bounds, used to calculate a drag insertion slot.
pub const ChipSlot = struct {
    id: u64,
    x: f64,
    width: f64,
};

pub const InsertionTarget = struct {
    neighbor_id: u64,
    before: bool,
};

/// Find the visible chip immediately after the dragged chip's insertion
/// point. The dragged chip itself is excluded from the slot calculation.
pub fn insertionTarget(chips: []const ChipSlot, dragged_id: u64, x: f64) ?InsertionTarget {
    var last_id: ?u64 = null;
    for (chips) |chip| {
        if (chip.id == dragged_id) continue;
        last_id = chip.id;
        if (x < chip.x + chip.width / 2) {
            return .{ .neighbor_id = chip.id, .before = true };
        }
    }
    const id = last_id orelse return null;
    return .{ .neighbor_id = id, .before = false };
}

/// Moves the dragged chip to where the pointer is among `slots`, the chips it
/// may trade places with. False when that is where it is.
pub fn dropChip(order: []u64, slots: []const ChipSlot, dragged_id: u64, axis: f64) bool {
    const from = chipOrderIndex(order, dragged_id) orelse return false;
    const target = insertionTarget(slots, dragged_id, axis) orelse return false;
    const neighbor = chipOrderIndex(order, target.neighbor_id) orelse return false;
    const insertion = neighbor + @intFromBool(!target.before);
    return moveChipOrder(order, from, if (from < insertion) insertion - 1 else insertion);
}

/// Inserts a row into an initialized prefix, retaining the smallest creation
/// IDs when the caller's output is full. No allocation is needed, and the
/// uninitialized tail is never read. Used when the native chip sort cannot
/// allocate its working arrays.
pub fn insertCreationOrder(comptime Row: type, output: []Row, written: *usize, row: Row) void {
    var at: usize = 0;
    while (at < written.* and output[at].id < row.id) : (at += 1) {}
    if (at == output.len) return;
    if (written.* < output.len) written.* += 1;
    var i = written.* - 1;
    while (i > at) : (i -= 1) output[i] = output[i - 1];
    output[at] = row;
}

test "allocation-free creation order fallback fills short output without reading or writing its tail" {
    const Row = struct { id: u64, metadata: u64 };
    const arrivals = [_]Row{ .{ .id = 8, .metadata = 80 }, .{ .id = 3, .metadata = 30 }, .{ .id = 5, .metadata = 50 }, .{ .id = 1, .metadata = 10 } };
    var output: [5]Row = undefined;
    output[3] = .{ .id = 99, .metadata = 99 };
    output[4] = output[3];
    var written: usize = 0;
    for (arrivals) |row| insertCreationOrder(Row, output[0..3], &written, row);
    try std.testing.expectEqual(@as(usize, 3), written);
    try std.testing.expectEqualSlices(Row, &.{ .{ .id = 1, .metadata = 10 }, .{ .id = 3, .metadata = 30 }, .{ .id = 5, .metadata = 50 } }, output[0..written]);
    try std.testing.expectEqual(@as(u64, 99), output[3].id);
    try std.testing.expectEqual(@as(u64, 99), output[4].id);
    written = 0;
    for (arrivals) |row| insertCreationOrder(Row, &output, &written, row);
    try std.testing.expectEqual(@as(usize, 4), written);
    try std.testing.expectEqual(@as(u64, 8), output[3].id);
    try std.testing.expectEqual(@as(u64, 99), output[4].id);
    written = 0;
    insertCreationOrder(Row, output[0..0], &written, arrivals[0]);
    try std.testing.expectEqual(@as(usize, 0), written);
}

pub fn Policy(comptime Bar: type, comptime Window: type, comptime Strip: type, comptime Host: type) type {
    return struct {
        // `world.toplevels` is the focus/raise stack (front = topmost), which
        // reorders on every click. Chips must not visually shuffle when a window is
        // merely focused or minimized, so we walk a copy sorted by each toplevel's
        // stable creation-order `id` instead — the on-screen chip order then only
        // changes when a window actually opens or closes.
        pub fn taskbarOrderLessThan(_: void, left: *Window, right: *Window) bool {
            return left.id < right.id;
        }

        fn chipOrderLessThan(order: []const u64, left: *Window, right: *Window) bool {
            const a_index = chipOrderIndex(order, left.id) orelse return taskbarOrderLessThan({}, left, right);
            const b_index = chipOrderIndex(order, right.id) orelse return taskbarOrderLessThan({}, left, right);
            return a_index < b_index;
        }

        const StripOrder = struct {
            strip: *const Strip,
            chips: []const u64,
        };

        // Strip members follow their columns and cells. Floating chips follow their saved order.
        fn stripOrderLessThan(order: StripOrder, left: *Window, right: *Window) bool {
            const b_at = order.strip.locate(Host.key(right));
            if (order.strip.locate(Host.key(left))) |a_at| {
                const b_loc = b_at orelse return true;
                return if (a_at.column == b_loc.column) a_at.cell < b_loc.cell else a_at.column < b_loc.column;
            }
            if (b_at != null) return false;

            // A window may lack a saved position if reserving chip order failed.
            const a_index = chipOrderIndex(order.chips, left.id) orelse std.math.maxInt(usize);
            const b_index = chipOrderIndex(order.chips, right.id) orelse std.math.maxInt(usize);
            if (a_index != b_index) return a_index < b_index;
            if (taskbarOrderLessThan({}, left, right)) return true;
            if (taskbarOrderLessThan({}, right, left)) return false;
            return left.id < right.id;
        }

        /// Whether the bar has a chip for `toplevel` (when it shows windows at all).
        pub fn lists(bar: *const Bar, toplevel: *Window) bool {
            return Host.visible(toplevel) and
                !(Host.scoped(bar) and !Host.sameOutput(bar, toplevel)) and
                !Host.skipped(toplevel);
        }

        /// Puts windows in chip order, left to right: a scrolling workspace's strip
        /// order, else the order the user dragged chips into. Whatever else lists
        /// windows by the taskbar (the cover-flow switcher in scrolling mode) sorts
        /// with this too, so the two always agree. `by_chip_order` is false while the
        /// saved order could not take every window.
        pub fn sortWindows(bar: *const Bar, items: []*Window, by_chip_order: bool) void {
            std.mem.sort(*Window, items, {}, taskbarOrderLessThan);
            const strip = Host.stripFor(bar);
            if (strip) |found| {
                std.mem.sort(*Window, items, StripOrder{ .strip = found, .chips = Host.chips(bar) }, stripOrderLessThan);
            } else if (by_chip_order) {
                std.mem.sort(*Window, items, Host.chips(bar), chipOrderLessThan);
            }
        }
    };
}

test "strip cells precede floating windows with missing saved positions" {
    const Window = struct { id: u64 };
    const Host = struct {
        pub fn key(w: *Window) u64 {
            return w.id;
        }
        pub fn stripFor(bar: *const @This()) ?*const @This() {
            return bar;
        }
        pub fn chips(_: *const @This()) []const u64 {
            return &.{ 5, 2 };
        }
        pub fn locate(_: *const @This(), id: u64) ?struct { column: usize, cell: usize } {
            return switch (id) {
                3 => .{ .column = 0, .cell = 1 },
                4 => .{ .column = 0, .cell = 0 },
                else => null,
            };
        }
    };
    const List = Policy(Host, Window, Host, Host);
    var windows = [_]Window{ .{ .id = 1 }, .{ .id = 2 }, .{ .id = 3 }, .{ .id = 4 }, .{ .id = 5 } };
    var items = [_]*Window{ &windows[1], &windows[4], &windows[2], &windows[0], &windows[3] };
    List.sortWindows(&.{}, &items, false);
    for (items, [_]u64{ 4, 3, 5, 2, 1 }) |w, id| try std.testing.expectEqual(id, w.id);
}

test "a chip dropped among the shown ones keeps its place in the whole order" {
    // Window 9 has no chip now: it is on another workspace.
    var order = [_]u64{ 1, 9, 2, 3 };
    const slots = [_]ChipSlot{ .{ .id = 1, .x = 0, .width = 100 }, .{ .id = 2, .x = 100, .width = 100 }, .{ .id = 3, .x = 200, .width = 100 } };
    try std.testing.expect(dropChip(&order, &slots, 1, 160));
    try std.testing.expectEqualSlices(u64, &.{ 9, 2, 1, 3 }, &order);
    try std.testing.expect(!dropChip(&order, &.{ slots[1], slots[0], slots[2] }, 1, 200));
    try std.testing.expect(!dropChip(&order, &slots, 7, 160));
}
