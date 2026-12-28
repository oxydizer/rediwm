// Keyboard and taskbar window switching.
const c = @import("native_scene");
const std = @import("std");
const isWindow = @import("native_surface_role.zig").isWindow;
const wl = @import("native_resource.zig");
const snap = @import("snap_model.zig");
const workspace = @import("native_workspace.zig");
const headArea = @import("native_output_math.zig").usableArea;
const Seat = c.struct_seat;
const Surface = c.struct_surface;

pub export fn seat_activate_window(seat: *Seat, surface: *Surface) void {
    if (!workspace.visible(surface)) return;
    @import("native_window_management.zig").activate(surface);
    var owner: ?*Surface = surface;
    while (owner) |window| : (owner = window.owner) window.minimized = false;
    c.window_refresh(seat.server);
    const target = c.window_modal(surface);
    c.window_raise(target);
    seat.server.*.desktop_selected = false;
    seat.selected = target;
    @import("native_canvas.zig").revealWindow(seat.server, @constCast(workspace.owner(target)));
    @import("native_auto_layout.zig").revealWindow(seat.server, target);
    @import("native_repaint_origin.zig").emit(seat.server, .seat_windows_seat_activate_window);
}

pub fn presentAny(surface: *Surface) bool {
    return surface.map_id != 0 and isWindow(surface) and surface.base != null and surface.visual.buffer.*.image != null;
}

