// Keyboard and taskbar window switching.
const c = @import("native_scene");
const std = @import("std");
const isWindow = @import("native_surface_role.zig").isWindow;
const wl = @import("native_resource.zig");
const snap = @import("snap_model.zig");
const Seat = c.struct_seat;
const Surface = c.struct_surface;

pub export fn seat_activate_window(seat: *Seat, surface: *Surface) void {
    var owner: ?*Surface = surface;
    while (owner) |window| : (owner = window.owner) window.minimized = false;
    c.window_refresh(seat.server);
    const target = c.window_modal(surface);
    c.window_raise(target);
    seat.server.*.desktop_selected = false;
    seat.selected = target;
    c.repaint(seat.server);
}

fn present(surface: *Surface) bool {
    return surface.map_id != 0 and isWindow(surface) and surface.base != null and surface.visual.buffer.*.image != null;
}

// A taskbar entry represents the whole owner group. Restore its
// most recently focused member if that mapping still exists.
fn lastActive(seat: *Seat, owner: *Surface) *Surface {
    var members = wl.Surfaces.init(&seat.server.*.surfaces);
    while (members.next()) |member| {
        if (member.map_id == owner.last_active and present(member) and !member.minimized and
            c.window_owner(member) == @as([*c]Surface, owner)) return member;
    }
    return owner;
}

pub fn toggle(seat: *Seat, id: u64) void {
    var surfaces = wl.Surfaces.init(&seat.server.*.surfaces);
    while (surfaces.next()) |surface| {
        if (surface.map_id != id or !present(surface)) continue;
        const focused = seat.focus != null and c.window_owner(seat.focus.*.root) == @as([*c]Surface, surface);
        if (focused and !surface.minimized) return c.window_minimize(surface);
        return seat_activate_window(seat, lastActive(seat, surface));
    }
}

// Walk the stable taskbar order, including minimized and overflow windows.
// Raising a scene tree never changes the order of the surface list.
pub fn cycle(seat: *Seat, direction: enum { forward, backward }) void {
    const selected: ?*Surface = seat.selected;
    var first: ?*Surface = null;
    var previous: ?*Surface = null;
    var found: ?*Surface = null;
    var surfaces = wl.Surfaces.init(&seat.server.*.surfaces);
    while (surfaces.next()) |surface| {
        if (!present(surface)) continue;
        if (first == null) first = surface;
        switch (direction) {
            .forward => if (previous == selected) {
                found = surface;
            },
            .backward => if (surface == selected) {
                found = previous;
            },
        }
        previous = surface;
    }
    const target = found orelse (if (direction == .forward) first else previous) orelse return;
    if (target != selected) seat_activate_window(seat, target);
}

fn onOutput(seat: *Seat, box: c.struct_rediwm_snap) bool {
    if (box.width <= 0 or box.height <= 0) return false;
    for (seat.server.*.heads[0..seat.server.*.head_count]) |head| {
        const h = head.box;
        if (h.width <= 0 or h.height <= 0) continue;
        if (@as(i64, box.x) < @as(i64, h.x) + h.width and @as(i64, h.x) < @as(i64, box.x) + box.width and
            @as(i64, box.y) < @as(i64, h.y) + h.height and @as(i64, h.y) < @as(i64, box.y) + box.height) return true;
    }
    return false;
}

pub fn directional(seat: *Seat, direction: snap.Direction) bool {
    const selected: *Surface = seat.selected orelse return false;
    if (!present(selected) or !c.window_visible(selected)) return false;
    const origin = c.window_bounds(selected);
    var best: ?*Surface = null;
    var best_score: u128 = 0;
    var surfaces = wl.Surfaces.init(&seat.server.*.surfaces);
    while (surfaces.next()) |surface| {
        if (surface == selected or !present(surface) or surface.lock_head != null or surface.layer != null or surface.popup.parent != null or surface.ime_role or !c.window_visible(surface) or c.window_modal(surface) != surface) continue;
        const box = c.window_bounds(surface);
        if (!onOutput(seat, box)) continue;
        const dx = 2 * (@as(i64, box.x) - origin.x) + @as(i64, box.width) - origin.width;
        const dy = 2 * (@as(i64, box.y) - origin.y) + @as(i64, box.height) - origin.height;
        const score = snap.directionalScore(dx, dy, direction) orelse continue;
        if (best == null or score < best_score) {
            best = surface;
            best_score = score;
        }
    }
    if (best) |target| seat_activate_window(seat, target);
    return true;
}

// A user-invoked singleton shortcut may restore an existing mapped app,
// including its most recent modal member. The same exact app identity is
// already used for the native launcher's taskbar entries.
export fn desktop_activate_app(server: *c.struct_server, app_id: [*c]const u8, length: usize) bool {
    const seat: *Seat = server.seat orelse return false;
    if (!seat.active or server.locker != null or length == 0 or app_id == null) return false;
    var newest: ?*Surface = null;
    var windows = wl.Surfaces.init(&server.surfaces);
    while (windows.next()) |surface| {
        if (!present(surface) or surface.owner != null or surface.app_id == null or
            !std.mem.eql(u8, std.mem.span(surface.app_id), app_id[0..length])) continue;
        if (seat.selected == surface) {
            newest = surface;
            break;
        }
        if (newest == null or surface.map_id > newest.?.map_id) newest = surface;
    }
    const target = newest orelse return false;
    seat_activate_window(seat, lastActive(seat, target));
    return true;
}
