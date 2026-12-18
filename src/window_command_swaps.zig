//! Swaps shared by the window grid and border controls on a horizontal
//! scrolling strip. The keyboard tiling bindings keep their own semantics.
const std = @import("std");
const ui = @import("ui");
const wlr = @import("wlroots");
const Top = @import("Toplevel.zig");
const scroll = @import("scroll_layout.zig");
const scrolling = @import("scroll_tiling.zig");
const tiling = @import("auto_tiling.zig");
const workspaces = @import("workspaces.zig");

pub const Swap = struct {
    side: scroll.Side,
    slot: ui.window_chrome.Slot,
    /// The selected member, or the leading member used to identify a column.
    key: scroll.Key,
    whole_column: bool,
    box: wlr.Box,
};

pub const Resolution = union(enum) { ready: Swap, unavailable };

fn stripFor(top: *Top) ?*scroll.Strip {
    if (!top.in_world or top.closing or top.maximized or top.fullscreen or
        !scrolling.isMember(top) or !workspaces.visible(top)) return null;
    const strip = &top.server.world.workspaces.tiler.strips[top.workspace_id - 1];
    return if (strip.direction == .horizontal) strip else null;
}

pub fn resolve(top: *Top, slot: ui.window_chrome.Slot) ?Resolution {
    const side: scroll.Side = switch (slot) {
        .left, .top_left, .bottom_left => .before,
        .right, .top_right, .bottom_right => .after,
        else => return null,
    };
    const strip = stripFor(top) orelse return null;
    const adjacent = strip.adjacentWindows(tiling.key(top), side) orelse return null;
    const whole_column = slot == .left or slot == .right;
    if (!whole_column and std.meta.eql(adjacent.first, adjacent.last)) return null;
    const key = if (slot == .bottom_left or slot == .bottom_right) adjacent.last else adjacent.first;
    const other = scrolling.windowFor(top.server, top.workspace_id, key) orelse return .unavailable;
    if (!other.in_world or other.closing or !workspaces.visible(other)) return .unavailable;

    var rect = strip.rectangle(key) orelse return .unavailable;
    if (whole_column) {
        const last = strip.rectangle(adjacent.last) orelse return .unavailable;
        rect.height = last.y + last.height - rect.y;
    } else if (!strip.canSwapMembers(tiling.key(top), key)) {
        // A disabled swap must not turn into a different snap under the pointer.
        return .unavailable;
    }
    return .{ .ready = .{
        .side = side,
        .slot = slot,
        .key = key,
        .whole_column = whole_column,
        .box = @import("world/panorama.zig").layoutBoxFor(other, .{
            .x = rect.x,
            .y = rect.y,
            .width = rect.width,
            .height = rect.height,
        }),
    } };
}

pub fn run(top: *Top, expected: Swap) void {
    const server = top.server;
    if (server.locker != null or server.polkit_dialog != null or server.input.tiling_grab != null) return;
    _ = stripFor(top) orelse return;
    var transaction = @import("layout_undo.zig").Transaction.begin(server, &.{top.workspace_id});
    defer transaction.finish();
    // Taking the snapshot can flush a pending reflow. Never swap a new
    // occupant that arrived after the grid resolved the selected cell.
    const swap = switch (resolve(top, expected.slot) orelse return) {
        .ready => |swap| swap,
        .unavailable => return,
    };
    if (!std.meta.eql(swap.key, expected.key) or swap.whole_column != expected.whole_column) return;
    const strip = stripFor(top) orelse return;
    const source = tiling.key(top);
    const changed = if (swap.whole_column) strip.moveColumn(source, swap.side) else strip.swapMembers(source, swap.key);
    if (changed) server.world.workspaces.tiler.schedule(server);
}
