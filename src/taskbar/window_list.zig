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
