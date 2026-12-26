// Keyboard and taskbar window switching.
const c = @import("native_scene");
const std = @import("std");
const isWindow = @import("native_surface_role.zig").isWindow;
const wl = @import("native_resource.zig");
const snap = @import("snap_model.zig");
const workspace = @import("native_workspace.zig");
const Seat = c.struct_seat;
const Surface = c.struct_surface;

pub export fn seat_activate_window(seat: *Seat, surface: *Surface) void {
    if (!workspace.visible(surface)) return;
    var owner: ?*Surface = surface;
    while (owner) |window| : (owner = window.owner) window.minimized = false;
    c.window_refresh(seat.server);
    const target = c.window_modal(surface);
    c.window_raise(target);
    seat.server.*.desktop_selected = false;
    seat.selected = target;
    @import("native_repaint_origin.zig").emit(seat.server, .seat_windows_seat_activate_window);
}

fn presentAny(surface: *Surface) bool {
    return surface.map_id != 0 and isWindow(surface) and surface.base != null and surface.visual.buffer.*.image != null;
}

fn present(surface: *Surface) bool {
    return presentAny(surface) and workspace.visible(surface);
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

// The shell keeps a map ID only. Resolve it again for every action so
// a delayed click cannot affect a replacement window or another workspace.
fn menuWindow(seat: *Seat, id: u64) ?*Surface {
    if (!seat.active or seat.server.*.locker != null or id == 0) return null;
    var windows = wl.Surfaces.init(&seat.server.*.surfaces);
    while (windows.next()) |surface| {
        if (surface.map_id != id or !present(surface) or surface.owner != null or surface.fullscreen) continue;
        if (!surface.minimized and (surface.root == null or c.window_modal(surface) != @as([*c]Surface, surface))) return null;
        return surface;
    }
    return null;
}

export fn desktop_window_state(server: *c.struct_server, id: u64, state: *c.struct_desktop_window_state) bool {
    const surface = menuWindow(server.seat orelse return false, id) orelse return false;
    state.* = .{ .minimized = surface.minimized, .maximized = surface.maximized };
    return true;
}

export fn desktop_window_action(server: *c.struct_server, id: u64, action: c.enum_desktop_window_action) void {
    const seat: *Seat = server.seat orelse return;
    if (!allowed(seat)) return;
    const surface = menuWindow(seat, id) orelse return;
    switch (action) {
        c.WINDOW_RESTORE => if (surface.minimized) seat_activate_window(seat, lastActive(seat, surface)),
        c.WINDOW_MINIMIZE => if (!surface.minimized) c.window_minimize(surface),
        c.WINDOW_MAXIMIZE, c.WINDOW_UNMAXIMIZE => {
            if (!surface.minimized and surface.maximized == (action == c.WINDOW_UNMAXIMIZE))
                _ = c.window_toggle_mode(surface, false);
        },
        c.WINDOW_CLOSE => c.window_close(surface),
        else => {},
    }
}

pub fn showMenu(raw: [*c]Surface, binding: wl.Resource, serial: u32, x: i32, y: i32) callconv(.c) void {
    const surface: *Surface = raw;
    const server: *c.struct_server = surface.server;
    const host = server.desktop_input orelse return;
    const show = host.*.show_window_menu orelse return;
    const seat: *Seat = server.seat orelse return;
    if (wl.owner(Seat, binding) != seat or seat.focus != raw or seat.transfer != null or seat.grab.target != null or
        c.popup_grab(server) != null or host.*.menu_open.?(host.*.context) or server.head_count == 0 or
        menuWindow(seat, surface.map_id) != surface) return;
    if (seat.buttons != 0 and (seat.press_serial != serial or seat.hover == null or seat.hover.*.root != raw)) return;
    if (!c.seat_take_serial(seat, c.wl_resource_get_client(binding), serial, c.INPUT_ACTION)) return;
    // XDG positions are surface-local. The native panel and its popups
    // live on the primary output and take output-local coordinates.
    const area = server.heads[0].box;
    const node = &surface.tree.*.node;
    const px = c.rediwm_node_coordinate(@as(i64, node.x) + x);
    const py = c.rediwm_node_coordinate(@as(i64, node.y) + y);
    if (!c.rediwm_snap_contains(area, @floatFromInt(px), @floatFromInt(py))) return;
    if (!show(host.*.context, surface.map_id, px - area.x, py - area.y)) return;
    seat.press_serial = 0;
    const focus = @import("native_seat_focus.zig");
    focus.hover(seat, null);
    focus.sync(seat);
    c.desktop_changed(server);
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
        if (!presentAny(surface) or surface.owner != null or surface.app_id == null or
            !std.mem.eql(u8, std.mem.span(surface.app_id), app_id[0..length])) continue;
        if (seat.selected == surface) {
            newest = surface;
            break;
        }
        if (newest == null or surface.map_id > newest.?.map_id) newest = surface;
    }
    const target = newest orelse return false;
    if (!workspace.visible(target) and !switchTo(seat, workspace.slot(target))) return false;
    seat_activate_window(seat, lastActive(seat, target));
    return true;
}

