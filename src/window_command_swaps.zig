//! Scrolling-strip swaps and corner joins shared by the rim, grid, and window
//! cards. Keyboard tiling bindings keep their own semantics.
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
    join_tile: ?@import("snap.zig").Tile = null,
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
    const whole_column = slot == .left or slot == .right;
    const source = tiling.key(top);
    // Floating windows still use the ordinary snap rules.
    const at = strip.locate(source) orelse return null;
    const adjacent = strip.adjacentWindows(source, side) orelse {
        // A covered neighbor blocks the command. At a strip end, retain the
        // legacy half snap (including unstacking into an empty side).
        return if (!whole_column or strip.nextShown(at.column, side) != null) .unavailable else null;
    };
    const single = std.meta.eql(adjacent.first, adjacent.last);
    const key = if (slot == .bottom_left or slot == .bottom_right) adjacent.last else adjacent.first;
    const other = scrolling.windowFor(top.server, top.workspace_id, key) orelse return .unavailable;
    if (!other.in_world or other.closing or !workspaces.visible(other)) return .unavailable;

    // A corner facing a lone neighbor forms a split with that
    // neighbor. Don't fall back to a viewport-relative snap on failure.
    if (!whole_column and single) {
        if (!@import("window_commands.zig").canTile(top)) return .unavailable;
        const tile: @import("snap.zig").Tile = switch (slot) {
            .top_left => .top_left,
            .top_right => .top_right,
            .bottom_left => .bottom_left,
            .bottom_right => .bottom_right,
            else => unreachable,
        };
        var prepared = (tiling.prepareNeighborJoin(top, key, joinSide(tile)) catch return .unavailable) orelse return .unavailable;
        defer prepared.deinit();
        return .{ .ready = .{
            .side = side,
            .slot = slot,
            .key = key,
            .whole_column = false,
            .join_tile = tile,
            .box = prepared.rect,
        } };
    }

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

fn joinSide(tile: @import("snap.zig").Tile) scroll.Side {
    return if (tile == .top_left or tile == .top_right) .before else .after;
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
    if (!std.meta.eql(swap.key, expected.key) or swap.whole_column != expected.whole_column or swap.join_tile != expected.join_tile) return;
    if (swap.join_tile) |tile| {
        var prepared = (tiling.prepareNeighborJoin(top, swap.key, joinSide(tile)) catch return) orelse return;
        defer prepared.deinit();
        tiling.commitStripSnap(top, &prepared, top.floatingGeometry(), tile);
        scrolling.revealWindowCommand(top);
        return;
    }
    const strip = stripFor(top) orelse return;
    const source = tiling.key(top);
    const changed = if (swap.whole_column) strip.moveColumn(source, swap.side) else strip.swapMembers(source, swap.key);
    if (!changed) return;
    const manager = &server.world.workspaces.tiler;
    manager.schedule(server);
    manager.flushNow(server);
    scrolling.revealWindowCommand(top);
}
