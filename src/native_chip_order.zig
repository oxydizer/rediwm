//! The order of Clint's taskbar chips, as in Classic: the strip's order on a
//! scrolling workspace, and for the rest the order the user dragged them into.
//! `desktop_windows` lists by it, so the taskbar and Cover Flow agree.
const std = @import("std");
const c = @import("native_scene");
const list = @import("taskbar/window_list.zig");
const scroll = @import("scroll_layout.zig");
const layouts = @import("native_auto_layout.zig");
const workspace = @import("native_workspace.zig");
const isWindow = @import("native_surface_role.zig").isWindow;
const wl = @import("native_resource.zig");
const Server = c.struct_server;
const Surface = c.struct_surface;
const alloc = std.heap.c_allocator;

const State = struct {
    /// Every live window that has had a chip, also while it has none.
    ids: std.ArrayList(u64) = .empty,
    /// The strip the last list followed.
    strip: u64 = 0,
};

fn existing(server: *Server) ?*State {
    return @ptrCast(@alignCast(server.chip_order orelse return null));
}

fn state(server: *Server) ?*State {
    if (existing(server)) |found| return found;
    const new = alloc.create(State) catch return null;
    new.* = .{};
    server.chip_order = new;
    return new;
}

pub fn finish(server: *Server) void {
    const found = existing(server) orelse return;
    found.ids.deinit(alloc);
    alloc.destroy(found);
    server.chip_order = null;
}

pub const Window = struct { id: u64, surface: *Surface };

const Order = struct {
    found: ?*const scroll.Strip,
    ids: []const u64,

    pub fn key(window: *Window) scroll.Key {
        return keyOf(window.surface);
    }
    pub fn stripFor(self: *const Order) ?*const scroll.Strip {
        return self.found;
    }
    pub fn chips(self: *const Order) []const u64 {
        return self.ids;
    }
};
const Policy = list.Policy(Order, Window, scroll.Strip, Order);

fn keyOf(surface: *const Surface) scroll.Key {
    return .{ .id = if (surface.tile_key != 0) surface.tile_key else surface.map_id };
}

/// The strip that shows on the taskbar's display.
fn stripFor(server: *Server) ?*const scroll.Strip {
    if (!server.automatic_layout or server.head_count == 0) return null;
    const id = workspace.active(server);
    if (layouts.kindOf(server, id) != .scrolling) return null;
    return layouts.stripOf(server, id, server.heads[0].mode.identity);
}

/// The order of a strip's members, or zero without one.
fn stripHash(server: *Server) u64 {
    const strip = stripFor(server) orelse return 0;
    var hash = std.hash.Wyhash.init(1);
    for (strip.columns.items) |column| for (column.cells.items) |cell| hash.update(std.mem.asBytes(&cell.member.key.id));
    return hash.final();
}

fn live(server: *Server, id: u64) bool {
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| if (surface.map_id == id and surface.base != null and isWindow(surface)) return true;
    return false;
}

/// Puts the windows of the taskbar in the order of its chips. A window keeps
/// its place while it lives; a new one comes last.
pub fn sort(server: *Server, windows: []*Window) void {
    const current = state(server) orelse return;
    var index: usize = 0;
    while (index < current.ids.items.len) {
        if (live(server, current.ids.items[index])) index += 1 else _ = current.ids.orderedRemove(index);
    }
    std.mem.sort(*Window, windows, {}, Policy.taskbarOrderLessThan);
    const ready = if (current.ids.ensureUnusedCapacity(alloc, windows.len)) true else |_| false;
    if (ready) for (windows) |window| {
        if (list.chipOrderIndex(current.ids.items, window.id) == null) current.ids.appendAssumeCapacity(window.id);
    };
    Policy.sortWindows(&.{ .found = stripFor(server), .ids = current.ids.items }, windows, ready);
    current.strip = stripHash(server);
}

/// After a layout pass: a strip whose order changed changes that of the chips.
pub fn follow(server: *Server) void {
    const current = existing(server) orelse return;
    const now = stripHash(server);
    if (current.strip == now) return;
    current.strip = now;
    c.desktop_windows_changed(server);
}

/// Moves the chip of `id` to where `axis` is among `slots`, the chips shown,
/// as Classic's `dragMove`. A strip's window moves in the strip, among the
/// strip's own; any other among the rest. True when the order changed.
export fn desktop_chip_drag(server: *Server, id: u64, slots: [*]const c.struct_desktop_chip_slot, count: usize, axis: f64) bool {
    if (server.locker != null or server.capture_suspended or server.publish == null) return false;
    if (stripFor(server) != null) layouts.desktop_layout_sync(server);
    const strip = stripFor(server);
    const dragged = chip(server, id) orelse return false;
    const in_strip = if (strip) |found| found.contains(keyOf(dragged)) else false;
    var shown: std.ArrayList(list.ChipSlot) = .empty;
    defer shown.deinit(alloc);
    var members: std.ArrayList(u64) = .empty;
    defer members.deinit(alloc);
    for (slots[0..count]) |slot| {
        const surface = chip(server, slot.id) orelse continue;
        if ((if (strip) |found| found.contains(keyOf(surface)) else false) != in_strip) continue;
        shown.append(alloc, .{ .id = slot.id, .x = slot.x, .width = slot.width }) catch return false;
        if (in_strip) members.append(alloc, slot.id) catch return false;
    }
    const order = if (in_strip) members.items else (existing(server) orelse return false).ids.items;
    if (!list.dropChip(order, shown.items, id, axis)) return false;
    if (in_strip) {
        var keys: std.ArrayList(scroll.Key) = .empty;
        defer keys.deinit(alloc);
        for (order) |member| keys.append(alloc, keyOf(chip(server, member) orelse return false)) catch return false;
        if (!layouts.reorderStrip(server, workspace.active(server), server.heads[0].mode.identity, keys.items)) return false;
    }
    c.desktop_windows_changed(server);
    return true;
}

fn chip(server: *Server, id: u64) ?*Surface {
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| if (surface.map_id == id) return if (@import("native_shell_windows.zig").listed(surface)) surface else null;
    return null;
}