fn allowed(seat: *Seat) bool {
    return seat.active and seat.server.*.locker == null and seat.buttons == 0 and seat.transfer == null and seat.grab.target == null and c.popup_grab(seat.server) == null and
        (seat.focus == null or seat.focus.*.root == null or seat.focus.*.root.*.layer == null);
}

fn retireSelection(seat: *Seat) void {
    seat.server.*.pending_focus = 0;
    seat.selection_generation +%= 1;
    seat.activation = .{};
    c.seat_reset_serials(seat);
}

fn remember(seat: *Seat) void {
    const server = seat.server;
    const index = workspace.active(server) - 1;
    server.*.workspace_existing |= workspace.bit(index + 1);
    server.*.workspace_focus[index] = if (seat.selected) |selected| if (present(selected) and c.window_visible(selected)) selected.*.map_id else 0 else 0;
    server.*.workspace_desktop[index] = server.*.desktop_selected;
}

fn switchTo(seat: *Seat, id: u32) bool {
    if (!allowed(seat) or id == 0 or id > workspace.count) return false;
    const server = seat.server;
    const previous = workspace.active(server);
    if (server.*.workspace_enabled and previous == id) return true;
    remember(seat);
    server.*.workspace_enabled = true;
    server.*.workspace_id = id;
    server.*.workspace_existing |= workspace.bit(id);
    retireSelection(seat);
    seat.selected = null;
    server.*.desktop_selected = server.*.workspace_desktop[id - 1];
    const restore = server.*.workspace_focus[id - 1];
    var windows = wl.Surfaces.init(&server.*.surfaces);
    while (windows.next()) |surface| {
        if (surface.map_id != restore or !present(surface) or !c.window_visible(surface)) continue;
        seat.selected = c.window_modal(surface);
        server.*.desktop_selected = false;
        break;
    }
    // Remap actual groups before repaint synchronously rebuilds the scene,
    // membership, capture composition, pointer target and keyboard focus.
    c.window_refresh(server);
    server.*.full_repaint = true;
    @import("native_repaint_origin.zig").emit(server, .seat_windows_switch_to);
    return true;
}

fn moveTo(seat: *Seat, id: u32) bool {
    if (!allowed(seat) or id == 0 or id > workspace.count) return false;
    const target: *Surface = seat.selected orelse return false;
    if (!present(target) or !c.window_visible(target)) return false;
    const server = seat.server;
    const previous = workspace.active(server);
    if (id == previous) return switchTo(seat, id);
    const root: *Surface = @constCast(workspace.owner(target));
    server.*.workspace_enabled = true;
    server.*.workspace_id = previous;
    server.*.workspace_existing |= workspace.bit(previous) | workspace.bit(id);
    root.workspace_id = id;
    // All owned dialogs inherit the group workspace; no separate membership
    // or geometry is lost by moving the owner.
    server.*.workspace_focus[previous - 1] = 0;
    server.*.workspace_focus[id - 1] = target.map_id;
    server.*.workspace_desktop[id - 1] = false;
    retireSelection(seat);
    seat.selected = null;
    server.*.desktop_selected = false;
    c.window_refresh(server);
    server.*.full_repaint = true;
    @import("native_repaint_origin.zig").emit(server, .seat_windows_move_to);
    return true;
}

export fn desktop_workspace_select(server: *c.struct_server, id: u32) bool {
    const seat: *Seat = server.seat orelse return false;
    return switchTo(seat, id);
}

export fn desktop_workspace_move(server: *c.struct_server, id: u32) bool {
    const seat: *Seat = server.seat orelse return false;
    return moveTo(seat, id);
}

export fn desktop_workspace_cycle(server: *c.struct_server, forward: bool) bool {
    const seat: *Seat = server.seat orelse return false;
    return switchTo(seat, workspace.nextExisting(server, forward));
}

export fn desktop_workspace_state(server: *c.struct_server, state: *c.struct_desktop_workspace_state) void {
    const id = workspace.active(server);
    state.* = .{ .enabled = server.workspace_enabled, .split_mode = server.automatic_layout, .split_active = server.automatic_layout and server.automatic_suspended & workspace.bit(id) == 0, .current = id, .existing = server.workspace_existing | workspace.bit(id), .occupied = 0 };
    var windows = wl.Surfaces.init(&server.surfaces);
    while (windows.next()) |surface| {
        if (surface.owner != null or !presentAny(surface)) continue;
        state.occupied |= workspace.bit(workspace.slot(surface));
    }
    state.existing |= state.occupied;
}
