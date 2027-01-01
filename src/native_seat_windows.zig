// Keyboard and taskbar window switching.
const c = @import("native_scene");
const std = @import("std");
const isWindow = @import("native_surface_role.zig").isWindow;
const wl = @import("native_resource.zig");
const snap = @import("snap_model.zig");
/// Only the whole desktop has a layout; the seat alone is tested without one.
const layouts = if (@hasDecl(@import("root"), "Host")) @import("native_auto_layout.zig") else struct {
    pub const Change = struct {
        pub fn start(_: *c.struct_server, _: []const u32) @This() {
            return .{};
        }
        pub fn end(_: *@This()) void {}
    };
    pub fn stripNeighbor(_: *c.struct_server, _: ?*Surface, _: @import("scroll_targets.zig").Arrow) ?*Surface {
        return null;
    }
    pub fn kindOf(_: *const c.struct_server, _: u32) enum { floating, split, scrolling } {
        return .floating;
    }
    pub fn inSplit(_: *Surface) bool {
        return false;
    }
};
const workspace = @import("native_workspace.zig");
const headArea = @import("native_output_geometry.zig").usableArea;
const Seat = c.struct_seat;
const Surface = c.struct_surface;

pub export fn seat_activate_window(seat: *Seat, surface: *Surface) void {
    const hidden = c.window_owner(surface);
    if (hidden.*.tab_hidden) seat.server.*.tab_host.*.show.?(hidden);
    if (!workspace.visible(surface)) return;
    var owner: ?*Surface = surface;
    while (owner) |window| : (owner = window.owner) {
        window.minimized = false;
        window.desktop_hidden = false;
    }
    c.window_refresh(seat.server);
    const target = c.window_modal(surface);
    c.window_raise(target);
    seat.server.*.desktop_selected = false;
    seat.selected = target;
    repaintActivation(seat);
}

// Pointer and taskbar activation share this existing repaint origin. The
// caller has already established selection and, for a press, delivered input.
pub fn repaintActivation(seat: *Seat) void {
    @import("native_repaint_origin.zig").emit(seat.server, .seat_windows_seat_activate_window);
}