pub fn present(surface: *Surface) bool {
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

// The taskbar and XDG request share one model and painter. The seat owns
// the stronger XDG lease, not the host UI and never a retained surface pointer.
pub fn clearMenuSerial(seat: *Seat) void {
    seat.menu_press_serial = 0;
    seat.menu_release_target = 0;
    seat.menu_release_serial = 0;
    seat.menu_release_press_serial = 0;
}

fn menuWindow(seat: *Seat, id: u64) ?*Surface {
    if (!seat.active or seat.server.*.locker != null or id == 0) return null;
    var windows = wl.Surfaces.init(&seat.server.*.surfaces);
    while (windows.next()) |surface| {
        if (surface.map_id != id or !present(surface) or surface.owner != null) continue;
        if (!surface.minimized and (surface.root == null or c.window_modal(surface) != @as([*c]Surface, surface))) return null;
        return surface;
    }
    return null;
}

fn xdgRootAllowed(seat: *Seat, s: *Surface) bool {
    const server = seat.server;
    return seat.active and seat.inside and seat.keymap >= 0 and !seat.inhibited and !seat.touch.emulating and
        seat.transfer == null and seat.grab.target == null and c.popup_grab(server) == null and
        server.*.locker == null and server.*.pending_focus == 0 and (server.*.layer_count == 0 or c.layer_keyboard(server) == null) and
        seat.selected == s and seat.focus == s and s.root == s and s.top != null and s.base != null and s.tree != null and
        s.phase != c.INITIAL and !s.xwayland and !s.minimized and c.window_visible(s) and c.window_modal(s) == s;
}

fn xdgTarget(seat: *Seat, id: u64) ?*Surface {
    const server: *c.struct_server = seat.server;
    if (id == 0 or id != seat.xdg_menu_target or seat.xdg_menu_layout_revision != server.capture_layout_revision or seat.xdg_menu_head >= server.head_count) return null;
    const head = &server.heads[seat.xdg_menu_head];
    // Exclusive zones can change independently of the output layout.
    // Retire rather than reuse the old popup work rectangle.
    if (head.global == null or !std.meta.eql(seat.xdg_menu_area, head.box) or
        !std.meta.eql(seat.xdg_menu_work, headArea(server, head))) return null;
    const s = menuWindow(seat, id) orelse return null;
    return if (xdgRootAllowed(seat, s)) s else null;
}

pub fn dismissXdgMenu(seat: *Seat) void {
    if (seat.xdg_menu_target == 0) return;
    if (seat.panel_grab and seat.buttons != 0) seat.xdg_menu_opener_grab = true;
    seat.xdg_menu_target = 0;
    seat.xdg_menu_layout_revision = 0;
    if (seat.server.*.desktop_input) |host| if (host.*.dismiss_xdg_window_menu) |dismiss| {
        dismiss(host.*.context);
        c.desktop_changed(seat.server);
    };
}

pub fn resetMenu(seat: *Seat) void {
    dismissXdgMenu(seat);
    clearMenuSerial(seat);
    seat.xdg_menu_opener_grab = false;
    seat.xdg_menu_keys = @splat(0);
}

pub fn syncXdgMenu(seat: *Seat) bool {
    if (seat.xdg_menu_target == 0) return false;
    if (xdgTarget(seat, seat.xdg_menu_target) != null) {
        if (seat.server.*.desktop_input) |host| if (host.*.xdg_window_menu) |get| {
            var head: u32 = 0;
            if (get(host.*.context, &head) == seat.xdg_menu_target and head == seat.xdg_menu_head) return true;
        };
    }
    dismissXdgMenu(seat);
    return false;
}

pub fn takeMenuKey(seat: *Seat, code: u32) bool {
    if (code >= 768) return false;
    const mask = @as(u64, 1) << @intCast(code % 64);
    const word = &seat.xdg_menu_keys[code / 64];
    const taken = word.* & mask != 0;
    word.* &= ~mask;
    return taken;
}

pub fn markMenuKey(seat: *Seat, code: u32) void {
    if (code < 768) seat.xdg_menu_keys[code / 64] |= @as(u64, 1) << @intCast(code % 64);
}

export fn desktop_window_state(server: *c.struct_server, id: u64, state: *c.struct_desktop_window_state) bool {
    const seat: *Seat = server.seat orelse return false;
    const surface = if (seat.xdg_menu_target != 0) xdgTarget(seat, id) orelse return false else menuWindow(seat, id) orelse return false;
    state.* = .{ .layout_revision = server.capture_layout_revision, .minimized = surface.minimized, .maximized = surface.maximized, .fullscreen = surface.fullscreen };
    return true;
}

export fn desktop_window_action(server: *c.struct_server, id: u64, action: c.enum_desktop_window_action) void {
    const seat: *Seat = server.seat orelse return;
    if (!allowed(seat)) return;
    const surface = if (seat.xdg_menu_target != 0) xdgTarget(seat, id) orelse return else menuWindow(seat, id) orelse return;
    // The trusted model dismissed itself before this synchronous action.
    // Retire the lease before configure/focus callbacks re-enter the seat.
    seat.xdg_menu_target = 0;
    seat.xdg_menu_layout_revision = 0;
    switch (action) {
        c.WINDOW_RESTORE => if (surface.minimized) seat_activate_window(seat, lastActive(seat, surface)),
        c.WINDOW_MINIMIZE => if (!surface.minimized) c.window_minimize(surface),
        c.WINDOW_MAXIMIZE, c.WINDOW_UNMAXIMIZE => {
            if (!surface.minimized and !surface.fullscreen and surface.maximized == (action == c.WINDOW_UNMAXIMIZE))
                _ = c.window_toggle_mode(surface, false);
        },
        c.WINDOW_EXIT_FULLSCREEN => if (!surface.minimized and surface.fullscreen) {
            _ = c.window_toggle_mode(surface, true);
        },
        c.WINDOW_CLOSE => c.window_close(surface),
        else => {},
    }
}

pub fn showMenu(raw: [*c]Surface, client: ?*c.struct_wl_client, binding: wl.Resource, serial: u32, x: i32, y: i32) callconv(.c) void {
    const surface: *Surface = raw orelse return;
    const server: *c.struct_server = surface.server;
    const host = server.desktop_input orelse return;
    const show = host.*.show_window_menu orelse return;
    if (host.*.xdg_window_menu == null or host.*.dismiss_xdg_window_menu == null) return;
    const seat: *Seat = server.seat orelse return;
    if (serial == 0 or client == null or binding == null or seat.xdg_menu_target != 0 or seat.xdg_menu_opener_grab or seat.switcher.count != 0 or seat.switcher_pointer_grab or
        wl.owner(Seat, binding) != seat or c.wl_resource_get_client(binding) != client or
        !xdgRootAllowed(seat, surface) or c.wl_resource_get_client(surface.base) != client or
        seat.panel_grab or seat.desktop_grab or seat.dismiss_grab or host.*.menu_open.?(host.*.context) or
        menuWindow(seat, surface.map_id) != surface) return;
    const held = seat.buttons != 0 and seat.menu_press_serial == serial and seat.press_serial == serial and seat.hover != null and seat.hover.*.root == surface;
    const released = seat.buttons == 0 and seat.menu_release_target == surface.map_id and
        (seat.menu_release_serial == serial or seat.menu_release_press_serial == serial);
    if (!held and !released) return;
    // Client coordinates are local to the actual root surface, not the
    // window geometry or taskbar output. Reject arbitrary off-surface anchors.
    const node = &surface.tree.*.node;
    var px: f64 = undefined;
    var py: f64 = undefined;
    c.rediwm_xform_point(@import("native_canvas.zig").transform(server, surface),
        @floatFromInt(@as(i64, node.x) + x), @floatFromInt(@as(i64, node.y) + y), &px, &py);
    if (!c.rediwm_snap_contains(surface.visual.box, px, py)) return;
    for (server.heads[0..server.head_count], 0..) |*head, index| {
        if (head.global == null or !c.rediwm_snap_contains(head.box, px, py)) continue;
        const work = headArea(server, head);
        if (work.width < 96 or work.height <= 0 or work.x < head.box.x or work.y < head.box.y or
            @as(i64, work.x) + work.width > @as(i64, head.box.x) + head.box.width or
            @as(i64, work.y) + work.height > @as(i64, head.box.y) + head.box.height) return;
        const geom: c.struct_desktop_window_menu_geometry = .{ .head = @intCast(index), .x = work.x - head.box.x, .y = work.y - head.box.y, .width = work.width, .height = work.height };
        if (!c.seat_take_serial(seat, client, serial, c.INPUT_ACTION)) return;
        clearMenuSerial(seat);
        seat.press_serial = 0;
        seat.xdg_menu_target = surface.map_id;
        seat.xdg_menu_layout_revision = server.capture_layout_revision;
        seat.xdg_menu_head = @intCast(index);
        seat.xdg_menu_area = head.box;
        seat.xdg_menu_work = work;
        if (!show(host.*.context, surface.map_id, @intFromFloat(px - @as(f64, @floatFromInt(head.box.x))), @intFromFloat(py - @as(f64, @floatFromInt(head.box.y))), &geom)) {
            dismissXdgMenu(seat);
            return;
        }
        seat.xdg_menu_opener_grab = seat.buttons != 0;
        const focus = @import("native_seat_focus.zig");
        focus.hover(seat, null);
        focus.sync(seat);
        c.desktop_changed(server);
        return;
    }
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

fn onOutput(seat: *Seat, surface: *Surface, box: c.struct_rediwm_snap) bool {
    if (box.width <= 0 or box.height <= 0) return false;
    const strip_head = @import("native_auto_layout.zig").stripHead(seat.server, surface);
    for (seat.server.*.heads[0..seat.server.*.head_count], 0..) |head, index| {
        if (strip_head) |owner| if (index != owner) continue;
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
    if (@import("native_auto_layout.zig").stripOf(seat.server, workspace.active(seat.server), @import("native_auto_layout.zig").headFor(seat.server, workspace.owner(selected)))) |strip| {
        const key: @import("scroll_layout.zig").Key = .{ .id = workspace.owner(selected).map_id };
        if (strip.contains(key)) {
            const horizontal = direction == .left or direction == .right;
            const previous = direction == .left or direction == .up;
            const step: @import("scroll_layout.zig").Step = if (horizontal == (strip.direction == .horizontal))
                (if (previous) .previous_column else .next_column)
            else
                (if (previous) .previous_member else .next_member);
            const next = strip.neighbor(key, step) orelse return neighboringHead(seat, selected, direction);
            var tiles = wl.Surfaces.init(&seat.server.*.surfaces);
            while (tiles.next()) |surface| if (surface.map_id == next.id and present(surface) and c.window_visible(surface)) {
                seat_activate_window(seat, surface);
                break;
            };
            return true;
        }
    }
    const origin = c.window_bounds(selected);
    var best: ?*Surface = null;
    var best_score: u128 = 0;
    var surfaces = wl.Surfaces.init(&seat.server.*.surfaces);
    while (surfaces.next()) |surface| {
        if (surface == selected or !present(surface) or surface.lock_head != null or surface.layer != null or surface.popup.parent != null or surface.ime_role or !c.window_visible(surface) or c.window_modal(surface) != surface) continue;
        const box = c.window_bounds(surface);
        if (!onOutput(seat, surface, box)) continue;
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

fn neighboringHead(seat: *Seat, selected: *Surface, direction: snap.Direction) bool {
    const server: *c.struct_server = seat.server;
    const layout = @import("native_auto_layout.zig");
    const source = layout.headFor(server, workspace.owner(selected));
    const origin = server.heads[source].box;
    var target: ?usize = null;
    var best: u128 = 0;
    for (server.heads[0..server.head_count], 0..) |head, index| {
        if (index == source) continue;
        const dx = 2 * (@as(i64, head.box.x) - origin.x) + @as(i64, head.box.width) - origin.width;
        const dy = 2 * (@as(i64, head.box.y) - origin.y) + @as(i64, head.box.height) - origin.height;
        const score = snap.directionalScore(dx, dy, direction) orelse continue;
        if (target == null or score < best) {
            target = index;
            best = score;
        }
    }
    const destination = target orelse return true;
    var choice: ?*Surface = null;
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| {
        if (!present(surface) or !c.window_visible(surface) or c.window_modal(surface) != surface or layout.headFor(server, workspace.owner(surface)) != destination) continue;
        if (choice == null or surface.focus_order > choice.?.focus_order) choice = surface;
    }
    if (choice) |surface| seat_activate_window(seat, surface);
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

// Same policy as the taskbar and workspace shortcuts. The private IPC
// adapter finds the exact mapped ID, never another window of the same app.
pub fn ipcReady(seat: *Seat) bool {
    return allowed(seat) and seat.switcher.count == 0 and !seat.switcher_pointer_grab and
        seat.xdg_menu_target == 0 and !seat.xdg_menu_opener_grab;
}

pub export fn seat_focus_window_id(seat: *Seat, id: u64) c_int {
    if (!ipcReady(seat)) return 0;
    if (id == 0) return -1;
    var windows = wl.Surfaces.init(&seat.server.*.surfaces);
    while (windows.next()) |surface| {
        if (surface.map_id != id or !presentAny(surface)) continue;
        if (!workspace.visible(surface) and !switchTo(seat, workspace.slot(surface))) return 0;
        retireSelection(seat);
        seat_activate_window(seat, surface);
        return 1;
    }
    return -1;
}

fn allowed(seat: *Seat) bool {
    return seat.active and seat.server.*.locker == null and seat.buttons == 0 and seat.transfer == null and seat.grab.target == null and c.popup_grab(seat.server) == null and
        (seat.focus == null or seat.focus.*.root == null or seat.focus.*.root.*.layer == null);
}

fn retireSelection(seat: *Seat) void {
    if (seat.server.*.cancel_native_navigation) |cancel| cancel(seat.server.*.direct_input_owner);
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
    @import("native_state_note.zig").changed(server);
    return true;
}

fn moveTo(seat: *Seat, id: u32) bool {
    if (!allowed(seat) or id == 0 or id > workspace.count) return false;
    const target: *Surface = seat.selected orelse return false;
    if (!present(target) or !c.window_visible(target)) return false;
    if (id == workspace.active(seat.server)) return switchTo(seat, id);
    return moveWindowTo(seat, target, id);
}

// A semantic request may name a mapped window on any workspace. Moving an
// unfocused window must not replace the current selection. Dialogs inherit
// their owner's workspace, exactly as in the keyboard move.
pub fn moveWindowTo(seat: *Seat, target: *Surface, id: u32) bool {
    if (!allowed(seat) or !presentAny(target) or id == 0 or id > workspace.count) return false;
    const server = seat.server;
    const active = workspace.active(server);
    const previous = if (server.*.workspace_enabled) workspace.slot(target) else active;
    if (id == previous) return true;
    const root: *Surface = @constCast(workspace.owner(target));
    const selected: ?*Surface = seat.selected;
    const moving_selection = if (selected) |window| workspace.owner(window) == root else false;
    var saved_focus_moved = false;
    const saved_focus = server.*.workspace_focus[previous - 1];
    if (saved_focus != 0) {
        var windows = wl.Surfaces.init(&server.*.surfaces);
        while (windows.next()) |window| {
            if (window.map_id != saved_focus or !presentAny(window)) continue;
            saved_focus_moved = workspace.owner(window) == root;
            break;
        }
    }
    server.*.workspace_enabled = true;
    server.*.workspace_id = active;
    server.*.workspace_existing |= workspace.bit(previous) | workspace.bit(id);
    root.workspace_id = id;
    if (root.tab_peer != 0) {
        if (@import("native_window_management.zig").find(server, root.tab_peer)) |peer| peer.workspace_id = id;
    }
    if (moving_selection or saved_focus_moved) {
        server.*.workspace_focus[previous - 1] = 0;
        server.*.workspace_focus[id - 1] = if (moving_selection) selected.?.map_id else saved_focus;
        server.*.workspace_desktop[id - 1] = false;
    }
    if (moving_selection) {
        retireSelection(seat);
        seat.selected = null;
        server.*.desktop_selected = false;
    }
    c.window_refresh(server);
    server.*.full_repaint = true;
    @import("native_repaint_origin.zig").emit(server, .seat_windows_move_to);
    @import("native_state_note.zig").changed(server);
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
    state.* = .{ .enabled = server.workspace_enabled, .split_mode = server.automatic_layout, .scroll_mode = c.desktop_layout_scrolling(server), .scroll_available = c.desktop_layout_scroll_available(server), .canvas_mode = c.desktop_layout_canvas(server), .canvas_available = c.desktop_canvas_available(server), .split_active = server.automatic_layout and server.automatic_suspended & workspace.bit(id) == 0, .current = id, .existing = server.workspace_existing | workspace.bit(id), .occupied = 0, .floating = server.automatic_suspended };
    var windows = wl.Surfaces.init(&server.surfaces);
    while (windows.next()) |surface| {
        if (surface.owner != null or !presentAny(surface)) continue;
        state.occupied |= workspace.bit(workspace.slot(surface));
    }
    state.existing |= state.occupied;
}