pub fn presentAny(surface: *Surface) bool {
    return @import("native_surface_role.zig").presentAny(surface);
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

/// A taskbar entry stands for its whole owner group, so dialogs have none.
fn menuWindow(seat: *Seat, id: u64) ?*Surface {
    const surface = usableWindow(seat, id) orelse return null;
    return if (surface.owner == null) surface else null;
}

fn usableWindow(seat: *Seat, id: u64) ?*Surface {
    if (!seat.active or seat.server.*.locker != null or id == 0) return null;
    var windows = wl.Surfaces.init(&seat.server.*.surfaces);
    while (windows.next()) |surface| {
        if (surface.map_id != id or !present(surface)) continue;
        if (!surface.minimized and (surface.root == null or c.window_modal(surface) != @as([*c]Surface, surface))) return null;
        return surface;
    }
    return null;
}

fn xdgRootAllowed(seat: *Seat, s: *Surface) bool {
    const server = seat.server;
    return seat.active and seat.inside and seat.keymap >= 0 and !seat.touch.emulating and
        seat.transfer == null and seat.grab.target == null and c.popup_grab(server) == null and
        server.*.locker == null and server.*.pending_focus == 0 and (server.*.layer_count == 0 or c.layer_keyboard(server) == null) and
        seat.selected == s and seat.focus == s and s.root == s and @import("native_surface_role.zig").isWindow(s) and s.base != null and s.tree != null and
        (s.xwindow != null or s.phase != c.INITIAL) and !s.minimized and c.window_visible(s) and c.window_modal(s) == s;
}

fn xdgTarget(seat: *Seat, id: u64) ?*Surface {
    const server: *c.struct_server = seat.server;
    if (seat.xdg_grid and (seat.shortcuts_active != null or seat.protocols.active != null or server.capture_suspended or server.failed != 0)) return null;
    if (id == 0 or id != seat.xdg_menu_target or seat.xdg_menu_layout_revision != server.capture_layout_revision or seat.xdg_menu_head >= server.head_count) return null;
    const head = &server.heads[seat.xdg_menu_head];
    // Exclusive zones can change independently of the output layout.
    // Retire rather than reuse the old popup work rectangle.
    if (head.global == null or !std.meta.eql(seat.xdg_menu_area, head.box) or
        !std.meta.eql(seat.xdg_menu_work, headArea(server, head))) return null;
    const s = usableWindow(seat, id) orelse return null;
    return if (xdgRootAllowed(seat, s)) s else null;
}

pub fn dismissXdgMenu(seat: *Seat) void {
    if (seat.xdg_menu_target == 0) return;
    if (seat.panel_grab and seat.buttons != 0) seat.xdg_menu_opener_grab = true;
    seat.xdg_menu_target = 0;
    seat.xdg_grid = false;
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
    state.* = .{ .layout_revision = server.capture_layout_revision, .always_on_top = c.window_always_on_top(surface) };
    if (seat.xdg_grid) state.grid_slots = @import("native_band.zig").previewMask(surface);
    c.window_floating_state(surface, state);
    if (server.desktop_input) |host| if (surface.app_id != null and surface.app_id[0] != 0) {
        state.can_save = host.*.save_float_choice != null;
        if (host.*.float_choice) |choice| state.app_choice = choice(host.*.context, surface.app_id);
    };
    return true;
}

/// As `float_choice`: 1 floats the app, -1 tiles it, 0 forgets.
fn appChoice(code: c_int) ?c_int {
    return switch (code) {
        c.SHORTCUT_ALWAYS_FLOAT_APP => 1,
        c.SHORTCUT_ALWAYS_TILE_APP => -1,
        c.SHORTCUT_FORGET_APP => 0,
        else => null,
    };
}

/// Queues the choice for the window's app. It applies once it is on disk.
fn saveAppChoice(surface: *Surface, choice: c_int) bool {
    const host = surface.server.*.desktop_input orelse return false;
    const save = host.*.save_float_choice orelse return false;
    if (surface.app_id == null or surface.app_id[0] == 0) return false;
    save(host.*.context, surface.app_id, surface.map_id, choice);
    return true;
}

/// For the selected window, in a tiling desktop only, as in Classic.
pub fn shortcutAppChoice(seat: *Seat, code: c_int) void {
    const choice = appChoice(code) orelse return;
    const surface: *Surface = seat.selected orelse return;
    if (surface.server.*.automatic_layout and workspace.visible(surface)) _ = saveAppChoice(surface, choice);
}

/// A middle press on a painted taskbar chip owns the complete button pair.
/// Only the seat can admit this press: no general held-button window action.
/// Resolve the same current owner as the window menu, and ask it to close.
pub fn closeChip(seat: *Seat, id: u64) void {
    if (!seat.panel_grab or seat.buttons != 1 or seat.xdg_menu_target != 0 or !actionContextAllowed(seat)) return;
    const surface = menuWindow(seat, id) orelse return;
    c.window_close(surface);
}

export fn desktop_window_action(server: *c.struct_server, id: u64, action: c.enum_desktop_window_action) void {
    const seat: *Seat = server.seat orelse return;
    if (!allowed(seat)) return;
    const surface = if (seat.xdg_menu_target != 0) xdgTarget(seat, id) orelse return else menuWindow(seat, id) orelse return;
    const grid = seat.xdg_grid and seat.xdg_menu_target != 0;
    if (grid and !seat.grid_dispatch) return;
    if (action >= c.WINDOW_GRID_FIRST or action == c.WINDOW_GRID_FULLSCREEN) {
        if (!grid) return;
    }
    // The trusted model dismissed itself before this synchronous action.
    // Retire the lease before configure/focus callbacks re-enter the seat.
    seat.xdg_menu_target = 0;
    seat.xdg_menu_layout_revision = 0;
    seat.xdg_grid = false;
    if (action >= c.WINDOW_GRID_FIRST) {
        _ = @import("native_band.zig").previewRun(surface, @intCast(action - c.WINDOW_GRID_FIRST));
        return;
    }
    switch (action) {
        c.WINDOW_GRID_FULLSCREEN => _ = c.window_toggle_mode(surface, true),
        c.WINDOW_TOGGLE_FLOATING => _ = c.window_toggle_floating(surface),
        c.WINDOW_TOGGLE_ALWAYS_ON_TOP => c.window_toggle_always_on_top(surface),
        c.WINDOW_ALWAYS_FLOAT_APP => _ = saveAppChoice(surface, 1),
        c.WINDOW_ALWAYS_TILE_APP => _ = saveAppChoice(surface, -1),
        c.WINDOW_FORGET_APP => _ = saveAppChoice(surface, 0),
        c.WINDOW_CLOSE => c.window_close(surface),
        // This can free the surface, so nothing may follow it here.
        c.WINDOW_FORCE_CLOSE => c.window_force_close(surface),
        else => {},
    }
}

pub fn showMenu(raw: [*c]Surface, client: ?*c.struct_wl_client, binding: wl.Resource, serial: u32, x: i32, y: i32) callconv(.c) void {
    const surface: *Surface = raw orelse return;
    const server: *c.struct_server = surface.server;
    const host = server.desktop_input orelse return;
    if (host.*.show_window_menu == null or host.*.xdg_window_menu == null or host.*.dismiss_xdg_window_menu == null) return;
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
    const px: f64 = @floatFromInt(@as(i64, node.x) + x);
    const py: f64 = @floatFromInt(@as(i64, node.y) + y);
    if (!c.rediwm_snap_contains(surface.visual.box, px, py)) return;
    const place = menuPlace(server, px, py) orelse return;
    if (!c.seat_take_serial(seat, client, serial, c.INPUT_ACTION)) return;
    clearMenuSerial(seat);
    seat.press_serial = 0;
    openMenu(seat, surface, place, 0, seat.buttons != 0, false);
}

/// The titlebar's icon asks for the same menu, under the same lease. The
/// press that opened it stays with the titlebar until its release.
pub fn showIconMenu(seat: *Seat, surface: *Surface, icon: c.struct_rediwm_snap) void {
    const server: *c.struct_server = seat.server;
    const host = server.desktop_input orelse return;
    if (host.*.show_window_menu == null or host.*.xdg_window_menu == null or host.*.dismiss_xdg_window_menu == null or
        host.*.menu_open.?(host.*.context) or !xdgRootAllowed(seat, surface)) return;
    // The icon's corner can be outside the display that shows the press.
    var place = menuPlace(server, c.wl_fixed_to_double(seat.x), c.wl_fixed_to_double(seat.y)) orelse return;
    place.x = icon.x - server.heads[place.head].box.x;
    place.y = icon.y - server.heads[place.head].box.y;
    openMenu(seat, surface, place, icon.height, false, false);
}

pub fn gridEnabled(seat: *Seat) bool {
    const host = seat.server.*.desktop_input orelse return false;
    const enabled = host.*.window_grid_enabled orelse return false;
    return host.*.show_window_menu != null and host.*.xdg_window_menu != null and
        host.*.dismiss_xdg_window_menu != null and enabled(host.*.context);
}

/// Resolve the map again after ending the move grab. Never reuse its pointer.
pub fn showGrid(seat: *Seat, id: u64, revision: u64) void {
    const server: *c.struct_server = seat.server;
    if (id == 0 or server.capture_layout_revision != revision or !gridEnabled(seat) or
        seat.buttons != 0 or seat.shortcuts_active != null or seat.protocols.active != null or
        seat.switcher.count != 0 or seat.switcher_pointer_grab or seat.xdg_menu_target != 0 or
        seat.xdg_menu_opener_grab or seat.dismiss_grab or seat.panel_grab or seat.desktop_grab or
        server.failed != 0 or server.capture_suspended) return;
    const host = server.desktop_input;
    if (host.*.menu_open != null and host.*.menu_open.?(host.*.context)) return;
    const surface = menuWindow(seat, id) orelse return;
    if (!xdgRootAllowed(seat, surface)) return;
    const place = menuPlace(server, c.wl_fixed_to_double(seat.x), c.wl_fixed_to_double(seat.y)) orelse return;
    openMenu(seat, surface, place, 0, false, true);
}

// Hover refreshes also run after keys and redraws. Only real pointer
// travel and the fractional opening point enter this path.
pub fn gridMotion(seat: *Seat, initial: bool) bool {
    if (!seat.xdg_grid or !syncXdgMenu(seat)) return false;
    const host = seat.server.*.desktop_input orelse return false;
    const motion = host.*.window_grid_motion orelse return false;
    const x = c.wl_fixed_to_double(seat.x) - @as(f64, @floatFromInt(seat.xdg_menu_area.x));
    const y = c.wl_fixed_to_double(seat.y) - @as(f64, @floatFromInt(seat.xdg_menu_area.y));
    seat.grid_dispatch = !initial;
    const chosen = motion(host.*.context, x, y, initial);
    seat.grid_dispatch = false;
    if (chosen) {
        dismissXdgMenu(seat);
        c.desktop_changed(seat.server);
    }
    return chosen;
}

const MenuPlace = struct { head: u32, x: i32, y: i32, work: c.struct_rediwm_snap };

fn menuPlace(server: *c.struct_server, px: f64, py: f64) ?MenuPlace {
    for (server.heads[0..server.head_count], 0..) |*head, index| {
        if (head.global == null or !c.rediwm_snap_contains(head.box, px, py)) continue;
        const work = headArea(server, head);
        if (work.width < 96 or work.height <= 0 or work.x < head.box.x or work.y < head.box.y or
            @as(i64, work.x) + work.width > @as(i64, head.box.x) + head.box.width or
            @as(i64, work.y) + work.height > @as(i64, head.box.y) + head.box.height) return null;
        return .{
            .head = @intCast(index),
            .x = @intFromFloat(px - @as(f64, @floatFromInt(head.box.x))),
            .y = @intFromFloat(py - @as(f64, @floatFromInt(head.box.y))),
            .work = work,
        };
    }
    return null;
}

fn openMenu(seat: *Seat, surface: *Surface, place: MenuPlace, anchor_height: i32, opener_held: bool, grid: bool) void {
    const server: *c.struct_server = seat.server;
    const host = server.desktop_input.?;
    const area = server.heads[place.head].box;
    const geom: c.struct_desktop_window_menu_geometry = .{ .head = place.head, .x = place.work.x - area.x, .y = place.work.y - area.y, .width = place.work.width, .height = place.work.height, .anchor_height = anchor_height, .grid = grid };
    seat.xdg_grid = grid;
    seat.xdg_menu_target = surface.map_id;
    seat.xdg_menu_layout_revision = server.capture_layout_revision;
    seat.xdg_menu_head = place.head;
    seat.xdg_menu_area = area;
    seat.xdg_menu_work = place.work;
    if (!host.*.show_window_menu.?(host.*.context, surface.map_id, place.x, place.y, &geom)) {
        dismissXdgMenu(seat);
        return;
    }
    seat.xdg_menu_opener_grab = opener_held;
    if (grid) _ = gridMotion(seat, true);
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
    // On a scrolling workspace an arrow goes along the strip, also to a
    // column that is not in view.
    if (layouts.stripNeighbor(seat.server, seat.selected, switch (direction) {
        .left => .left,
        .right => .right,
        .up => .up,
        .down => .down,
    })) |next| {
        if (next != seat.selected) seat_activate_window(seat, next);
        return true;
    }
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

// Same policy as the taskbar and workspace shortcuts. The private IPC
// adapter finds the exact mapped ID, never another window of the same app.
pub export fn seat_focus_window_id(seat: *Seat, id: u64) c_int {
    if (!allowed(seat) or choosing(seat)) return 0;
    if (id == 0) return -1;
    var windows = wl.Surfaces.init(&seat.server.*.surfaces);
    while (windows.next()) |surface| {
        if (surface.map_id != id or !presentAny(surface)) continue;
        if (workspace.slot(surface) != workspace.active(seat.server) and !switchTo(seat, workspace.slot(surface))) return 0;
        retireSelection(seat);
        seat_activate_window(seat, surface);
        return 1;
    }
    return -1;
}

// The taskbar intentionally lists only the active workspace. Start and
// Launcher need all managed owner roots, including minimized and hidden
// workspace mappings, while preserving the ordinary modal activation path.
fn launcherListed(surface: *Surface) bool {
    return presentAny(surface) and !surface.tab_hidden and surface.owner == null and surface.lock_head == null and surface.layer == null and
        surface.popup.parent == null and !surface.ime_role and !surface.x_unmanaged and
        surface.app_id != null and surface.app_id[0] != 0;
}

fn launcherFront(server: *c.struct_server) ?*Seat {
    const seat: *Seat = server.seat orelse return null;
    if (!seat.active or seat.keymap < 0 or server.locker != null or server.desktop_input == null or
        server.capture_suspended or server.failed != 0) return null;
    return seat;
}

export fn desktop_launcher_windows(server: *c.struct_server, out: [*c]c.struct_desktop_launcher_window, capacity: usize, revision: [*c]u64) usize {
    if (revision != null) revision[0] = server.windows_revision;
    const seat = launcherFront(server) orelse return std.math.maxInt(usize);
    const selected: u64 = if (seat.selected) |surface| c.window_owner(surface).*.map_id else 0;
    var count: usize = 0;
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| {
        if (!launcherListed(surface)) continue;
        if (out != null and count < capacity) {
            var state: c.struct_desktop_window_state = .{};
            c.window_floating_state(surface, &state);
            out[count] = .{
                .id = surface.map_id,
                .title = if (surface.title != null) surface.title else "",
                .app_id = surface.app_id,
                .workspace = if (server.workspace_enabled) workspace.slot(surface) else 0,
                .focus_order = surface.focus_order,
                .active = selected == surface.map_id,
                .minimized = surface.minimized,
                .tiling = state.tiling,
                // A dialog or a window of a fixed size floats as well.
                .floats = state.floats or !state.can_float,
                .can_float = state.tiling and state.can_float and workspace.visible(surface),
                .can_split = layouts.inSplit(surface),
            };
        }
        count += 1;
    }
    return count;
}

fn launcherTarget(server: *c.struct_server, id: u64, app_id: []const u8) ?*Surface {
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| {
        if (surface.map_id != id or !launcherListed(surface) or !std.mem.eql(u8, std.mem.span(surface.app_id), app_id)) continue;
        return surface;
    }
    return null;
}

// Only the trusted menu host calls this after dismissing the selected menu.
// Reject old rows, a different mapping/app, or any higher-priority owner.
// Unlike a taskbar click, an already focused window is never minimized.
// The trusted Start host supplies the physical action source, not an IPC
// caller. A button up owns no keys. A keyboard action must occur within
// shellKey's synchronous clean Enter dispatch, before client key tracking.
export fn desktop_launcher_action_allowed(server: *c.struct_server, keyboard: bool) bool {
    const seat = launcherFront(server) orelse return false;
    if (!allowed(seat) or !seat.desktop_focus or
        seat.panel_grab or seat.desktop_grab or seat.dismiss_grab or seat.xdg_menu_target != 0 or seat.xdg_menu_opener_grab or
        seat.switcher.count != 0 or seat.switcher_pointer_grab or c.touch_active(&seat.touch) or
        (server.layer_count != 0 and c.layer_keyboard(server) != null)) return false;
    if (seat.keys.size != 0) return false;
    return seat.launcher_enter_dispatch == keyboard;
}

export fn desktop_launcher_activate(server: *c.struct_server, id: u64, app_id: [*c]const u8, length: usize, revision: u64, keyboard: bool) bool {
    if (!desktop_launcher_action_allowed(server, keyboard) or
        id == 0 or app_id == null or length == 0 or length > 1024 or revision != server.windows_revision) return false;
    const seat = launcherFront(server) orelse return false;
    const identity = app_id[0..length];
    const target = launcherTarget(server, id, identity) orelse return false;
    if (!workspace.visible(target) and !switchTo(seat, workspace.slot(target))) return false;
    const live = launcherTarget(server, id, identity) orelse return false;
    if (!workspace.visible(live)) return false;
    seat_activate_window(seat, lastActive(seat, live));
    return true;
}

export fn desktop_launcher_command(server: *c.struct_server, id: u64, app_id: [*c]const u8, length: usize, revision: u64, keyboard: bool, command: c.enum_desktop_launcher_command) bool {
    if (!desktop_launcher_action_allowed(server, keyboard)) return false;
    const target = launcherBandTarget(server, id, app_id, length, revision) orelse return false;
    switch (command) {
        c.LAUNCHER_CLOSE => c.window_close(target),
        c.LAUNCHER_TOGGLE_FLOATING => return c.window_toggle_floating(target),
        c.LAUNCHER_TOGGLE_SPLIT => return layouts.inSplit(target) and c.window_layout_action(target, c.SHORTCUT_LAYOUT_ROTATE),
        c.LAUNCHER_MOVE_HERE => {
            const here = workspace.active(server);
            if (!server.workspace_enabled or workspace.slot(target) == here) return false;
            var change = layouts.Change.start(server, &.{ workspace.slot(target), here });
            defer change.end();
            carry(server, target, here);
            c.window_refresh(server);
            server.full_repaint = true;
            @import("native_repaint_origin.zig").emit(server, .seat_windows_move_to);
            @import("native_state_note.zig").changed(server);
        },
        else => return false,
    }
    return true;
}

// Internal launcher host only. Query and command both re-resolve the exact
// map ID and raw app identity against the current reported revision.
fn launcherBandTarget(server: *c.struct_server, id: u64, app_id: [*c]const u8, length: usize, revision: u64) ?*Surface {
    _ = launcherFront(server) orelse return null;
    if (id == 0 or app_id == null or length == 0 or length > 1024 or revision != server.windows_revision) return null;
    return launcherTarget(server, id, app_id[0..length]);
}

// Read-only shell preview lease. No pointer or activation token is minted.
export fn desktop_launcher_preview_valid(server: *c.struct_server, id: u64, app_id: [*c]const u8, length: usize, revision: u64) bool {
    const seat = previewSeat(server) orelse return false;
    if (!seat.desktop_focus) return false;
    return launcherBandTarget(server, id, app_id, length, revision) != null;
}

/// No window content for the shell while anything else owns the input.
fn previewSeat(server: *c.struct_server) ?*Seat {
    const seat = launcherFront(server) orelse return null;
    if (server.guard_view != null or seat.transfer != null or seat.grab.target != null or
        seat.switcher.count != 0 or seat.switcher_pointer_grab or c.popup_grab(server) != null or
        (server.layer_count != 0 and c.layer_keyboard(server) != null)) return null;
    return seat;
}

// The taskbar lists the windows of this workspace, minimized ones too. Its
// previews work while a client has the keyboard, unlike Start's.
fn chipPreviewTarget(server: *c.struct_server, id: u64) ?*Surface {
    if (id == 0) return null;
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| {
        if (surface.map_id == id) return if (present(surface) and surface.owner == null) surface else null;
    }
    return null;
}

export fn desktop_chip_preview_source(server: *c.struct_server, id: u64, width: *c_int, height: *c_int) bool {
    _ = previewSeat(server) orelse return false;
    const target = chipPreviewTarget(server, id) orelse return false;
    const size = @import("native_preview.zig").contentSize(target) orelse return false;
    width.* = size.width;
    height.* = size.height;
    return true;
}

export fn desktop_chip_preview_activate(server: *c.struct_server, id: u64) bool {
    const seat = previewSeat(server) orelse return false;
    if (seat.buttons != 0) return false;
    const target = chipPreviewTarget(server, id) orelse return false;
    seat_activate_window(seat, lastActive(seat, target));
    return true;
}

export fn desktop_launcher_band_mask(server: *c.struct_server, id: u64, app_id: [*c]const u8, length: usize, revision: u64) u32 {
    const target = launcherBandTarget(server, id, app_id, length, revision) orelse return 0;
    return @import("native_band.zig").previewMask(target);
}

export fn desktop_launcher_band_action(server: *c.struct_server, id: u64, app_id: [*c]const u8, length: usize, revision: u64, slot: u32) bool {
    if (!desktop_launcher_action_allowed(server, false)) return false;
    const seat = launcherFront(server) orelse return false;
    // The physical first-primary / last-release panel gesture fence is
    // already minted only by shellButton. No held keyboard/chord, synthetic
    // or touch-emulated event can authorize this privileged preview action.
    if (!seat.notification_dispatch) return false;
    seat.notification_dispatch = false; // One control command per completed gesture.
    const target = launcherBandTarget(server, id, app_id, length, revision) orelse return false;
    const band = @import("native_band.zig");
    if (!band.previewAvailable(target, slot)) return false;
    if (target.minimized) {
        // The shared slot policy above admits only bottom for this case.
        return desktop_launcher_activate(server, id, app_id, length, revision, false);
    }
    return band.previewRun(target, slot);
}

fn allowed(seat: *Seat) bool {
    return seat.buttons == 0 and actionContextAllowed(seat);
}

fn actionContextAllowed(seat: *Seat) bool {
    return undisturbed(seat) and focusedLayer(seat) == null;
}

fn undisturbed(seat: *Seat) bool {
    return seat.active and seat.server.*.locker == null and seat.transfer == null and seat.grab.target == null and c.popup_grab(seat.server) == null;
}

/// The panel, launcher or prompt that has the keyboard.
fn focusedLayer(seat: *Seat) ?*Surface {
    if (seat.focus == null or seat.focus.*.root == null or seat.focus.*.root.*.layer == null) return null;
    return seat.focus.*.root;
}

fn choosing(seat: *const Seat) bool {
    return seat.switcher.count != 0 or seat.switcher_pointer_grab or seat.xdg_menu_target != 0 or seat.xdg_menu_opener_grab;
}

/// Whether a dock or window switcher from outside may change windows: under
/// the rules for everyone (`seat_focus_window_id`), except that its own
/// surface may have the keyboard. A switcher asks while it is still open, and
/// takes nothing from anyone. Another one's prompt keeps the keyboard.
pub fn dockAllowed(raw: [*c]Seat, client: ?*c.struct_wl_client) callconv(.c) bool {
    const seat: *Seat = raw orelse return false;
    if (seat.buttons != 0 or !undisturbed(seat) or choosing(seat)) return false;
    const layer = focusedLayer(seat) orelse return true;
    return layer.base != null and c.wl_resource_get_client(layer.base) == client;
}

pub fn showWindow(raw: [*c]Seat, surface: [*c]Surface, client: ?*c.struct_wl_client) callconv(.c) void {
    const seat: *Seat = raw orelse return;
    if (!dockAllowed(seat, client) or !presentAny(surface)) return;
    if (workspace.slot(surface) != workspace.active(seat.server)) enter(seat, workspace.slot(surface));
    retireSelection(seat);
    seat_activate_window(seat, surface);
}

/// What a bar from outside may ask for now, or nothing.
pub fn askWorkspace(raw: [*c]Seat, id: u32, client: ?*c.struct_wl_client) callconv(.c) c.struct_workspace_request {
    const seat: *Seat = raw orelse return .{};
    if (!dockAllowed(seat, client)) return .{};
    return .{ .id = id, .presses = seat.presses, .lock = seat.server.*.lock_epoch, .selection = seat.selection_generation };
}

/// The same request later, if nothing happened that makes it another one.
pub fn showWorkspace(raw: [*c]Seat, request: c.struct_workspace_request, client: ?*c.struct_wl_client) callconv(.c) void {
    const seat: *Seat = raw orelse return;
    if (request.id == 0 or request.id > workspace.count or !std.meta.eql(request, askWorkspace(seat, request.id, client))) return;
    if (workspace.active(seat.server) != request.id) enter(seat, request.id);
}

fn retireSelection(seat: *Seat) void {
    @import("native_pending_focus.zig").clear(seat.server);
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
    if (!seat.server.*.workspace_enabled or workspace.active(seat.server) != id) enter(seat, id);
    return true;
}

fn enter(seat: *Seat, id: u32) void {
    const server = seat.server;
    remember(seat);
    server.*.workspace_enabled = true;
    server.*.workspace_id = id;
    if (comptime @hasDecl(@import("root"), "Host")) layouts.cancelInvisibleSlides(server);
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
}

fn moveTo(seat: *Seat, id: u32) bool {
    if (!allowed(seat) or id == 0 or id > workspace.count) return false;
    const target: *Surface = seat.selected orelse return false;
    if (!present(target) or !c.window_visible(target)) return false;
    const server = seat.server;
    const previous = workspace.active(server);
    if (id == previous) return switchTo(seat, id);
    const root: *Surface = @constCast(workspace.owner(target));
    var change = layouts.Change.start(server, &.{ previous, id });
    defer change.end();
    server.*.workspace_enabled = true;
    server.*.workspace_id = previous;
    server.*.workspace_existing |= workspace.bit(previous) | workspace.bit(id);
    root.workspace_id = id;
    root.strip_return = .{};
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
    var scrolling: u32 = 0;
    for (1..workspace.count + 1) |each| if (layouts.kindOf(server, @intCast(each)) == .scrolling) {
        scrolling |= workspace.bit(@intCast(each));
    };
    state.* = .{ .enabled = server.workspace_enabled, .split_mode = server.automatic_layout, .scrolling_mode = server.automatic_scrolling, .split_active = server.automatic_layout and server.automatic_suspended & workspace.bit(id) == 0, .current = id, .existing = workspace.existing(server), .occupied = workspace.occupied(server), .floating = server.automatic_suspended, .scrolling = scrolling };
}

// Private fixture IPC adapter. Match the real WM policy without routing an
// exact requested ID through the selected window or a fabricated shortcut.
pub const IpcWindowAction = enum { minimize, restore, maximize, fullscreen };

/// A key the user holds is no obstacle: the Enter that started a command is
/// often still down. A test's own key is, for its lease.
fn ipcSeat(server: *c.struct_server) !*Seat {
    const seat = try freeSeat(server);
    return if (seat.keys.size != 0 and server.cancel_test_keys != null) error.Busy else seat;
}

/// The seat, if the user is in the middle of nothing but a key press.
pub fn freeSeat(server: *c.struct_server) !*Seat {
    if (server.locker != null) return error.SessionLocked;
    const seat: *Seat = server.seat orelse return error.Unavailable;
    if (!allowed(seat) or server.guard_view != null or server.capture_suspended or server.failed != 0 or
        seat.panel_grab or seat.desktop_grab or seat.dismiss_grab or seat.switcher.count != 0 or seat.switcher_pointer_grab or
        seat.xdg_menu_target != 0 or seat.xdg_menu_opener_grab or c.touch_active(&seat.touch) or
        (server.layer_count != 0 and c.layer_keyboard(server) != null)) return error.Busy;
    return seat;
}

pub fn ipcMutationAllowed(server: *c.struct_server) !void {
    _ = try ipcSeat(server);
}

pub fn ipcWindow(server: *c.struct_server, id: u64) !*Surface {
    if (id == 0) return error.UnknownWindow;
    var windows = wl.Surfaces.init(&server.surfaces);
    while (windows.next()) |surface| {
        if (surface.map_id != id or surface.visual.buffer == null or !presentAny(surface) or
            surface.tree == null or surface.x_unmanaged or (surface.top == null and server.xwm == null)) continue;
        // Disabled/minimized/off-workspace mappings retain their ID, tree
        // and image even while the applied scene root is absent.
        return surface;
    }
    return error.UnknownWindow;
}

pub fn ipcWindowAction(server: *c.struct_server, id: u64, action: IpcWindowAction) !void {
    const seat = try ipcSeat(server);
    const target = try ipcWindow(server, id);
    switch (action) {
        .minimize => if (!target.minimized) {
            if (server.desktop_input == null or target.root == null or !workspace.visible(target)) return error.WindowUnavailable;
            c.window_minimize(target);
        },
        .maximize => if (!target.maximized) {
            // Classic maximize is a setter, not a toggle.
            if (!c.window_toggle_mode(target, false)) return error.WindowUnavailable;
        },
        .fullscreen => {
            if (!c.window_toggle_mode(target, true)) return error.WindowUnavailable;
        },
        .restore => {
            // Classic prioritizes minimized, then maximized, then fullscreen.
            if (target.minimized) {
                if (c.seat_focus_window_id(seat, id) != 1) return error.WindowUnavailable;
            } else if (target.maximized) {
                if (!c.window_toggle_mode(target, false)) return error.WindowUnavailable;
            } else if (target.fullscreen) {
                if (!c.window_toggle_mode(target, true)) return error.WindowUnavailable;
            }
        },
    }
}

fn ipcWorkspace(server: *c.struct_server, id: u32) !*Seat {
    if (id == 0 or id > workspace.count) return error.InvalidRequest;
    if (!server.workspace_enabled and !server.automatic_layout) return error.WorkspaceModeRequired;
    return ipcSeat(server);
}

pub fn ipcSwitchWorkspace(server: *c.struct_server, id: u32) !void {
    const seat = try ipcWorkspace(server, id);
    if (!switchTo(seat, id)) return error.Unavailable;
}

/// Moves a window with all it owns. The workspace it leaves forgets that it had
/// the focus there.
fn carry(server: *c.struct_server, root: *Surface, destination: u32) void {
    const focus = &server.workspace_focus[workspace.slot(root) - 1];
    if (focus.* != 0) {
        if (ipcWindow(server, focus.*)) |member| {
            if (workspace.owner(member) == root) focus.* = 0;
        } else |_| focus.* = 0;
    }
    root.workspace_id = destination;
    root.strip_return = .{};
}

pub fn ipcMoveWorkspace(server: *c.struct_server, target_id: u64, destination: u32) !void {
    const seat = try ipcWorkspace(server, destination);
    const target = try ipcWindow(server, target_id);
    const root: *Surface = @constCast(workspace.owner(target));
    const source = workspace.slot(root);
    if (source == destination) return;
    // Move the exact owner group, not whichever window happens to be
    // selected. All owned dialogs inherit the owner's slot.
    const previous = workspace.active(server);
    var change = layouts.Change.start(server, &.{ source, destination });
    defer change.end();
    server.workspace_enabled = true;
    server.workspace_id = previous;
    server.workspace_existing |= workspace.bit(source) | workspace.bit(destination) | workspace.bit(previous);
    carry(server, root, destination);
    server.workspace_focus[destination - 1] = target_id;
    server.workspace_desktop[destination - 1] = false;
    // Unlike the keyboard move shortcut, Classic IPC selects the
    // destination and focuses the requested target after the transfer.
    // switchTo retains the real focus history and revalidates the scene.
    if (!switchTo(seat, destination)) return error.Unavailable;
    const live = try ipcWindow(server, target_id);
    if (!workspace.visible(live)) return error.WindowUnavailable;
    retireSelection(seat);
    seat_activate_window(seat, live);
    @import("native_state_note.zig").changed(server);
}

pub fn ipcSetWorkspaceLayout(server: *c.struct_server, id: u32, layout: c.enum_desktop_workspace_layout) !void {
    _ = try ipcWorkspace(server, id);
    if (!server.automatic_layout) return error.Unsupported;
    if (!c.desktop_layout_workspace_set(server, id, layout)) return error.Unavailable;
    if (server.workspace_existing & workspace.bit(id) == 0) {
        server.workspace_existing |= workspace.bit(id);
        @import("native_state_note.zig").changed(server);
    }
}

/// Shortcuts for strips alone. The seat dispatches the others itself.
pub fn shortcutStrip(server: *c.struct_server, code: c_int) !void {
    const seat = try freeSeat(server);
    if (server.automatic_layout) _ = c.window_layout_action(seat.selected, code);
}

pub fn ipcTiling(server: *c.struct_server, id: ?u64, code: c_int) !void {
    _ = try ipcWorkspace(server, workspace.active(server));
    if (!server.automatic_layout) return error.Unsupported;
    const target: ?*Surface = if (id) |requested| try ipcWindow(server, requested) else blk: {
        const focused = @import("native_window.zig").closeTarget(server, null) catch |err| {
            if (err == error.NoFocusedWindow) break :blk null;
            return err;
        };
        break :blk focused;
    };
    if (target) |surface| if (!workspace.visible(surface)) return error.WindowNotVisible;
    if (code == c.SHORTCUT_LAYOUT_WORKSPACE) {
        if (!c.desktop_layout_workspace_toggle(server)) return error.Unavailable;
        return;
    }
    const surface = target orelse return error.NoFocusedWindow;
    const accepted = if (appChoice(code)) |choice|
        saveAppChoice(surface, choice)
    else if (code == c.SHORTCUT_LAYOUT_FLOAT)
        c.window_toggle_floating(surface)
    else
        c.window_layout_action(surface, code);
    if (!accepted) return error.WindowUnavailable;
}
