// Replays one long pseudo-random session through the seat. Every protocol
// event, collaborator call and the resulting seat state feed a trace hash.
// The original seat.c trace at 49a3a2cd was 12530981220707638625.
// Intentional pointer activation now raises/repaints after the first press
// delivery; the dedicated tests below fence that behavioral change.
const std = @import("std");
const c = @import("native_scene");
const trace = @import("trace.zig");
const expect = std.testing.expect;
const Surface = c.struct_surface;
const Seat = c.struct_seat;
const Server = c.struct_server;
const Resource = trace.Resource;
const Fixed = c.wl_fixed_t;
const recorded: u64 = 15470512699667004836;

const Call = enum {
    repaint,
    position,
    desktop_changed,
    desktop_motion,
    panel_motion,
    drag_cancel,
    drag_motion,
    drag_release,
    drag_sync,
    idle_activity,
    idle_sync,
    pointer_sync,
    pointer_finish,
    text_sync,
    text_finish,
    cursor_focus,
    cursor_pointer,
    cursor_finish,
    clipboard_focus,
    touch_sync,
    touch_interrupt,
    touch_capability,
    touch_bind,
    touch_cancel,
    popup_dismiss,
    lock_local,
    remember,
    reset_scroll,
    reset_serials,
    window_close,
    window_focus,
    window_minimize,
    window_raise,
    window_refresh,
    window_resize,
    host_blur,
    host_button,
    host_key,
    host_keymap,
    host_modifiers,
    host_repeat,
    host_guard,
    host_panel,
    state,
};

const slots = &trace.slots;
const number = trace.number;
const calls = trace.Log(Call);
const log = calls.log;

var server: Server = undefined;
var surfaces: [6]Surface = undefined;
var trees: [6]c.struct_rediwm_tree = undefined;
var buffers: [6]c.struct_rediwm_buffer = undefined;
var layer: c.struct_layer = undefined;
var clients: [2]u64 align(16) = undefined;
var opaque_slot: u64 align(16) = 0;
// What the collaborators report next.
var under: ?usize = null;
var popup: ?usize = null;
var exclusive: ?usize = null;
var modal: ?usize = null;
var inside_target = true;
var constrained = false;
var menu = false;
var launcher_probe = false;
var launcher_key_allowed = false;
var launcher_pointer_allowed = false;
var launcher_probe_count: usize = 0;
var panel = false;
var locks_key = false;
var serial_ok = true;
var shortcut: c_int = 0;
var panel_id: u64 = 0;
var notification_grants: usize = 0;

fn index(surface: [*c]const Surface) i64 {
    if (surface == null) return -1;
    return @intCast((@intFromPtr(surface) - @intFromPtr(&surfaces)) / @sizeOf(Surface));
}
fn pick(slot: ?usize) [*c]Surface {
    return if (slot) |i| &surfaces[i] else null;
}
// Focus helpers only ever report mapped surfaces.
fn pickMapped(slot: ?usize) [*c]Surface {
    const i = slot orelse return null;
    return if (surfaces[i].base != null) &surfaces[i] else null;
}

export fn frame_time_ns() u64 {
    return 0;
}
export fn repaint(_: *Server) void {
    log(.repaint, .{});
}
export fn rediwm_node_set_position(node: *c.struct_rediwm_node, x: c_int, y: c_int) void {
    node.x = x;
    node.y = y;
    log(.position, .{ x, y });
}
export fn frame_time_ms() u32 {
    return 7;
}
export fn desktop_changed(_: *Server) void {
    log(.desktop_changed, .{});
}
export fn desktop_motion(_: *Server, x: f64, y: f64, inside: bool) void {
    log(.desktop_motion, .{ x, y, inside });
}
export fn desktop_panel_motion(_: *Server, x: f64, y: f64, inside: bool) bool {
    log(.panel_motion, .{ x, y, inside });
    return panel and inside;
}
export fn drag_cancel(seat: *Seat) void {
    log(.drag_cancel, .{});
    seat.transfer = null;
}
export fn drag_motion(_: *Seat, time: u32) void {
    log(.drag_motion, .{time});
}
export fn drag_release(seat: *Seat) void {
    log(.drag_release, .{});
    seat.transfer = null;
}
export fn drag_sync(_: *Seat) void {
    log(.drag_sync, .{});
}
export fn virtual_pointer_init(_: *Seat) bool {
    return true;
}
export fn idle_init(_: *Seat) bool {
    return true;
}
export fn gestures_leave(_: *Seat, _: ?*Surface) void {}
export fn shortcuts_init(_: *Seat) bool {
    return true;
}
export fn shortcuts_sync(_: *Seat) void {}
export fn shortcuts_revoke(seat: *Seat) bool {
    defer seat.shortcuts_active = null;
    return seat.shortcuts_active != null;
}
export fn activation_init(_: *Seat) bool {
    return true;
}
export fn clipboard_init(_: *Seat, _: ?*c.struct_wl_display) bool {
    return true;
}
export fn idle_activity(_: *Seat) void {
    log(.idle_activity, .{});
}
export fn idle_sync(_: *Seat) void {
    log(.idle_sync, .{});
}
// The focused regression models the real pointer module's current lock.
var fixture_locked = false;
export fn pointer_holds_focus(seat: *const Seat) bool {
    return fixture_locked and seat.active and seat.inside and seat.hover == &surfaces[0] and seat.focus == &surfaces[0] and seat.grab.target == null and seat.transfer == null;
}
export fn pointer_sync(seat: *Seat) void {
    log(.pointer_sync, .{});
    if (fixture_locked and !pointer_holds_focus(seat)) {
        fixture_locked = false;
        seat.protocols.active = null;
    }
}
export fn pointer_finish(_: *Seat) void {
    log(.pointer_finish, .{});
}
export fn pointer_constrain(_: *Seat, x: *Fixed, y: *Fixed) bool {
    if (constrained) {
        x.* = @divTrunc(x.*, 2);
        y.* += 1;
    }
    return !(constrained and x.* & 1 == 1);
}
export fn text_sync(_: *Seat) void {
    log(.text_sync, .{});
}
export fn text_finish(_: *Seat) void {
    log(.text_finish, .{});
}
export fn cursor_focus(cursor: *c.struct_cursor, surface: [*c]Surface, serial: u32) void {
    if (RimProbe.outer_reach) {
        cursor.client = if (surface != null) surface.*.base.*.client else null;
        cursor.child_serial = serial;
        cursor.shape = c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_DEFAULT;
    }
    log(.cursor_focus, .{ index(surface), serial });
}
export fn cursor_compositor_shape(cursor: *c.struct_cursor, value: u32) void {
    if (cursor.client == null) cursor.shape = value;
}
export fn cursor_pointer(_: *c.struct_cursor, pointer: ?*c.struct_wl_pointer) void {
    log(.cursor_pointer, .{pointer != null});
}
export fn cursor_finish(_: *c.struct_cursor) void {
    log(.cursor_finish, .{});
}
export fn cursor_set(_: ?*c.struct_wl_client, _: Resource, _: u32, _: Resource, _: i32, _: i32) void {}
export fn clipboard_focus(_: *Seat, client: ?*c.struct_wl_client) void {
    log(.clipboard_focus, .{if (client) |live| @intFromBool(@as(*anyopaque, live) == @as(*anyopaque, &clients[1])) else @as(i32, -1)});
}
var direct_touch_active = false;
export fn touch_active(touch: *c.struct_touch) bool {
    return touch.emulating or direct_touch_active;
}
export fn touch_sync(_: *c.struct_touch) void {
    log(.touch_sync, .{});
}
export fn touch_interrupt(touch: *c.struct_touch) void {
    log(.touch_interrupt, .{});
    touch.emulating = false;
}
export fn touch_capability(touch: *c.struct_touch, _: ?*c.struct_wl_seat, present: bool) void {
    log(.touch_capability, .{present});
    touch.parent = if (present) @ptrCast(&opaque_slot) else null;
}
export fn touch_bind(_: *c.struct_touch, _: ?*c.struct_wl_client, binding: Resource, id: u32) void {
    log(.touch_bind, .{ number(binding), id });
}
fn touchCancel(_: ?*anyopaque, _: ?*c.struct_wl_touch) callconv(.c) void {
    log(.touch_cancel, .{});
}
export const seat_touch_events: c.struct_wl_touch_listener = .{ .cancel = touchCancel };
export const seat_pointer_events: c.struct_wl_pointer_listener = .{};
export fn popup_grab(_: *Server) [*c]Surface {
    return pick(popup);
}
export fn popup_dismiss(surface: [*c]Surface) void {
    log(.popup_dismiss, .{index(surface)});
    popup = null;
}
export fn lock_key(_: *Server, _: u32, _: bool) bool {
    return locks_key;
}
export fn lock_local(_: *Server) void {
    log(.lock_local, .{});
}
export fn layer_keyboard(_: *Server) [*c]Surface {
    return pickMapped(exclusive);
}
export fn layer_accepts_focus(surface: *Surface) bool {
    return surface.layer == null or exclusive != null;
}
export fn remember_input(_: *Seat, resource: Resource, serial: u32) void {
    if (RimProbe.enabled and (number(resource) == 12 or number(resource) == 13)) RimProbe.remembered[number(resource) - 12] += 1;
    log(.remember, .{ number(resource), serial });
}
var selection_enter_count: usize = 0;
var selection_enter_resource: Resource = null;
var selection_enter_event_count: usize = 0;
export fn remember_selection_enter(_: *Seat, resource: Resource, _: u32) void {
    selection_enter_count += 1;
    selection_enter_resource = resource;
    selection_enter_event_count = trace.wire.count(.event);
}
export fn seat_reset_scroll(_: *Seat) void {
    log(.reset_scroll, .{});
}
export fn seat_reset_serials(_: *Seat) void {
    log(.reset_serials, .{});
}
export fn seat_take_serial(_: *Seat, _: ?*c.struct_wl_client, _: u32, _: c.enum_serial_use) bool {
    return serial_ok;
}
export fn surface_at(_: *Server, x: Fixed, y: Fixed, sx: *Fixed, sy: *Fixed) [*c]Surface {
    const target = under orelse return null;
    if (surfaces[target].base == null) return null;
    sx.* = x -% 256;
    sy.* = y -% 512;
    return &surfaces[target];
}
export fn surface_local(_: [*c]Surface, x: Fixed, y: Fixed, _: bool, sx: *Fixed, sy: *Fixed) bool {
    if (!inside_target) return false;
    sx.* = x;
    sy.* = y;
    return true;
}
export fn rediwm_buffer_size(_: [*c]c.struct_rediwm_buffer, width: *c_int, height: *c_int) void {
    width.* = 100;
    height.* = 80;
}
var resize_fixture_bounds: ?c.struct_rediwm_snap = null;
export fn window_bounds(surface: [*c]Surface) c.struct_rediwm_snap {
    if (resize_fixture_bounds) |box| return box;
    const i: c_int = @intCast(index(surface));
    return .{ .x = 10 * i, .y = 7 * i, .width = 100 + i, .height = if (i == 5) 0 else 80 + i };
}
export fn window_modal(surface: [*c]Surface) [*c]Surface {
    const blocker = pickMapped(modal);
    return if (blocker != null and surface == @as([*c]Surface, &surfaces[0])) blocker else surface;
}
export fn window_owner(surface: [*c]Surface) [*c]Surface {
    return if (surface.*.owner != null) surface.*.owner else surface;
}
var last_closed_index: i64 = -1;
export fn window_close(surface: [*c]Surface) void {
    last_closed_index = index(surface);
    log(.window_close, .{last_closed_index});
}
var tile_action: c_int = 0;
export fn window_tile_step(surface: [*c]Surface, action: c_int) bool {
    if (surface == null) return false;
    tile_action = action;
    return true;
}
export fn window_visible(surface: [*c]Surface) bool {
    var cur = surface;
    while (cur != null) : (cur = cur.*.owner) {
        if (cur.*.minimized or cur.*.base == null) return false;
    }
    return true;
}
var float_toggles: usize = 0;
export fn window_toggle_floating(surface: [*c]Surface) bool {
    if (surface == null) return false;
    float_toggles += 1;
    return true;
}
var layout_action: c_int = 0;
var top_toggles: usize = 0;
var force_closes: usize = 0;
export fn window_floating_state(_: [*c]Surface, _: *c.struct_desktop_window_state) void {}
export fn window_always_on_top(_: [*c]const Surface) bool {
    return top_toggles % 2 != 0;
}
export fn window_toggle_always_on_top(_: [*c]Surface) void {
    top_toggles += 1;
}
export fn window_force_close(_: [*c]Surface) void {
    force_closes += 1;
}
export fn window_layout_action(surface: [*c]Surface, action: c_int) bool {
    if (surface == null) return false;
    layout_action = action;
    return true;
}
export fn desktop_layout_workspace_toggle(_: *anyopaque) bool {
    layout_action = c.SHORTCUT_LAYOUT_WORKSPACE;
    return true;
}
var toggle_modes: usize = 0;
var last_fullscreen: bool = false;
export fn window_toggle_mode(surface: [*c]Surface, fullscreen: bool) bool {
    if (surface == null) return false;
    toggle_modes += 1;
    last_fullscreen = fullscreen;
    return true;
}
export fn window_focus(_: *Server, surface: [*c]Surface) void {
    log(.window_focus, .{index(surface)});
}
export fn window_minimize(surface: [*c]Surface) void {
    log(.window_minimize, .{index(surface)});
    surface.*.minimized = true;
    // Match window_minimize -> repaint -> sceneChanged before returning.
    if (RimProbe.enabled and surface == &surfaces[0]) {
        under = 1;
        surface.*.root = null;
        server.seat.*.selected = &surfaces[1];
        server.sync_focus.?(server.seat);
    }
}
var raise_probe = false;
var raised: i64 = -1;
var wire_buttons: usize = 0;
var last_button_slot: usize = 0;
var buttons_before_raise: usize = 0;
var serial_before_raise: u32 = 0;
var redirect_after_raise: ?usize = null;
fn observeButtonWire(slot: usize, opcode: u32) usize {
    if ((slot == 12 or slot == 13) and opcode == c.WL_POINTER_BUTTON) {
        wire_buttons += 1;
        last_button_slot = slot;
    }
    return 0;
}
export fn window_raise(surface: [*c]Surface) void {
    log(.window_raise, .{index(surface)});
    if (raise_probe) {
        raised = index(surface);
        buttons_before_raise = wire_buttons;
        serial_before_raise = @as(*Seat, server.seat).press_serial;
        if (redirect_after_raise) |next| under = next;
    }
}
export fn window_refresh(_: *Server) void {
    log(.window_refresh, .{});
}
var restore_allowed = false;
var restore_starts: usize = 0;
var restore_updates: usize = 0;
var restore_ends: usize = 0;
var restore_cancelled = false;
var edge_candidate: c.struct_edge_snap = .{};
var edge_drops: usize = 0;
var edge_origin: ?c.struct_rediwm_snap = null;
export fn window_edge_target(_: *Surface, _: f64, _: f64, result: *c.struct_edge_snap) bool {
    result.* = edge_candidate;
    return result.kind != 0;
}
export fn window_edge_drop(_: *Surface, _: f64, _: f64, expected: *const c.struct_edge_snap, origin: [*c]const c.struct_rediwm_snap) bool {
    if (!std.meta.eql(edge_candidate, expected.*)) return false;
    edge_drops += 1;
    edge_origin = if (origin != null) origin.* else null;
    return true;
}

var seam_effective_x: ?f64 = null;
export fn window_move_seam(_: *Surface, _: *c.struct_move_seam_state, x: f64, y: f64, effective_x: *f64, effective_y: *f64) void {
    effective_x.* = seam_effective_x orelse x;
    effective_y.* = y;
}
export fn window_edge_target_move(s: *Surface, x: f64, y: f64, _: *const c.struct_move_seam_state, result: *c.struct_edge_snap) bool {
    return window_edge_target(s, x, y, result);
}
export fn window_edge_drop_move(s: *Surface, x: f64, y: f64, _: *const c.struct_move_seam_state, expected: *const c.struct_edge_snap, origin: [*c]const c.struct_rediwm_snap) bool {
    return window_edge_drop(s, x, y, expected, origin);
}

export fn window_drag_restore_can(_: [*c]Surface) bool {
    return restore_allowed;
}
export fn window_drag_restore_start(_: [*c]Surface, _: f64, _: f64, _: f64, _: f64) bool {
    restore_starts += 1;
    return true;
}
export fn window_drag_restore_update(_: [*c]Surface, _: f64, _: f64) void {
    restore_updates += 1;
}
export fn window_drag_restore_end(_: [*c]Surface, cancel: bool) void {
    restore_ends += 1;
    restore_cancelled = cancel;
}

var divider_allowed = true;
var divider_held = false;
var divider_steps: usize = 0;
var divider_cancelled = false;
var divider_ends: usize = 0;
export fn window_arrange_can(_: *Surface) bool {
    return false;
}
export fn window_arrange_target(_: *Surface, _: f64, _: f64, _: *c.struct_edge_snap) bool {
    return false;
}
export fn window_arrange_drop(_: *Surface, _: f64, _: f64, _: *const c.struct_edge_snap) bool {
    return false;
}
// The traces have no strips.
export fn window_seam_begin(_: *Surface, _: f64, _: f64) bool {
    return false;
}
export fn window_divider_begin(_: *Surface, _: u32) bool {
    divider_held = divider_allowed;
    return divider_held;
}
export fn window_divider_drag(_: *Surface, _: f64, _: f64) bool {
    divider_steps += 1;
    return divider_held;
}
export fn window_divider_end(_: *Server, cancel: bool) void {
    divider_held = false;
    divider_cancelled = cancel;
    divider_ends += 1;
}
export fn window_resize(surface: [*c]Surface, box: c.struct_rediwm_snap, edges: u32, active: bool) void {
    log(.window_resize, .{ index(surface), box.x, box.y, box.width, box.height, edges, active });
}

var revoke_click_on_press = false;
var move_modifier = false;
const Host = struct {
    fn blur(_: ?*anyopaque) callconv(.c) void {
        log(.host_blur, .{});
    }
    fn button(_: ?*anyopaque, code: u32, pressed: bool) callconv(.c) void {
        log(.host_button, .{ code, pressed });
        if (pressed and revoke_click_on_press) server.capture_epoch += 1;
    }
    fn key(_: ?*anyopaque, code: u32, pressed: bool) callconv(.c) void {
        log(.host_key, .{ code, pressed });
        if (launcher_probe and pressed) {
            launcher_probe_count += 1;
            launcher_key_allowed = c.desktop_launcher_action_allowed(&server, true);
            launcher_pointer_allowed = c.desktop_launcher_action_allowed(&server, false);
        }
    }
    fn keymap(_: ?*anyopaque, fd: c_int, size: u32) callconv(.c) void {
        log(.host_keymap, .{ fd, size });
    }
    fn modifiers(_: ?*anyopaque, a: u32, b: u32, d: u32, e: u32) callconv(.c) void {
        log(.host_modifiers, .{ a, b, d, e });
    }
    fn repeat(_: ?*anyopaque, rate: c_int, delay: c_int) callconv(.c) void {
        log(.host_repeat, .{ rate, delay });
    }
    fn guard(_: ?*anyopaque) callconv(.c) void {
        log(.host_guard, .{});
    }
    fn moveModifier(_: ?*anyopaque) callconv(.c) bool {
        return move_modifier;
    }
    fn menuOpen(_: ?*anyopaque) callconv(.c) bool {
        return menu;
    }
    fn shortcutFor(_: ?*anyopaque, _: u32) callconv(.c) c_int {
        return shortcut;
    }
    fn panelButton(_: ?*anyopaque, code: u32, pressed: bool) callconv(.c) u64 {
        log(.host_panel, .{ code, pressed });
        if (server.seat != null and server.seat.*.notification_dispatch) notification_grants += 1;
        return if (pressed) panel_id else 0;
    }
    const table: c.struct_desktop_host = .{
        .blur = blur,
        .button = button,
        .key = key,
        .keymap = keymap,
        .modifiers = modifiers,
        .repeat = repeat,
        .guard_clear = guard,
        .menu_open = menuOpen,
        .move_modifier = moveModifier,
        .shortcut = shortcutFor,
        .panel_button = panelButton,
    };
};

fn setup() !*Seat {
    server = .{ .desktop_input = &Host.table };
    c.wl_list_init(&server.surfaces);
    c.wl_list_init(&server.stack);
    trace.reset();
    trace.interfaces[1..4].* = .{ &c.wl_seat_interface, &c.wl_pointer_interface, &c.wl_keyboard_interface };
    layer = .{};
    for (&surfaces, &trees, &buffers, 0..) |*surface, *tree, *buffer, i| {
        surface.* = .{ .server = &server, .tree = tree, .root = surface, .map_id = i + 1 };
        tree.* = .{};
        buffer.* = .{ .image = @ptrCast(&opaque_slot) };
        surface.visual.buffer = buffer;
        surface.visual.surface = surface;
        surface.window.geometry = .{ .x = 3, .y = 4 };
        slots[i].resource.client = @ptrCast(&clients[i % 2]);
        surface.base = &slots[i].resource;
        surface.top = surface.base;
        c.wl_list_insert(server.surfaces.prev, &surface.link);
        c.wl_list_insert(server.stack.prev, &surface.visual.link);
    }
    surfaces[1].owner = &surfaces[0];
    surfaces[0].last_active = 2;
    surfaces[2].lock_head = &server.heads[0];
    surfaces[3].layer = &layer;
    surfaces[3].top = null;
    surfaces[4].top = null;
    surfaces[4].popup = .{ .parent = &surfaces[0], .grabbed = true };
    surfaces[5].popup = .{ .parent = &surfaces[4], .grabbed = true };
    surfaces[5].xwayland = true;
    try expect(c.seat_init(&server));
    const seat: *Seat = server.seat;
    // Version 3 has neither pointer frames nor key repeat.
    trace.bindGlobal(&c.wl_seat_interface, &clients[0], seat, 3, 8);
    trace.bindGlobal(&c.wl_seat_interface, &clients[1], seat, 9, 9);
    c.seat_bind_parent(seat, trace.proxy(c.struct_wl_registry, 0), 44, 7);
    return seat;
}

const Bindings = c.struct_wl_seat_interface;
fn device(kind: usize, client: usize) void {
    const binding = &slots[8 + client];
    const requests: *const Bindings = @ptrCast(@alignCast(binding.requests.?));
    const id: u32 = @intCast(12 + kind * 2 + client);
    if (slots[id].requests != null) return trace.wl_resource_destroy(&slots[id].resource);
    const get = if (kind == 0) requests.get_pointer else requests.get_keyboard;
    get.?(binding.resource.client, &binding.resource, id);
}

fn record(seat: *Seat) void {
    const grab = &seat.grab;
    log(.state, .{
        index(seat.hover),    index(seat.focus),       index(seat.selected), seat.inside,           seat.active,          seat.desktop_grab,
        seat.desktop_focus,   seat.panel_hover,        seat.panel_grab,      seat.x,                seat.y,               seat.sx,
        seat.sy,              seat.buttons,            seat.press_serial,    seat.press_x,          seat.press_y,         index(grab.target),
        grab.edges,           grab.initial.x,          grab.requested.x,     grab.requested.y,      grab.requested.width, grab.requested.height,
        seat.consumed_escape, seat.keys.size,          seat.dismiss_grab,    seat.capabilities,     seat.observed,        seat.cursor.parent_serial,
        seat.cursor.inside,   server.desktop_selected, server.pending_focus, seat.transfer != null,
    });
    const keys: [*c]const u32 = @ptrCast(@alignCast(seat.keys.data));
    for (0..seat.keys.size / 4) |i| log(.state, .{keys[i]});
}

fn step(seat: *Seat, random: std.Random) void {
    const chance = random.uintLessThan(u32, 100);
    const pointer: ?*c.struct_wl_pointer = if (random.boolean()) seat.pointer else null;
    const x: Fixed = random.intRangeAtMost(i32, -20000, 90000);
    const y: Fixed = random.intRangeAtMost(i32, -20000, 90000);
    if (chance < 24) {
        c.seat_motion(seat, pointer, random.int(u16), x, y);
    } else if (chance < 42) {
        c.seat_button(seat, pointer, 1, random.int(u16), 272 + random.uintLessThan(u32, 2), @intFromBool(random.boolean()));
    } else if (chance < 56) {
        const events = &c.seat_keyboard_events;
        const code = if (random.uintLessThan(u32, 4) == 0) 1 else 30 + random.uintLessThan(u32, 4);
        events.key.?(seat, null, 1, 5, code, @intFromBool(random.boolean()));
    } else if (chance < 60) {
        c.seat_enter(seat, pointer, random.int(u8), null, x, y);
    } else if (chance < 62) {
        c.seat_leave(seat, pointer, 0, null);
    } else if (chance < 67) {
        const events = &c.seat_keyboard_events;
        var held: c.struct_wl_array = undefined;
        c.wl_array_init(&held);
        defer c.wl_array_release(&held);
        const key: *u32 = @ptrCast(@alignCast(c.wl_array_add(&held, 4).?));
        key.* = 30;
        switch (random.uintLessThan(u32, 5)) {
            0 => events.leave.?(seat, null, 0, null),
            1 => events.modifiers.?(seat, null, 0, random.int(u8), 0, random.int(u2), 1),
            2 => events.repeat_info.?(seat, null, random.int(u8), 200),
            else => events.enter.?(seat, null, 0, null, &held),
        }
    } else if (chance < 72) {
        // The parent seat adds or removes devices.
        const flags = random.int(u3) | @as(u32, if (random.uintLessThan(u32, 3) != 0) 3 else 0);
        trace.proxy_version = if (random.boolean()) 9 else 2;
        trace.listener(c.struct_wl_seat_listener, 1).capabilities.?(seat, trace.proxy(c.struct_wl_seat, 1), flags);
        if (seat.keyboard != null and seat.keymap < 0) {
            const reader = std.c.dup(0);
            c.seat_keyboard_events.keymap.?(seat, null, 1, reader, 60);
        }
    } else if (chance < 74) {
        device(random.uintLessThan(usize, 2), random.uintLessThan(usize, 2));
    } else if (chance < 78) {
        const id = random.uintLessThan(usize, surfaces.len);
        const binding = &slots[8 + id % 2].resource;
        const edges = random.uintLessThan(u32, 11);
        const wanted = if (random.uintLessThan(u32, 4) == 0) 1 else seat.press_serial;
        const target = if (seat.hover != null and random.boolean()) seat.hover else @as([*c]Surface, &surfaces[id]);
        server.begin_grab.?(target, binding, wanted, if (random.boolean()) 0 else edges);
    } else if (chance < 80) {
        _ = c.seat_touch_focus(seat, if (random.boolean()) pick(under) else null);
    } else if (chance < 82) {
        server.sync_focus.?(seat);
    } else if (chance < 83) {
        const mode = random.uintLessThan(u32, 3);
        if (mode == 0) c.seat_activate_window(seat, &surfaces[random.uintLessThan(usize, 2)]);
        if (mode == 1) c.seat_begin_drag(seat);
        if (mode == 2) log(.state, .{server.allow_popup.?(&surfaces[4], &slots[8].resource, 3)});
    } else if (chance < 84) {
        // Locking always starts from reset input.
        server.locker = if (server.locker == null) &server.guard else null;
        if (server.locker != null) server.reset_input.?(seat);
        server.sync_focus.?(seat);
    } else if (chance < 87) {
        if (seat.grab.target == null and seat.buttons != 0) seat.transfer = @ptrCast(&opaque_slot);
        server.drag_icon = if (random.boolean()) &surfaces[5] else null;
    } else {
        const slot = random.uintLessThan(usize, 7);
        under = if (slot < 6) slot else null;
        const surface = &surfaces[random.uintLessThan(usize, surfaces.len)];
        switch (random.uintLessThan(u32, 16)) {
            0 => popup = if (random.boolean()) 4 + random.uintLessThan(usize, 2) else null,
            1 => exclusive = if (random.uintLessThan(u32, 3) == 0) 3 else null,
            2 => modal = if (random.boolean()) 1 else null,
            3 => inside_target = random.uintLessThan(u32, 4) != 0,
            4 => constrained = random.uintLessThan(u32, 3) == 0,
            5 => menu = random.uintLessThan(u32, 3) == 0,
            6 => panel = random.uintLessThan(u32, 3) == 0,
            7 => locks_key = random.uintLessThan(u32, 4) == 0,
            8 => shortcut = random.intRangeAtMost(c_int, 0, 4),
            9 => panel_id = random.uintLessThan(u32, 7),
            10 => surface.base = if (surface.base == null) &slots[@intCast(index(surface))].resource else null,
            11 => surface.maximized = random.uintLessThan(u32, 4) == 0,
            12 => surface.minimized = random.boolean(),
            13 => server.pending_focus = random.uintLessThan(u32, 7),
            14 => server.layer_count = random.int(u1),
            15 => {
                seat.touch.emulating = random.boolean();
                seat.protocols.active = if (random.boolean()) @ptrCast(&opaque_slot) else null;
                surface.window.limits = .{ .min_width = random.int(u6), .max_width = random.int(u8), .max_height = random.int(u13) };
                serial_ok = random.boolean();
            },
            else => unreachable,
        }
    }
}

test "seat replays the recorded event order, focus and grab state" {
    const seat = try setup();
    const requests: *const Bindings = @ptrCast(@alignCast(slots[8].requests.?));
    requests.get_keyboard.?(slots[8].resource.client, &slots[8].resource, 30);
    requests.get_touch.?(slots[8].resource.client, &slots[8].resource, 30);
    try expect(trace.wire.count(.post_error) == 2 and slots[30].requests == null);
    trace.listener(c.struct_wl_seat_listener, 1).capabilities.?(seat, trace.proxy(c.struct_wl_seat, 1), 7);
    requests.get_touch.?(slots[8].resource.client, &slots[8].resource, 30);
    var prng = std.Random.DefaultPrng.init(541);
    for (0..40_000) |_| {
        step(seat, prng.random());
        record(seat);
    }
    c.seat_remove_parent(seat, 45);
    try expect(seat.parent != null);
    for (12..16) |i| if (slots[i].requests != null) trace.wl_resource_destroy(&slots[i].resource);
    c.seat_finish(seat);
    // The session must have exercised every collaborator.
    try calls.expectComplete();
    try trace.wire.expectComplete();
    try std.testing.expectEqual(recorded, trace.hash);
}

test "emoji paste is fenced to the original mapped window and selection generation" {
    popup = null;
    exclusive = null;
    var isolated_server: Server = .{};
    var first: Surface = .{ .map_id = 7 };
    var second: Surface = .{ .map_id = 8 };
    // The validity check only reads the mapping/role markers, never sends
    // any keys or calls methods on these sentinel resources.
    first.root = &first;
    first.top = @ptrCast(&opaque_slot);
    first.base = @ptrCast(&opaque_slot);
    second.root = &second;
    second.top = @ptrCast(&opaque_slot);
    second.base = @ptrCast(&opaque_slot);
    var seat: Seat = .{ .server = &isolated_server, .selected = &first, .active = true, .keymap = 0 };
    isolated_server.seat = &seat;
    const target: c.struct_emoji_target = .{ .map_id = 7, .generation = 1 };
    try expect(c.desktop_emoji_valid(&isolated_server, &target));
    isolated_server.pending_focus = 8;
    try expect(!c.desktop_emoji_valid(&isolated_server, &target));
    isolated_server.pending_focus = 0;
    seat.selected = &second;
    try expect(!c.desktop_emoji_valid(&isolated_server, &target));
    seat.selected = &first;
    try expect(!c.desktop_emoji_valid(&isolated_server, &target));
    try expect(!c.desktop_emoji_paste(&isolated_server, &target, 47, 1, 0));
    const current: c.struct_emoji_target = .{ .map_id = 7, .generation = seat.selection_generation };
    try expect(c.desktop_emoji_valid(&isolated_server, &current));
    isolated_server.locker = @ptrCast(&opaque_slot);
    try expect(!c.desktop_emoji_valid(&isolated_server, &current));
    try expect(!c.desktop_emoji_paste(&isolated_server, &current, 47, 1, 0));
    isolated_server.locker = null;
    seat.shortcuts_active = &seat;
    try expect(!c.desktop_emoji_valid(&isolated_server, &current));
    seat.shortcuts_active = null;
    seat.inhibited = true; // A playing video only holds off idle.
    try expect(c.desktop_emoji_valid(&isolated_server, &current));
    seat.inhibited = false;
    seat.active = false;
    try expect(!c.desktop_emoji_valid(&isolated_server, &current));
}

test "native hardware and media keys are consumed once and never forwarded to the client" {
    const Helper = struct {
        var count_audio: usize = 0;
        var count_media: usize = 0;
        fn media(_: ?*anyopaque, code: u32) callconv(.c) bool {
            if (code != 164) return false;
            count_media += 1;
            return true;
        }
        fn audio(_: ?*anyopaque, code: u32) callconv(.c) bool {
            if (code != 115) return false;
            count_audio += 1;
            return true;
        }
    };
    const seat = try setup();
    defer c.seat_finish(seat);
    var host = Host.table;
    host.audio_key = Helper.audio;
    host.media_key = Helper.media;
    seat.server.*.desktop_input = &host;
    seat.active = true;
    seat.desktop_focus = false;
    locks_key = false;
    seat.server.*.locker = null;
    Helper.count_audio = 0;
    Helper.count_media = 0;
    shortcut = c.SHORTCUT_NONE;
    popup = null;
    menu = false;
    const events = &c.seat_keyboard_events;
    events.key.?(seat, null, 1, 5, 115, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    try expect(Helper.count_audio == 1 and seat.keys.size == 0);
    events.key.?(seat, null, 2, 6, 115, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(Helper.count_audio == 1 and seat.keys.size == 0);
    events.key.?(seat, null, 2, 6, 164, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    try expect(Helper.count_media == 1 and seat.keys.size == 0);
    events.key.?(seat, null, 2, 6, 164, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(Helper.count_media == 1 and seat.keys.size == 0);
    // The local/external lock path owns hardware input while locked.
    seat.server.*.locker = &seat.server.*.guard;
    locks_key = true;
    defer locks_key = false;
    events.key.?(seat, null, 3, 7, 115, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    try expect(Helper.count_audio == 1 and seat.keys.size == 0);
    events.key.?(seat, null, 4, 8, 164, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    try expect(Helper.count_media == 1 and seat.keys.size == 0);
}

test "capture shortcut selects the physical output containing the pointer" {
    const Helper = struct {
        var head: ?u32 = null;
        var picker: bool = false;
        fn open(_: ?*anyopaque, selected: u32, is_picker: bool) callconv(.c) bool {
            head = selected;
            picker = is_picker;
            return true;
        }
    };
    const seat = try setup();
    defer c.seat_finish(seat);
    var host = Host.table;
    host.capture_open = Helper.open;
    seat.server.*.desktop_input = &host;
    seat.server.*.head_count = 2;
    seat.server.*.heads[0].index = 0;
    seat.server.*.heads[0].box = .{ .width = 1200, .height = 800 };
    seat.server.*.heads[1].index = 1;
    seat.server.*.heads[1].box = .{ .x = -800, .y = -120, .width = 800, .height = 900 };
    seat.x = c.wl_fixed_from_int(-100);
    seat.y = c.wl_fixed_from_int(20);
    seat.active = true;
    seat.desktop_focus = false;
    locks_key = false;
    seat.server.*.locker = null;
    popup = null;
    menu = false;
    seat.buttons = 0;
    seat.grab.target = null;
    seat.transfer = null;
    seat.focus = null;
    shortcut = c.SHORTCUT_SCREENSHOT_REGION;
    const events = &c.seat_keyboard_events;
    events.key.?(seat, null, 1, 5, 31, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    try expect(Helper.head == 1 and Helper.picker and seat.keys.size == 0);
    events.key.?(seat, null, 2, 6, 31, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    seat.x = c.wl_fixed_from_int(500);
    seat.y = c.wl_fixed_from_int(400);
    shortcut = c.SHORTCUT_SCREENSHOT_OUTPUT;
    events.key.?(seat, null, 3, 7, 99, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    try expect(Helper.head == 0 and !Helper.picker and seat.keys.size == 0);
    events.key.?(seat, null, 4, 8, 99, c.WL_KEYBOARD_KEY_STATE_RELEASED);
}

test "recording toggle can stop during an unrelated pointer grab without opening a picker" {
    const Helper = struct {
        var allow: ?bool = null;
        var head: ?u32 = null;
        fn toggle(_: ?*anyopaque, selected: u32, allow_open: bool) callconv(.c) bool {
            allow = allow_open;
            head = selected;
            return true;
        }
    };
    const seat = try setup();
    defer c.seat_finish(seat);
    var host = Host.table;
    host.recording_toggle = Helper.toggle;
    seat.server.*.desktop_input = &host;
    seat.server.*.head_count = 1;
    seat.server.*.heads[0].index = 0;
    seat.server.*.heads[0].box = .{ .width = 100, .height = 100 };
    seat.active = true;
    seat.desktop_focus = false;
    locks_key = false;
    seat.server.*.locker = null;
    popup = null;
    menu = false;
    seat.buttons = 1;
    shortcut = c.SHORTCUT_RECORD_SCREEN;
    const events = &c.seat_keyboard_events;
    events.key.?(seat, null, 1, 5, 19, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    try expect(Helper.head == 0 and Helper.allow == false and seat.keys.size == 0);
    events.key.?(seat, null, 2, 6, 19, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    seat.buttons = 0;
    seat.grab.target = null;
    seat.transfer = null;
    seat.focus = null;
    events.key.?(seat, null, 3, 7, 19, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    try expect(Helper.allow == true and seat.keys.size == 0);
    events.key.?(seat, null, 4, 8, 19, c.WL_KEYBOARD_KEY_STATE_RELEASED);
}

test "native keyboard group bridge accepts only live direct keyboards, including the lock screen" {
    const Fixture = struct {
        requested: ?u32 = null,

        fn change(context: ?*anyopaque, group: u32) callconv(.c) bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.requested = group;
            return group < 2;
        }
    };
    var fixture: Fixture = .{};
    var local_server = std.mem.zeroes(Server);
    var local_seat = std.mem.zeroes(Seat);
    local_server.seat = &local_seat;
    local_seat.server = &local_server;
    local_seat.active = true;
    local_seat.capabilities = c.WL_SEAT_CAPABILITY_KEYBOARD;
    try expect(!c.desktop_keyboard_group_available(&local_server));
    try expect(!c.desktop_set_keyboard_group(&local_server, 1));
    local_server.direct_input_owner = &fixture;
    local_server.change_keyboard_group = Fixture.change;
    try expect(c.desktop_keyboard_group_available(&local_server));
    try expect(c.desktop_set_keyboard_group(&local_server, 1));
    try expect(fixture.requested == 1);
    local_server.locker = &local_server.guard;
    try expect(c.desktop_set_keyboard_group(&local_server, 0));
    try expect(fixture.requested == 0);
    local_seat.active = false;
    try expect(!c.desktop_set_keyboard_group(&local_server, 1));
    local_seat.active = true;
    local_seat.capabilities = 0;
    try expect(!c.desktop_set_keyboard_group(&local_server, 1));
    try expect(fixture.requested == 0);
}

test "native IME candidate receives pointer targeting without stealing window selection" {
    popup = null;
    exclusive = null;
    var fixture_server: Server = .{};
    var application: Surface = .{ .map_id = 33 };
    var candidate: Surface = .{ .ime_role = true, .ime_visible = true };
    application.root = &application;
    candidate.root = &candidate;
    var seat: Seat = .{ .server = &fixture_server, .selected = &application, .focus = &application, .active = true };
    try expect(c.seat_touch_focus(&seat, &candidate));
    try expect(seat.selected == &application and seat.focus == &application);
    candidate.ime_visible = false;
    try expect(c.seat_touch_focus(&seat, &candidate));
    try expect(seat.selected == &application and seat.focus == &application);
}

/// Consumed like Classic's in any case, but only a tiling desktop saves, for
/// the selected window's app.
fn appChoiceKeys(seat: *Seat, events: *const c.struct_wl_keyboard_listener) !void {
    const Saved = struct {
        var count: usize = 0;
        var window: u64 = 0;
        var choice: c_int = 0;
        fn save(_: ?*anyopaque, app_id: [*c]const u8, id: u64, wanted: c_int) callconv(.c) void {
            std.debug.assert(std.mem.eql(u8, std.mem.span(app_id), "org.example.App"));
            count += 1;
            window = id;
            choice = wanted;
        }
    };
    const desktop = seat.server;
    const before = desktop.*.desktop_input;
    var host = before.*;
    host.save_float_choice = Saved.save;
    desktop.*.desktop_input = &host;
    var name = "org.example.App".*;
    const surface: *Surface = seat.selected;
    surface.app_id = &name;
    defer {
        surface.app_id = null;
        desktop.*.automatic_layout = false;
        desktop.*.desktop_input = before;
    }
    Saved.count = 0;
    for ([_]bool{ false, true }) |tiling| {
        desktop.*.automatic_layout = tiling;
        for ([_]c_int{ c.SHORTCUT_ALWAYS_FLOAT_APP, c.SHORTCUT_ALWAYS_TILE_APP, c.SHORTCUT_FORGET_APP }, [_]c_int{ 1, -1, 0 }, 1..) |code, choice, n| {
            shortcut = code;
            events.key.?(seat, null, 9, 9, 37, c.WL_KEYBOARD_KEY_STATE_PRESSED);
            try expect(seat.keys.size == 0);
            events.key.?(seat, null, 10, 10, 37, c.WL_KEYBOARD_KEY_STATE_RELEASED);
            if (tiling) try expect(Saved.count == n and Saved.window == surface.map_id and Saved.choice == choice) else try expect(Saved.count == 0);
        }
    }
    surface.app_id = null;
    events.key.?(seat, null, 11, 11, 37, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    events.key.?(seat, null, 12, 12, 37, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(Saved.count == 3 and seat.keys.size == 0);
}

test "a shortcut inhibitor gets every shortcut but System Monitor and its own end" {
    const Fixture = struct {
        var launches: usize = 0;
        var media: usize = 0;
        fn launch(_: ?*anyopaque, _: u32, action: c_int) callconv(.c) bool {
            launches += @intFromBool(action == c.SHORTCUT_MONITOR);
            return true;
        }
        fn mediaKey(_: ?*anyopaque, _: u32) callconv(.c) bool {
            media += 1;
            return true;
        }
        /// Whether the client got the press.
        fn tap(seat: *Seat, action: c_int) bool {
            shortcut = action;
            const events = &c.seat_keyboard_events;
            events.key.?(seat, null, 1, 1, 30, c.WL_KEYBOARD_KEY_STATE_PRESSED);
            defer events.key.?(seat, null, 2, 2, 30, c.WL_KEYBOARD_KEY_STATE_RELEASED);
            return seat.keys.size != 0;
        }
    };
    const seat = try setup();
    defer c.seat_finish(seat);
    var host = Host.table;
    host.launch_shortcut = Fixture.launch;
    host.media_key = Fixture.mediaKey;
    seat.server.*.desktop_input = &host;
    seat.active = true;
    seat.desktop_focus = false;
    seat.server.*.locker = null;
    locks_key = false;
    popup = null;
    menu = false;
    seat.buttons = 0;
    seat.grab.target = null;
    seat.transfer = null;
    seat.selected = &surfaces[0];
    toggle_modes = 0;
    // Without an inhibitor the key that ends one is ordinary.
    host.media_key = null;
    try expect(Fixture.tap(seat, c.SHORTCUT_RESTORE));
    host.media_key = Fixture.mediaKey;
    seat.shortcuts_active = seat;
    for ([_]c_int{ c.SHORTCUT_NONE, c.SHORTCUT_NOOP, c.SHORTCUT_LOCK, c.SHORTCUT_FULLSCREEN, c.SHORTCUT_START, c.SHORTCUT_NEXT, c.SHORTCUT_SCREENSHOT_REGION, c.SHORTCUT_WORKSPACE_NEXT, c.SHORTCUT_SPAWN }) |action|
        try expect(Fixture.tap(seat, action));
    try expect(toggle_modes == 0 and Fixture.media == 0 and Fixture.launches == 0);
    try expect(!Fixture.tap(seat, c.SHORTCUT_RESTORE) and seat.shortcuts_active == null);
    try expect(!Fixture.tap(seat, c.SHORTCUT_FULLSCREEN) and toggle_modes == 1);
    // The user's way out comes before a menu that has the keys.
    menu = true;
    seat.shortcuts_active = seat;
    try expect(!Fixture.tap(seat, c.SHORTCUT_RESTORE) and seat.shortcuts_active == null);
    menu = false;
    seat.shortcuts_active = seat;
    try expect(!Fixture.tap(seat, c.SHORTCUT_MONITOR) and Fixture.launches == 1 and seat.shortcuts_active == null);
}

test "native configured menu and mode shortcuts consume presses and matching releases" {
    const Fixture = struct {
        var calls_count: usize = 0;
        fn action(_: ?*anyopaque, code: c_int) callconv(.c) bool {
            if (code != c.SHORTCUT_START and code != c.SHORTCUT_POWER and code != c.SHORTCUT_LAYOUT_MODE) return false;
            calls_count += 1;
            menu = !menu;
            return true;
        }
    };
    const seat = try setup();
    defer c.seat_finish(seat);
    var host = Host.table;
    host.shell_shortcut = Fixture.action;
    seat.server.*.desktop_input = &host;
    seat.active = true;
    seat.desktop_focus = false;
    seat.server.*.locker = null;
    locks_key = false;
    popup = null;
    menu = false;
    seat.buttons = 0;
    seat.grab.target = null;
    seat.transfer = null;
    Fixture.calls_count = 0;
    toggle_modes = 0;
    const events = &c.seat_keyboard_events;
    shortcut = c.SHORTCUT_NOOP;
    events.key.?(seat, null, 1, 1, 30, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    events.key.?(seat, null, 2, 2, 30, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(seat.keys.size == 0);
    shortcut = c.SHORTCUT_START;
    events.key.?(seat, null, 3, 3, 31, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    try expect(Fixture.calls_count == 1 and menu and seat.keys.size == 0);
    events.key.?(seat, null, 4, 4, 31, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    events.key.?(seat, null, 5, 5, 31, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    try expect(Fixture.calls_count == 2 and !menu and seat.keys.size == 0);
    events.key.?(seat, null, 6, 6, 31, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    seat.selected = &surfaces[0];
    shortcut = c.SHORTCUT_FULLSCREEN;
    events.key.?(seat, null, 7, 7, 32, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    events.key.?(seat, null, 8, 8, 32, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(toggle_modes == 1 and last_fullscreen and seat.keys.size == 0);
    shortcut = c.SHORTCUT_LAYOUT_FLOAT;
    float_toggles = 0;
    events.key.?(seat, null, 9, 9, 33, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    events.key.?(seat, null, 10, 10, 33, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(float_toggles == 1 and seat.keys.size == 0);
    try appChoiceKeys(seat, events);
    shortcut = c.SHORTCUT_LAYOUT_MODE;
    events.key.?(seat, null, 11, 11, 34, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    events.key.?(seat, null, 12, 12, 34, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(Fixture.calls_count == 3 and menu and seat.keys.size == 0);
    menu = false;
    shortcut = c.SHORTCUT_LAYOUT_SWAP_LEFT;
    events.key.?(seat, null, 13, 13, 35, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    events.key.?(seat, null, 14, 14, 35, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(layout_action == c.SHORTCUT_LAYOUT_SWAP_LEFT and seat.keys.size == 0);
    shortcut = c.SHORTCUT_LAYOUT_WORKSPACE;
    events.key.?(seat, null, 15, 15, 36, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    events.key.?(seat, null, 16, 16, 36, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(layout_action == c.SHORTCUT_LAYOUT_WORKSPACE and seat.keys.size == 0);

    shortcut = c.SHORTCUT_MAXIMIZE;
    events.key.?(seat, null, 9, 9, 33, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    events.key.?(seat, null, 10, 10, 33, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(toggle_modes == 2 and !last_fullscreen and seat.keys.size == 0);
    seat.server.*.locker = &seat.server.*.guard;
    locks_key = true;
    events.key.?(seat, null, 11, 11, 33, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    try expect(toggle_modes == 2 and Fixture.calls_count == 3);
    locks_key = false;
}

test "directional and tile shortcuts select visible real windows and consume paired releases" {
    const seat = try setup();
    defer c.seat_finish(seat);
    seat.active = true;
    seat.desktop_focus = false;
    seat.server.*.locker = null;
    seat.server.*.head_count = 1;
    seat.server.*.heads[0].box = .{ .width = 700, .height = 500 };
    locks_key = false;
    popup = null;
    modal = null;
    menu = false;
    seat.buttons = 0;
    seat.grab.target = null;
    seat.transfer = null;
    seat.selected = &surfaces[0];
    tile_action = 0;
    const events = &c.seat_keyboard_events;
    shortcut = c.SHORTCUT_TILE_LEFT;
    events.key.?(seat, null, 1, 1, 32, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    events.key.?(seat, null, 2, 2, 32, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(tile_action == c.SHORTCUT_TILE_LEFT and seat.keys.size == 0);
    shortcut = c.SHORTCUT_FOCUS_RIGHT;
    events.key.?(seat, null, 3, 3, 33, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    events.key.?(seat, null, 4, 4, 33, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(seat.selected == &surfaces[1] and seat.keys.size == 0);
    shortcut = c.SHORTCUT_FOCUS_LEFT;
    events.key.?(seat, null, 5, 5, 34, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    events.key.?(seat, null, 6, 6, 34, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(seat.selected == &surfaces[0]);
    surfaces[1].minimized = true;
    shortcut = c.SHORTCUT_FOCUS_RIGHT;
    events.key.?(seat, null, 7, 7, 35, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    events.key.?(seat, null, 8, 8, 35, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(seat.selected == &surfaces[0] and seat.keys.size == 0);
}

test "native launch shortcut is guarded and restores singleton app without a duplicate" {
    const Fixture = struct {
        var calls_count: usize = 0;
        var last_key: u32 = 0;
        fn launch(_: ?*anyopaque, key: u32, action: c_int) callconv(.c) bool {
            if (action != c.SHORTCUT_SPAWN and action != c.SHORTCUT_MONITOR and action != c.SHORTCUT_CUSTOM_COMMAND) return false;
            calls_count += 1;
            last_key = key;
            return true;
        }
    };
    const seat = try setup();
    defer c.seat_finish(seat);
    var host = Host.table;
    host.launch_shortcut = Fixture.launch;
    seat.server.*.desktop_input = &host;
    seat.active = true;
    seat.desktop_focus = false;
    seat.server.*.locker = null;
    locks_key = false;
    popup = null;
    modal = null;
    menu = false;
    seat.buttons = 0;
    seat.grab.target = null;
    seat.transfer = null;
    Fixture.calls_count = 0;
    const events = &c.seat_keyboard_events;
    shortcut = c.SHORTCUT_SPAWN;
    events.key.?(seat, null, 1, 1, 31, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    events.key.?(seat, null, 2, 2, 31, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(Fixture.calls_count == 1 and Fixture.last_key == 31 and seat.keys.size == 0);
    shortcut = c.SHORTCUT_CUSTOM_COMMAND;
    events.key.?(seat, null, 3, 3, 32, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    events.key.?(seat, null, 4, 4, 32, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(Fixture.calls_count == 2 and Fixture.last_key == 32 and seat.keys.size == 0);
    seat.buttons = 1;
    events.key.?(seat, null, 5, 5, 33, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    events.key.?(seat, null, 6, 6, 33, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(Fixture.calls_count == 2);
    seat.buttons = 0;
    surfaces[0].app_id = @constCast("rediwm-monitor");
    surfaces[0].minimized = true;
    seat.selected = null;
    try expect(c.desktop_activate_app(seat.server, "rediwm-monitor", "rediwm-monitor".len));
    try expect(!surfaces[0].minimized and seat.selected == &surfaces[1]);
    try expect(!c.desktop_activate_app(seat.server, "rediwm", "rediwm".len));
    seat.server.*.locker = &seat.server.*.guard;
    locks_key = true;
    try expect(!c.desktop_activate_app(seat.server, "rediwm-monitor", "rediwm-monitor".len));
    events.key.?(seat, null, 7, 7, 34, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    try expect(Fixture.calls_count == 2);
    locks_key = false;
}

test "private logical move grab retains compositor cursor until release" {
    const seat = try setup();
    defer c.seat_finish(seat);
    seat.active = true;
    seat.inside = true;
    seat.buttons = 0;
    popup = null;
    panel = false;
    under = 0;
    defer under = null;
    menu = false;
    exclusive = null;
    modal = null;
    inside_target = true;
    surfaces[0].xwayland = true;
    seat.grab.target = &surfaces[0];
    seat.grab.edges = 0;
    seat.hover = null;
    server.sync_focus.?(seat);
    try expect(seat.grab.target == &surfaces[0]);
    try expect(seat.hover == null and !seat.panel_hover);
    seat.grab.target = null;
    server.sync_focus.?(seat);
    try expect(seat.hover == &surfaces[0]);
}

test "a window that opens during a move or drag gets the keyboard after it" {
    const seat = try setup();
    defer c.seat_finish(seat);
    seat.active = true;
    seat.inside = true;
    popup = null;
    panel = false;
    menu = false;
    exclusive = null;
    modal = null;
    under = 0;
    defer under = null;
    inside_target = true;
    server.seat = seat;
    seat.keymap = 0;
    defer seat.keymap = -1;
    var transfer: u8 = 0;
    for ([_]bool{ true, false }) |moving| {
        seat.selected = &surfaces[0];
        server.sync_focus.?(seat);
        try expect(seat.focus == &surfaces[0]);
        seat.buttons = 1;
        if (moving) seat.grab.target = &surfaces[0] else seat.transfer = @ptrCast(&transfer);
        const press = seat.press_serial;
        server.pending_focus = surfaces[1].map_id;
        server.map_focus = surfaces[1].map_id;
        server.sync_focus.?(seat);
        try expect(seat.focus == &surfaces[0] and seat.selected == &surfaces[0] and seat.press_serial == press);
        try expect(server.pending_focus == surfaces[1].map_id and (seat.grab.target == &surfaces[0]) == moving);
        seat.grab.target = null;
        seat.transfer = null;
        seat.buttons = 0;
        server.sync_focus.?(seat);
        try expect(seat.focus == &surfaces[1] and server.pending_focus == 0);
        try expect(server.map_focus == 0);
        // Asked for later, the same window does not wait for a grab.
        seat.selected = &surfaces[0];
        server.sync_focus.?(seat);
        seat.buttons = 1;
        if (moving) seat.grab.target = &surfaces[0] else seat.transfer = @ptrCast(&transfer);
        server.pending_focus = surfaces[1].map_id;
        server.sync_focus.?(seat);
        try expect(seat.focus == &surfaces[1] and server.pending_focus == 0);
        seat.grab.target = null;
        seat.transfer = null;
        seat.buttons = 0;
        server.sync_focus.?(seat);
        // A held button alone holds nothing back.
        seat.buttons = 1;
        server.pending_focus = surfaces[0].map_id;
        server.map_focus = surfaces[0].map_id;
        server.sync_focus.?(seat);
        try expect(seat.focus == &surfaces[0]);
        seat.buttons = 0;
    }
}

test "shell IME candidate wins pointer hit over the open panel and retirement restores panel hit" {
    const seat = try setup();
    defer c.seat_finish(seat);
    seat.active = true;
    seat.desktop_focus = true;
    seat.inside = true;
    seat.buttons = 0;
    seat.text.shell_token = 71;
    popup = null;
    menu = true;
    panel = true;
    under = 2;
    surfaces[2].lock_head = null;
    surfaces[2].top = null;
    surfaces[2].ime_role = true;
    surfaces[2].ime_visible = true;
    c.seat_motion(seat, null, 1, 500, 500);
    try expect(seat.hover == &surfaces[2] and !seat.panel_hover);
    surfaces[2].ime_visible = false;
    c.seat_motion(seat, null, 2, 550, 550);
    try expect(seat.hover == null and seat.panel_hover);
    panel = false;
    menu = false;
    under = null;
}

test "native workspace moves owner group, restores per-workspace selection and fences lock" {
    const seat = try setup();
    defer c.seat_finish(seat);
    seat.active = true;
    seat.desktop_focus = false;
    seat.server.*.locker = null;
    locks_key = false;
    menu = false;
    popup = null;
    modal = null;
    seat.buttons = 0;
    seat.grab.target = null;
    seat.transfer = null;
    seat.focus = &surfaces[0];
    seat.selected = &surfaces[1];
    // The second window is a transient child of the owner.
    try expect(surfaces[1].owner == &surfaces[0]);
    try expect(c.desktop_workspace_move(seat.server, 4));
    try expect(seat.server.*.workspace_enabled and seat.server.*.workspace_id == 1);
    try expect(surfaces[0].workspace_id == 4 and seat.selected == null);
    try expect(seat.server.*.workspace_focus[3] == surfaces[1].map_id);
    var state: c.struct_desktop_workspace_state = .{};
    c.desktop_workspace_state(seat.server, &state);
    try expect(state.enabled and state.current == 1 and state.existing & 9 == 9 and state.occupied & 8 != 0);
    try expect(!state.split_mode and !state.split_active);
    seat.server.*.automatic_layout = true;
    seat.server.*.automatic_suspended = 8;
    c.desktop_workspace_state(seat.server, &state);
    try expect(state.split_mode and state.split_active);
    try expect(c.desktop_workspace_select(seat.server, 4));
    try expect(seat.selected == &surfaces[1]);
    c.desktop_workspace_state(seat.server, &state);
    try expect(state.split_mode and !state.split_active);
    seat.server.*.automatic_layout = false;
    seat.server.*.automatic_suspended = 0;
    try expect(c.desktop_workspace_cycle(seat.server, false));
    try expect(seat.server.*.workspace_id == 1 and seat.selected == null);
    try expect(c.desktop_workspace_cycle(seat.server, true));
    try expect(seat.server.*.workspace_id == 4 and seat.selected == &surfaces[1]);
    const old_epoch = seat.selection_generation;
    seat.buttons = 1;
    try expect(!c.desktop_workspace_select(seat.server, 1));
    seat.buttons = 0;
    seat.server.*.locker = &seat.server.*.guard;
    try expect(!c.desktop_workspace_move(seat.server, 2) and !c.desktop_workspace_select(seat.server, 1));
    try expect(seat.selection_generation == old_epoch and seat.server.*.workspace_id == 4);
}

test "private exact-id focus follows workspace and modal policy and refuses active grabs" {
    const seat = try setup();
    defer c.seat_finish(seat);
    seat.active = true;
    seat.desktop_focus = false;
    seat.server.*.locker = null;
    locks_key = false;
    menu = false;
    popup = null;
    modal = null;
    seat.buttons = 0;
    seat.grab.target = null;
    seat.transfer = null;
    seat.focus = &surfaces[0];
    seat.selected = &surfaces[0];
    seat.server.*.workspace_enabled = true;
    seat.server.*.workspace_id = 1;
    surfaces[0].workspace_id = 4;
    surfaces[0].minimized = true;
    surfaces[1].minimized = true;
    try expect(c.seat_focus_window_id(seat, 999999) == -1);
    try expect(c.seat_focus_window_id(seat, surfaces[1].map_id) == 1);
    try expect(seat.server.*.workspace_id == 4 and seat.selected == &surfaces[1]);
    try expect(!surfaces[0].minimized and !surfaces[1].minimized);
    modal = 1;
    try expect(c.seat_focus_window_id(seat, surfaces[0].map_id) == 1);
    try expect(seat.selected == &surfaces[1]);
    seat.buttons = 1;
    try expect(c.seat_focus_window_id(seat, surfaces[0].map_id) == 0);
    seat.buttons = 0;
    seat.server.*.locker = &seat.server.*.guard;
    try expect(c.seat_focus_window_id(seat, surfaces[0].map_id) == 0);
}

test "atomic private click pairs the real seat path and retires a revoked press" {
    const seat = try setup();
    defer c.seat_finish(seat);
    defer revoke_click_on_press = false;
    seat.active = true;
    seat.inside = true;
    seat.desktop_focus = false;
    seat.server.*.locker = null;
    locks_key = false;
    menu = false;
    popup = null;
    modal = null;
    under = null;
    seat.buttons = 0;
    seat.grab.target = null;
    seat.transfer = null;
    var prior = calls.count(.host_button);
    try expect(c.seat_test_click(seat, 100, 0x110));
    try expect(calls.count(.host_button) == prior + 2 and seat.buttons == 0 and !seat.desktop_grab);
    try expect(!c.seat_test_click(seat, 100, 1));
    seat.buttons = 1;
    try expect(!c.seat_test_click(seat, 100, 0x110));
    seat.buttons = 0;
    prior = calls.count(.host_button);
    revoke_click_on_press = true;
    try expect(!c.seat_test_click(seat, 101, 0x110));
    try expect(calls.count(.host_button) == prior + 1 and seat.buttons == 0 and !seat.desktop_grab);
    revoke_click_on_press = false;
    prior = calls.count(.host_button);
    c.seat_button(seat, null, 0, 102, 0x110, c.WL_POINTER_BUTTON_STATE_PRESSED);
    try expect(seat.buttons == 1 and seat.desktop_grab);
    c.seat_cancel_test_button(seat);
    try expect(seat.buttons == 0 and !seat.desktop_grab and seat.press_serial == 0);
    try expect(calls.count(.host_button) == prior + 1); // never activate on a cancelled release
    try expect(c.seat_test_click(seat, 103, 0x110));
}

test "configured numbered workspace keys consume paired presses only after physical guards" {
    const seat = try setup();
    defer c.seat_finish(seat);
    seat.active = true;
    seat.desktop_focus = false;
    seat.server.*.locker = null;
    locks_key = false;
    menu = false;
    popup = null;
    modal = null;
    seat.buttons = 0;
    seat.grab.target = null;
    seat.transfer = null;
    seat.focus = &surfaces[0];
    seat.selected = &surfaces[0];
    const events = &c.seat_keyboard_events;
    shortcut = c.SHORTCUT_WORKSPACE_MOVE_BASE + 2;
    events.key.?(seat, null, 1, 1, 31, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    events.key.?(seat, null, 2, 2, 31, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(surfaces[0].workspace_id == 3 and seat.keys.size == 0 and seat.server.*.workspace_id == 1);
    shortcut = c.SHORTCUT_WORKSPACE_SELECT_BASE + 2;
    events.key.?(seat, null, 3, 3, 32, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    events.key.?(seat, null, 4, 4, 32, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(seat.server.*.workspace_id == 3 and seat.keys.size == 0);
    shortcut = c.SHORTCUT_WORKSPACE_PREV;
    seat.buttons = 1;
    events.key.?(seat, null, 5, 5, 33, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    events.key.?(seat, null, 6, 6, 33, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(seat.server.*.workspace_id == 3);
    seat.buttons = 0;
    events.key.?(seat, null, 7, 7, 34, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    events.key.?(seat, null, 8, 8, 34, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(seat.server.*.workspace_id == 1 and seat.keys.size == 0);
    seat.server.*.locker = &seat.server.*.guard;
    locks_key = true;
    shortcut = c.SHORTCUT_WORKSPACE_NEXT;
    events.key.?(seat, null, 9, 9, 35, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    try expect(seat.server.*.workspace_id == 1);
    locks_key = false;
}

test "live pointer preference refresh is fenced by actual physical seat and pointer grab" {
    const Fixture = struct {
        calls: usize = 0,
        fn refresh(raw: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
        }
    };
    var fixture: Fixture = .{};
    var local_server: Server = .{};
    var local_seat: Seat = .{ .server = &local_server, .active = true };
    local_server.seat = &local_seat;
    popup = null;
    try expect(!c.desktop_pointer_settings_available(&local_server));
    try expect(!c.desktop_refresh_pointer_settings(&local_server));
    local_server.direct_input_owner = &fixture;
    local_server.refresh_pointer_settings = Fixture.refresh;
    try expect(c.desktop_pointer_settings_available(&local_server));
    try expect(c.desktop_refresh_pointer_settings(&local_server));
    try expect(fixture.calls == 1);
    local_seat.buttons = 1;
    try expect(!c.desktop_refresh_pointer_settings(&local_server));
    local_seat.buttons = 0;
    local_seat.grab.target = &surfaces[0];
    try expect(!c.desktop_refresh_pointer_settings(&local_server));
    local_seat.grab.target = null;
    local_server.locker = &local_server.guard;
    try expect(!c.desktop_pointer_settings_available(&local_server));
    try expect(!c.desktop_refresh_pointer_settings(&local_server));
    local_server.locker = null;
    local_seat.active = false;
    try expect(!c.desktop_refresh_pointer_settings(&local_server));
    local_seat.active = true;
    local_server.direct_input_owner = null;
    try expect(!c.desktop_refresh_pointer_settings(&local_server));
    try expect(fixture.calls == 1);
}

test "private resize grab requests real sizes and retires without a button serial" {
    const Helper = struct {
        fn measure(_: [*c]Server, _: bool, _: u64) callconv(.c) bool {
            return true;
        }
    };
    const seat = try setup();
    defer c.seat_finish(seat);
    seat.active = true;
    seat.inside = true;
    seat.buttons = 0;
    popup = null;
    panel = false;
    under = 0;
    defer under = null;
    menu = false;
    exclusive = null;
    modal = null;
    inside_target = true;
    server.move_probe = Helper.measure;
    resize_fixture_bounds = .{ .width = 320, .height = 240 };
    defer resize_fixture_bounds = null;
    surfaces[0].window.limits = .{ .min_width = 320, .min_height = 240, .max_width = 560, .max_height = 360 };
    const benchmark = server.benchmark_grab.?;
    try expect(!benchmark(&server, &surfaces[0], surfaces[0].map_id, 5, 500, 330));
    try expect(benchmark(&server, &surfaces[0], surfaces[0].map_id, 4, 320, 240));
    try expect(seat.grab.target == &surfaces[0] and seat.grab.edges == c.XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM_RIGHT);
    try expect(benchmark(&server, &surfaces[0], surfaces[0].map_id, 5, 500, 330));
    try expect(seat.grab.requested.width == 500 and seat.grab.requested.height == 330);
    try expect(seat.grab.requested.x == 128 and seat.grab.requested.y == 128 and seat.press_serial == 0);
    try expect(!benchmark(&server, &surfaces[0], surfaces[0].map_id, 5, 561, 360));
    try expect(benchmark(&server, null, surfaces[0].map_id, 3, 0, 0));
    try expect(seat.grab.target == null);
}

test "manual restore move consumes valid serial, holds through click slop and distinguishes release and escape" {
    const seat = try setup();
    defer c.seat_finish(seat);
    seat.active = true;
    locks_key = false;
    seat.inside = true;
    popup = null;
    panel = false;
    under = 0;
    defer under = null;
    menu = false;
    exclusive = null;
    modal = null;
    inside_target = true;
    restore_allowed = true;
    defer restore_allowed = false;
    restore_starts = 0;
    restore_updates = 0;
    restore_ends = 0;
    surfaces[0].maximized = true;
    const binding = &slots[8].resource;
    seat.hover = &surfaces[0];
    seat.buttons = 1;
    seat.press_serial = 99;
    seat.x = 10 * 256;
    seat.y = 10 * 256;
    seat.press_x = seat.x;
    seat.press_y = seat.y;
    server.begin_grab.?(&surfaces[0], binding, 98, 0);
    try expect(seat.grab.target == null);
    server.begin_grab.?(&surfaces[0], binding, 99, c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT);
    try expect(seat.grab.target == null);
    const LeaseFixture = struct {
        var cancellations: usize = 0;
        fn cancel(_: ?*anyopaque, _: bool) callconv(.c) void {
            cancellations += 1;
        }
    };
    LeaseFixture.cancellations = 0;
    server.cancel_test_buttons = LeaseFixture.cancel;
    server.begin_grab.?(&surfaces[0], binding, 99, 0);
    try expect(LeaseFixture.cancellations == 0);
    server.cancel_test_buttons = null;
    try expect(seat.grab.target == &surfaces[0] and seat.grab.restore_mode and seat.press_serial == 0);
    c.seat_motion(seat, null, 1, 21 * 256, 10 * 256);
    try expect(restore_starts == 0);
    c.seat_button(seat, null, 2, 2, 272, c.WL_POINTER_BUTTON_STATE_RELEASED);
    try expect(seat.grab.target == null and restore_ends == 0);

    seat.hover = &surfaces[0];
    seat.buttons = 1;
    seat.press_serial = 100;
    seat.press_x = seat.x;
    seat.press_y = seat.y;
    server.begin_grab.?(&surfaces[0], binding, 100, 0);
    c.seat_motion(seat, null, 3, 33 * 256, 10 * 256);
    try expect(restore_starts == 1 and seat.grab.restore_started);
    c.seat_motion(seat, null, 4, 40 * 256, 10 * 256);
    try expect(restore_updates == 1);
    c.seat_button(seat, null, 5, 5, 272, c.WL_POINTER_BUTTON_STATE_RELEASED);
    try expect(restore_ends == 1 and !restore_cancelled and seat.grab.target == null);

    seat.hover = &surfaces[0];
    seat.buttons = 1;
    seat.press_serial = 101;
    seat.press_x = seat.x;
    seat.press_y = seat.y;
    server.begin_grab.?(&surfaces[0], binding, 101, 0);
    c.seat_motion(seat, null, 6, 52 * 256, 10 * 256);
    try expect(restore_starts == 2);
    c.seat_keyboard_events.key.?(seat, null, 7, 7, 1, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    try expect(restore_ends == 2 and restore_cancelled and seat.grab.target == null);
    c.seat_keyboard_events.key.?(seat, null, 8, 8, 1, c.WL_KEYBOARD_KEY_STATE_RELEASED);
}

test "an X11 request needs its window's own held press, and cancels only what it began" {
    const seat = try setup();
    defer c.seat_finish(seat);
    seat.active = true;
    locks_key = false;
    seat.inside = true;
    popup = null;
    panel = false;
    under = 0;
    defer under = null;
    menu = false;
    exclusive = null;
    modal = null;
    inside_target = true;
    const target = &surfaces[0];
    const ask = server.x11_grab.?;
    const Press = struct {
        fn held(on: *c.struct_seat) void {
            on.hover = &surfaces[0];
            on.buttons = 1;
            on.press_serial = 99;
        }
    };
    // No button; one that was used already; one on another window.
    ask(target, 0, false);
    Press.held(seat);
    seat.press_serial = 0;
    ask(target, 0, false);
    Press.held(seat);
    ask(&surfaces[1], 0, false);
    try expect(seat.grab.target == null and seat.press_serial == 99);
    // Behind the lock screen, minimized, or in fullscreen.
    var lock: @typeInfo(@TypeOf(server.locker)).pointer.child = undefined;
    server.locker = &lock;
    ask(target, 0, false);
    server.locker = null;
    inline for (.{ "minimized", "fullscreen" }) |mode| {
        @field(target, mode) = true;
        ask(target, 0, false);
        ask(target, c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT, false);
        @field(target, mode) = false;
    }
    try expect(seat.grab.target == null and seat.press_serial == 99);
    ask(target, 0, false);
    try expect(seat.grab.target == target and seat.grab.x11_asked and seat.press_serial == 0);
    ask(&surfaces[1], 0, true);
    try expect(seat.grab.target == target);
    ask(target, 0, true);
    try expect(seat.grab.target == null and seat.buttons == 1);
    ask(target, 0, false);
    try expect(seat.grab.target == null);
    // The same press by the way of Wayland is not the X11 client's to cancel.
    Press.held(seat);
    server.begin_grab.?(target, &slots[8].resource, 99, 0);
    ask(target, 0, true);
    try expect(seat.grab.target == target);
}

test "only a real moved grab can preview and a matching shown target drops on release" {
    const seat = try setup();
    defer c.seat_finish(seat);
    seat.active = true;
    locks_key = false;
    seat.inside = true;
    popup = null;
    panel = false;
    under = 0;
    defer under = null;
    menu = false;
    exclusive = null;
    modal = null;
    inside_target = true;
    edge_candidate = .{ .kind = 2, .output_id = 19, .box = .{ .width = 320, .height = 480 } };
    defer edge_candidate = .{};
    edge_drops = 0;
    edge_origin = null;
    defer edge_origin = null;
    const binding = &slots[8].resource;
    const Hook = struct {
        fn press(s: *Seat, resource: *c.struct_wl_resource, serial: u32) void {
            s.hover = &surfaces[0];
            s.buttons = 1;
            s.press_serial = serial;
            s.press_x = s.x;
            s.press_y = s.y;
            server.begin_grab.?(&surfaces[0], resource, serial, 0);
        }
        fn release(s: *Seat) void {
            c.seat_button(s, null, 10, 10, 272, c.WL_POINTER_BUTTON_STATE_RELEASED);
        }
        fn measure(_: [*c]Server, _: bool, _: u64) callconv(.c) bool {
            return true;
        }
    };
    var result: c.struct_edge_snap = .{};
    Hook.press(seat, binding, 201);
    try expect(!server.snap_preview_target.?(&server, &result)); // click
    Hook.release(seat);
    try expect(edge_drops == 0);
    Hook.press(seat, binding, 202);
    const initial = seat.grab.initial;
    const press_x = c.wl_fixed_to_double(seat.press_x);
    seam_effective_x = 94;
    defer seam_effective_x = null;
    c.seat_motion(seat, null, 11, 100 * 256, 100 * 256);
    try expect(seat.x == 100 * 256);
    const geometry = surfaces[0].window.geometry;
    try expect(surfaces[0].tree.*.node.x == initial.x + @as(i32, @intFromFloat(@round(94 - press_x))) - geometry.x);
    seam_effective_x = null;
    try expect(server.snap_preview_target.?(&server, &result));
    server.snap_preview = result;
    const prior = calls.count(.repaint);
    c.seat_motion(seat, null, 12, seat.x, seat.y);
    try expect(calls.count(.repaint) == prior);
    Hook.release(seat);
    try expect(edge_drops == 1 and seat.grab.target == null and !server.snap_preview_target.?(&server, &result));
    try expect(edge_origin != null and std.meta.eql(edge_origin.?, initial));
    server.snap_preview = .{};

    Hook.press(seat, binding, 203);
    c.seat_motion(seat, null, 13, 101 * 256, 100 * 256);
    try expect(server.snap_preview_target.?(&server, &result));
    server.snap_preview = result;
    edge_candidate.kind = 3; // monitor/config changed since visible target
    Hook.release(seat);
    try expect(edge_drops == 1 and seat.grab.target == null);
    server.snap_preview = .{};

    Hook.press(seat, binding, 204);
    c.seat_motion(seat, null, 14, 103 * 256, 100 * 256);
    try expect(server.snap_preview_target.?(&server, &result));
    server.snap_preview = result;
    c.seat_keyboard_events.key.?(seat, null, 15, 15, 1, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    try expect(edge_drops == 1 and seat.grab.target == null and !server.snap_preview_target.?(&server, &result));
    c.seat_keyboard_events.key.?(seat, null, 16, 16, 1, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    server.snap_preview = .{};
    seat.buttons = 0;
    server.move_probe = Hook.measure;
    resize_fixture_bounds = .{ .width = 320, .height = 240 };
    defer resize_fixture_bounds = null;
    try expect(server.benchmark_grab.?(&server, &surfaces[0], surfaces[0].map_id, 1, 64, 64));
    try expect(!server.snap_preview_target.?(&server, &result));
    try expect(server.benchmark_grab.?(&server, null, surfaces[0].map_id, 3, 0, 0));
    try expect(edge_drops == 1);

    Hook.press(seat, binding, 205);
    c.seat_motion(seat, null, 17, 120 * 256, 100 * 256);
    try expect(server.snap_preview_target.?(&server, &result));
    server.forget_grab.?(seat, &surfaces[0]);
    try expect(seat.grab.target == null and !server.snap_preview_target.?(&server, &result));

    Hook.press(seat, binding, 206);
    c.seat_motion(seat, null, 18, 130 * 256, 100 * 256);
    try expect(server.snap_preview_target.?(&server, &result));
    server.snap_preview = result;
    c.seat_leave(seat, null, 0, null);
    try expect(edge_drops == 1 and seat.grab.target == null and !seat.inside and !server.snap_preview_target.?(&server, &result));
}

test "one window menu retains XDG focus, genuine pointer authority, output and action lease" {
    const Fixture = struct {
        var id: u64 = 0;
        var head: u32 = 0;
        var shown: c.struct_desktop_window_menu_geometry = .{};
        var x: i32 = 0;
        var y: i32 = 0;
        fn show(_: ?*anyopaque, map: u64, px: i32, py: i32, raw: [*c]const c.struct_desktop_window_menu_geometry) callconv(.c) bool {
            id = map;
            shown = raw.*;
            head = shown.head;
            x = px;
            y = py;
            menu = true;
            panel = true;
            return true;
        }
        fn active(_: ?*anyopaque, output: [*c]u32) callconv(.c) u64 {
            output.* = head;
            return id;
        }
        fn dismiss(_: ?*anyopaque) callconv(.c) void {
            id = 0;
            menu = false;
            panel = false;
        }
    };
    const seat = try setup();
    defer c.seat_finish(seat);
    var host = Host.table;
    host.show_window_menu = Fixture.show;
    host.xdg_window_menu = Fixture.active;
    host.dismiss_xdg_window_menu = Fixture.dismiss;
    server.desktop_input = &host;
    seat.active = true;
    seat.inside = true;
    seat.keymap = 0;
    seat.selected = &surfaces[0];
    seat.focus = &surfaces[0];
    seat.hover = &surfaces[0];
    seat.buttons = 1;
    seat.press_serial = 42;
    seat.menu_press_serial = 42;
    server.head_count = 2;
    server.heads[0].box = .{ .width = 800, .height = 600 };
    server.heads[1].box = .{ .x = -500, .width = 500, .height = 600 };
    server.heads[1].usable = .{ .x = -500, .y = 20, .width = 500, .height = 580 };
    server.heads[1].index = 1;
    server.heads[1].global = @ptrCast(&opaque_slot);
    surfaces[0].phase = c.ACKED;
    trees[0].node.x = -300;
    surfaces[0].visual.box = .{ .x = -300, .width = 300, .height = 350 };
    popup = null;
    modal = null;
    exclusive = null;
    menu = false;
    panel = false;
    under = 0;
    inside_target = true;
    shortcut = c.SHORTCUT_NONE;
    locks_key = false;
    serial_ok = true;
    Fixture.id = 0;
    toggle_modes = 0;
    const client = slots[8].resource.client;
    const binding = &slots[8].resource;
    const request = server.show_window_menu.?;
    request(&surfaces[0], client, binding, 41, 20, 20);
    request(&surfaces[0], client, &slots[9].resource, 42, 20, 20);
    request(&surfaces[0], client, binding, 42, 9999, 20);
    serial_ok = false;
    request(&surfaces[0], client, binding, 42, 20, 20);
    serial_ok = true;
    seat.menu_press_serial = 0;
    request(&surfaces[0], client, binding, 42, 20, 20);
    try expect(Fixture.id == 0 and seat.xdg_menu_target == 0);
    seat.menu_press_serial = 42;
    request(&surfaces[0], client, binding, 42, 20, 20);
    try expect(Fixture.id == surfaces[0].map_id and Fixture.head == 1 and Fixture.shown.y == 20 and Fixture.x == 220 and Fixture.y == 20);
    try expect(seat.xdg_menu_opener_grab and seat.press_serial == 0 and seat.focus == &surfaces[0] and seat.hover == null);
    c.seat_button(seat, null, 0, 1, 273, c.WL_POINTER_BUTTON_STATE_RELEASED);
    try expect(Fixture.id != 0 and !seat.xdg_menu_opener_grab and seat.buttons == 0 and seat.focus == &surfaces[0]);
    c.seat_keyboard_events.key.?(seat, null, 0, 2, 108, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    c.seat_keyboard_events.key.?(seat, null, 0, 3, 108, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(seat.keys.size == 0 and seat.focus == &surfaces[0]);
    var state: c.struct_desktop_window_state = .{};
    try expect(c.desktop_window_state(&server, Fixture.id, &state));
    // Model dismisses itself before its synchronous action.
    const id = Fixture.id;
    Fixture.dismiss(null);
    // Neither another window's ID nor a menu without its lease acts.
    c.desktop_window_action(&server, id + 1, c.WINDOW_FORCE_CLOSE);
    try expect(force_closes == 0 and top_toggles == 0);
    c.desktop_window_action(&server, id, c.WINDOW_TOGGLE_ALWAYS_ON_TOP);
    try expect(top_toggles == 1 and seat.xdg_menu_target == 0);
    server.sync_focus.?(seat);
    request(&surfaces[0], client, binding, 42, 20, 20);
    try expect(Fixture.id == 0);
    seat.observed |= c.WL_SEAT_CAPABILITY_POINTER;
    device(0, 0);
    c.seat_button(seat, null, 0, 4, 273, c.WL_POINTER_BUTTON_STATE_PRESSED);
    const open_press = seat.press_serial;
    c.seat_button(seat, null, 0, 5, 273, c.WL_POINTER_BUTTON_STATE_RELEASED);
    try expect(open_press != 0 and seat.menu_release_target == surfaces[0].map_id and seat.menu_release_press_serial == open_press);
    request(&surfaces[0], client, binding, seat.menu_release_serial, 20, 20);
    try expect(Fixture.id != 0 and seat.menu_release_serial == 0);
    // Retire on exclusive-zone/work-area changes even with no layout epoch.
    const revision = server.capture_layout_revision;
    server.heads[1].usable.y = 21;
    server.heads[1].usable.height = 579;
    try expect(server.capture_layout_revision == revision and !c.desktop_window_state(&server, Fixture.id, &state));
    server.sync_focus.?(seat);
    try expect(Fixture.id == 0);
    seat.menu_release_target = surfaces[0].map_id;
    seat.menu_release_serial = 56;
    request(&surfaces[0], client, binding, 56, 20, 20);
    try expect(Fixture.id != 0);
    server.capture_layout_revision += 1;
    try expect(!c.desktop_window_state(&server, Fixture.id, &state));
    server.sync_focus.?(seat);
    try expect(Fixture.id == 0);
    seat.menu_release_target = surfaces[0].map_id;
    seat.menu_release_serial = 57;
    request(&surfaces[0], client, binding, 57, 20, 20);
    try expect(c.desktop_window_state(&server, Fixture.id, &state) and state.always_on_top);
    Fixture.dismiss(null);
    c.desktop_window_action(&server, id, c.WINDOW_FORCE_CLOSE);
    try expect(force_closes == 1);
    seat.menu_release_target = surfaces[0].map_id;
    seat.menu_release_serial = 58;
    request(&surfaces[0], client, binding, 58, 20, 20);
    try expect(Fixture.id != 0 and !c.seat_touch_focus(seat, &surfaces[0]) and Fixture.id == 0);
    seat.menu_release_target = surfaces[0].map_id;
    seat.menu_release_serial = 59;
    request(&surfaces[0], client, binding, 59, 20, 20);
    try expect(Fixture.id != 0);
    surfaces[0].map_id = 99;
    server.sync_focus.?(seat);
    try expect(Fixture.id == 0);
    seat.menu_release_target = surfaces[0].map_id;
    seat.menu_release_serial = 60;
    server.locker = &server.guard;
    request(&surfaces[0], client, binding, 60, 20, 20);
    try expect(Fixture.id == 0);
    server.locker = null;
    seat.keymap = -1;
}

extern fn switcher_time(ms: i64, reduced: bool) void;
extern fn switcher_sample(context: ?*anyopaque, selected: u32, opening: bool, moving: [*c]bool) i32;
var drawn_offset: i32 = 0;
var switcher_draw_count: usize = 0;
fn switcherNavigation(_: ?*anyopaque, code: u32) callconv(.c) c_int {
    return switch (code) {
        1 => c.SWITCHER_DISMISS,
        28, 96 => c.SWITCHER_ACCEPT,
        30 => c.SWITCHER_LEFT,
        31 => c.SWITCHER_RIGHT,
        41 => c.SWITCHER_ABOVE,
        108 => c.SWITCHER_DOWN,
        else => c.SWITCHER_STAY,
    };
}
var switcher_hide_count: usize = 0;
var switcher_box: c.struct_rediwm_snap = .{};
var switcher_selection: usize = 0;
var hub_id: u64 = 0;
var hub_count: u32 = 0;
var hub_highlight: f32 = 0;
var switcher_rows: [128]u64 = @splat(0);
export fn desktop_switcher_draw(_: *Server, box: c.struct_rediwm_snap, rows: [*c]const c.struct_desktop_window, count: usize, _: usize, selected: usize) bool {
    switcher_draw_count += 1;
    drawn_offset = rows[0].switcher_offset;
    switcher_box = box;
    switcher_selection = selected;
    for (rows[0..count]) |row| if (row.sector != null and row.sector.*.hub) {
        hub_id = row.id;
        hub_count = row.sector.*.members;
        hub_highlight = row.sector.*.intensity;
    };
    for (rows[0..count], 0..) |row, i| switcher_rows[i] = row.id;
    return true;
}
export fn desktop_switcher_hide(_: *Server) void {
    switcher_hide_count += 1;
}
export fn desktop_switcher_label_changed(_: *Server) void {}

test "native visual switcher freezes MRU, pairs keys and accepts only opener modifier release" {
    const Fixture = struct {
        var mods: u32 = 0;
        var audio_calls: usize = 0;
        var media_calls: usize = 0;
        var monitor_calls: usize = 0;
        fn audio(_: ?*anyopaque, code: u32) callconv(.c) bool {
            if (code != 113) return false;
            audio_calls += 1;
            return true;
        }
        fn media(_: ?*anyopaque, code: u32) callconv(.c) bool {
            if (code != 164) return false;
            media_calls += 1;
            return true;
        }
        fn launch(_: ?*anyopaque, _: u32, action: c_int) callconv(.c) bool {
            if (action != c.SHORTCUT_MONITOR) return false;
            monitor_calls += 1;
            return true;
        }
        fn modifiers(_: ?*anyopaque, depressed: u32, _: u32, _: u32, _: u32) callconv(.c) void {
            mods = depressed;
        }
        fn held(_: ?*anyopaque) callconv(.c) u32 {
            return mods;
        }
        fn paint(_: ?*anyopaque, _: [*c]const c.struct_desktop_window, _: usize, _: usize, _: usize, _: i32, _: i32, _: [*c]u32) callconv(.c) bool {
            return true;
        }
    };
    const seat = try setup();
    defer c.seat_finish(seat);
    var host = Host.table;
    host.modifiers = Fixture.modifiers;
    host.switcher_modifiers = Fixture.held;
    host.switcher_navigation = switcherNavigation;
    const Ring = struct {
        var clock: i64 = 100;
        fn style(_: ?*anyopaque, now: [*c]i64, base: [*c]f32, accent: [*c]f32, bg: [*c]bool) callconv(.c) bool {
            now[0] = clock;
            base[0..4].* = @splat(0);
            accent[0..4].* = @splat(1);
            bg[0] = true;
            return true;
        }
        fn ready(_: [*c]Server, _: ?*c.pixman_image_t) callconv(.c) bool {
            return true;
        }
    };
    host.switcher_circle = Ring.style;
    host.switcher_sample = switcher_sample;
    switcher_time(100, false);
    defer switcher_time(0, false);
    host.switcher_paint = Fixture.paint;
    host.audio_key = Fixture.audio;
    host.media_key = Fixture.media;
    host.launch_shortcut = Fixture.launch;
    server.desktop_input = &host;
    seat.active = true;
    seat.inside = true;
    seat.keymap = std.c.dup(0);
    try expect(seat.keymap >= 0);
    seat.selected = &surfaces[0];
    seat.focus = &surfaces[0];
    seat.hover = &surfaces[0];
    server.head_count = 2;
    server.heads[0].box = .{ .width = 1280, .height = 800 };
    server.heads[1].mode.scale = c.SCALE_UNIT;
    server.heads[0].global = @ptrCast(&opaque_slot);
    server.heads[1].box = .{ .x = -1100, .width = 1100, .height = 800 };
    server.heads[1].usable = .{ .x = -1100, .y = 20, .width = 1100, .height = 780 };
    server.heads[1].index = 1;
    server.heads[1].global = @ptrCast(&opaque_slot);
    seat.x = c.wl_fixed_from_int(-700);
    seat.y = c.wl_fixed_from_int(500);
    surfaces[1].owner = null;
    surfaces[2].lock_head = null;
    surfaces[2].minimized = true;
    surfaces[5].map_id = 0;
    surfaces[0].focus_order = 10;
    surfaces[1].focus_order = 4;
    surfaces[2].focus_order = 8;
    popup = null;
    modal = null;
    exclusive = null;
    menu = false;
    panel = false;
    under = 0;
    inside_target = true;
    locks_key = false;
    switcher_draw_count = 0;
    switcher_hide_count = 0;
    Fixture.mods = 0;
    Fixture.audio_calls = 0;
    Fixture.media_calls = 0;
    Fixture.monitor_calls = 0;
    const events = &c.seat_keyboard_events;
    shortcut = c.SHORTCUT_NONE;
    events.key.?(seat, null, 1, 1, 56, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    try expect(seat.keys.size == @sizeOf(u32));
    events.modifiers.?(seat, null, 2, c.SWITCHER_ALT | c.SWITCHER_CTRL, 0, 0, 0);
    shortcut = c.SHORTCUT_NEXT;
    events.key.?(seat, null, 3, 3, 15, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    // Pixman must retain the ordinary linear viewport even when circular is requested.
    try expect(seat.switcher.circle == null);
    try expect(seat.switcher.count == 3 and seat.switcher.head == 1);
    try std.testing.expectEqual(@as(u64, 1), switcher_rows[0]);
    try std.testing.expectEqual(@as(u64, 3), switcher_rows[1]);
    try std.testing.expectEqual(@as(u64, 2), switcher_rows[2]);
    try expect(switcher_box.x < 0 and switcher_selection == 1 and seat.focus == &surfaces[0]);
    shortcut = c.SHORTCUT_NONE;
    for ([_]u32{ 113, 164 }) |code| {
        events.key.?(seat, null, 3, 3, code, c.WL_KEYBOARD_KEY_STATE_PRESSED);
        events.key.?(seat, null, 3, 3, code, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    }
    try expect(Fixture.audio_calls == 1 and Fixture.media_calls == 1 and seat.switcher.count == 3 and switcher_selection == 1);
    events.key.?(seat, null, 4, 4, 15, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    events.modifiers.?(seat, null, 5, c.SWITCHER_ALT, 0, 0, 0);
    try expect(seat.switcher.count == 3 and seat.selected == &surfaces[0]);
    shortcut = c.SHORTCUT_PREVIOUS;
    events.key.?(seat, null, 6, 6, 15, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    try expect(switcher_selection == 0);
    events.key.?(seat, null, 7, 7, 15, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    shortcut = c.SHORTCUT_NEXT;
    events.key.?(seat, null, 8, 8, 15, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    shortcut = c.SHORTCUT_NONE;
    events.key.?(seat, null, 9, 9, 56, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    events.modifiers.?(seat, null, 10, 0, 0, 0, 0);
    try expect(seat.switcher.count == 0 and seat.selected == &surfaces[2] and seat.focus == &surfaces[2] and !surfaces[2].minimized);
    events.key.?(seat, null, 11, 11, 15, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(seat.keys.size == 0);
    for (seat.switcher_keys) |word| try expect(word == 0);
    try expect(switcher_draw_count == 3 and switcher_hide_count == 1);

    // Escape and a retired work area keep the current client selected.
    events.modifiers.?(seat, null, 12, c.SWITCHER_ALT, 0, 0, 0);
    shortcut = c.SHORTCUT_NEXT;
    events.key.?(seat, null, 13, 13, 15, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    events.key.?(seat, null, 14, 14, 15, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    shortcut = c.SHORTCUT_NONE;
    // Remapped arrows change only the frozen choice. The physical
    // Left position is now inert and every release stays with the shell.
    const before_nav = switcher_selection;
    const start_x: i32 = @intCast(before_nav * 244);
    const previous_x: i32 = @intCast(((before_nav + 2) % 3) * 244);
    try expect(drawn_offset == start_x and server.switcher_tick == null);
    var middle: i32 = 0;
    for ([_]u32{ 105, 30, 31 }) |code| {
        events.key.?(seat, null, 15, 15, code, c.WL_KEYBOARD_KEY_STATE_PRESSED);
        try expect(switcher_selection == (if (code == 30) (before_nav + 2) % 3 else before_nav));
        try expect(seat.focus == &surfaces[2] and seat.keys.size == 0);
        if (code == 30) {
            try expect(drawn_offset == start_x and server.switcher_tick != null);
            const draws = switcher_draw_count;
            try expect(!server.switcher_tick.?(seat) and switcher_draw_count == draws);
            switcher_time(150, false);
            try expect(server.switcher_tick.?(seat));
            middle = drawn_offset;
            try expect(middle > @min(previous_x, start_x) and middle < @max(previous_x, start_x) and seat.switcher.offset == middle);
        } else if (code == 31) {
            try expect(drawn_offset == middle and server.switcher_tick != null);
            switcher_time(2150, false);
            try expect(server.switcher_tick.?(seat));
            try expect(drawn_offset == start_x and server.switcher_tick == null);
            switcher_time(2150, true);
        }
        events.key.?(seat, null, 15, 15, code, c.WL_KEYBOARD_KEY_STATE_RELEASED);
        for (seat.switcher_keys) |word| try expect(word == 0);
    }
    events.key.?(seat, null, 15, 15, 30, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    events.key.?(seat, null, 15, 15, 30, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(drawn_offset == previous_x and server.switcher_tick == null);
    switcher_time(2200, false);
    events.key.?(seat, null, 15, 15, 31, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    events.key.?(seat, null, 15, 15, 31, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(server.switcher_tick != null);
    events.key.?(seat, null, 15, 15, 1, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    try expect(server.switcher_tick == null);
    events.key.?(seat, null, 16, 16, 1, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(seat.switcher.count == 0 and seat.selected == &surfaces[2]);
    shortcut = c.SHORTCUT_NEXT;
    events.key.?(seat, null, 17, 17, 15, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    try expect(seat.switcher.count == 3);
    server.heads[1].usable.y += 1;
    server.heads[1].usable.height -= 1;
    server.sync_focus.?(seat);
    try expect(seat.switcher.count == 0 and seat.selected == &surfaces[2]);
    events.key.?(seat, null, 18, 18, 15, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    shortcut = c.SHORTCUT_NONE;
    events.modifiers.?(seat, null, 19, 0, 0, 0, 0);
    try expect(seat.keys.size == 0);

    // Pointer dismissal consumes the complete pair, even over another client.
    events.modifiers.?(seat, null, 20, c.SWITCHER_ALT, 0, 0, 0);
    shortcut = c.SHORTCUT_NEXT;
    events.key.?(seat, null, 21, 21, 15, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    events.key.?(seat, null, 22, 22, 15, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    under = 1;
    seat.x = c.wl_fixed_from_int(switcher_box.x);
    seat.y = c.wl_fixed_from_int(switcher_box.y);
    c.seat_button(seat, null, 23, 23, 272, c.WL_POINTER_BUTTON_STATE_PRESSED);
    try expect(seat.switcher.count == 0 and seat.switcher_pointer_grab and seat.hover == null and seat.selected == &surfaces[2]);
    c.seat_button(seat, null, 24, 24, 272, c.WL_POINTER_BUTTON_STATE_RELEASED);
    try expect(!seat.switcher_pointer_grab and seat.buttons == 0 and seat.press_serial == 0 and seat.selected == &surfaces[2]);

    // Click the actual painted card, not the client behind it. Both edges
    // stay shell-owned, including the activation's synchronous repick.
    for ([_]usize{ 0, 2 }) |target| {
        shortcut = c.SHORTCUT_NEXT;
        events.key.?(seat, null, 25, 25, 15, c.WL_KEYBOARD_KEY_STATE_PRESSED);
        events.key.?(seat, null, 26, 26, 15, c.WL_KEYBOARD_KEY_STATE_RELEASED);
        try expect(seat.switcher.count == 3);
        const row = std.mem.indexOfScalar(u64, switcher_rows[0..3], surfaces[target].map_id) orelse return error.MissingPaintedCard;
        const left = @divTrunc(switcher_box.width - 224, 2) + (@as(i32, @intCast(row)) - @as(i32, @intCast(switcher_selection))) * 244;
        const sample = @max(16, left) + 20;
        try expect(sample < left + 224 and sample < switcher_box.width - 16);
        seat.x = c.wl_fixed_from_int(switcher_box.x + sample);
        seat.y = c.wl_fixed_from_int(switcher_box.y + 28 + 20);
        c.seat_button(seat, null, 23, 23, 272, c.WL_POINTER_BUTTON_STATE_PRESSED);
        try expect(seat.switcher.count == 0 and seat.switcher_pointer_grab and seat.hover == null and seat.selected == &surfaces[target] and seat.press_serial == 0);
        c.seat_button(seat, null, 24, 24, 272, c.WL_POINTER_BUTTON_STATE_RELEASED);
        try expect(!seat.switcher_pointer_grab and seat.buttons == 0 and seat.press_serial == 0 and seat.selected == &surfaces[target]);
    }

    // A remapped member must never inherit another map's captured selection.
    events.key.?(seat, null, 25, 25, 15, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    events.key.?(seat, null, 26, 26, 15, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(seat.switcher.count == 3);
    surfaces[1].map_id = 99;
    server.sync_focus.?(seat);
    try expect(seat.switcher.count == 0 and seat.selected == &surfaces[2]);

    // System Monitor remains the session escape hatch and consumes its pair.
    events.key.?(seat, null, 27, 27, 15, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    events.key.?(seat, null, 28, 28, 15, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(seat.switcher.count == 3);
    shortcut = c.SHORTCUT_MONITOR;
    events.key.?(seat, null, 29, 29, 88, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    events.key.?(seat, null, 30, 30, 88, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(Fixture.monitor_calls == 1 and seat.switcher.count == 0 and seat.selected == &surfaces[2]);

    // A direct child touch sequence blocks both switcher and direct cycle.
    // The real touch fixture separately verifies last-up/cancel retirement.
    direct_touch_active = true;
    shortcut = c.SHORTCUT_NEXT;
    events.key.?(seat, null, 31, 31, 15, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    events.key.?(seat, null, 32, 32, 15, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(seat.switcher.count == 0 and seat.selected == &surfaces[2] and seat.keys.size == 0);
    direct_touch_active = false;

    // Changing work-area geometry before dispatch invalidates the lease.
    // Dedicated controls still run; the old switcher owns their releases.
    for ([_]u32{ 113, 164, 88, 30 }) |code| {
        shortcut = c.SHORTCUT_NEXT;
        events.key.?(seat, null, 33, 33, 15, c.WL_KEYBOARD_KEY_STATE_PRESSED);
        events.key.?(seat, null, 34, 34, 15, c.WL_KEYBOARD_KEY_STATE_RELEASED);
        try expect(seat.switcher.count == 3);
        server.heads[1].usable.y += 1;
        server.heads[1].usable.height -= 1;
        shortcut = if (code == 88) c.SHORTCUT_MONITOR else c.SHORTCUT_NONE;
        events.key.?(seat, null, 35, 35, code, c.WL_KEYBOARD_KEY_STATE_PRESSED);
        events.key.?(seat, null, 36, 36, code, c.WL_KEYBOARD_KEY_STATE_RELEASED);
        try expect(seat.switcher.count == 0 and seat.selected == &surfaces[2] and seat.keys.size == 0);
        for (seat.switcher_keys) |word| try expect(word == 0);
    }
    try expect(Fixture.audio_calls == 2 and Fixture.media_calls == 2 and Fixture.monitor_calls == 2);

    // A replacement keymap retires the old modifier lease but retains the
    // consumed physical Tab until its matching release.
    shortcut = c.SHORTCUT_NEXT;
    events.key.?(seat, null, 37, 37, 15, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    try expect(seat.switcher.count == 3);
    const replacement = std.c.dup(0);
    try expect(replacement >= 0 and replacement != seat.keymap);
    events.keymap.?(seat, null, c.WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1, replacement, 0);
    try expect(seat.switcher.count == 0 and seat.selected == &surfaces[2] and seat.switcher_keys[0] != 0);
    events.modifiers.?(seat, null, 38, 0, 0, 0, 0);
    try expect(seat.selected == &surfaces[2]);
    events.key.?(seat, null, 39, 39, 15, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(seat.keys.size == 0 and seat.switcher_keys[0] == 0);
    events.modifiers.?(seat, null, 40, c.SWITCHER_ALT, 0, 0, 0);

    // Start a new MRU gesture, group two windows and pick from the
    // exact negative-origin snapshot, without resampling the input clock.
    const old0 = surfaces[0].app_id;
    constrained = false;
    const old2 = surfaces[2].app_id;
    surfaces[0].app_id = @constCast("editor");
    surfaces[2].app_id = @constCast("editor");
    surfaces[2].focus_order = 100;
    surfaces[0].focus_order = 90;
    surfaces[1].focus_order = 80;
    server.graphics = @ptrCast(&opaque_slot);
    // Present through a test sink. A rejected row cannot replace the last
    // complete hit snapshot or reopen on a later Tab, and a staged one takes
    // no pointer before its frame is published.
    const Row = struct {
        var now: i64 = 100;
        var reject = false;
        var snapshot: c.struct_native_card_row = .{};
        fn style(_: ?*anyopaque, time: [*c]i64, _: [*c]f32, _: [*c]f32, accent: [*c]f32, _: [*c]f32) callconv(.c) bool {
            time[0] = now;
            accent[0..4].* = @splat(1);
            return true;
        }
        fn present(_: [*c]Server, row: [*c]const c.struct_native_card_row) callconv(.c) bool {
            if (reject) return false;
            snapshot = row.*;
            return true;
        }
    };
    host.switcher_flow = Row.style;
    server.switcher_row = Row.present;
    seat.inside = true;
    seat.x = c.wl_fixed_from_int(-550);
    seat.y = c.wl_fixed_from_int(400);
    shortcut = c.SHORTCUT_NEXT;
    events.key.?(seat, null, 40, 40, 15, 1);
    events.key.?(seat, null, 40, 40, 15, 0);
    try expect(seat.switcher.flow != null and Row.snapshot.selected == 1);
    Row.now += 2000;
    if (server.switcher_tick) |tick| try expect(tick(seat));
    try expect(Row.snapshot.used == 3 and Row.snapshot.order[2] == 1 and Row.snapshot.ids[1] == surfaces[0].map_id);
    Row.reject = true;
    events.key.?(seat, null, 40, 40, 15, 1);
    events.key.?(seat, null, 40, 40, 15, 0);
    try expect(seat.switcher.flow == null and switcher_selection == 2 and seat.switcher.count == 3);
    shortcut = c.SHORTCUT_NONE;
    events.key.?(seat, null, 40, 40, 1, 1);
    events.key.?(seat, null, 40, 40, 1, 0);
    Row.reject = false;
    shortcut = c.SHORTCUT_NEXT;
    events.key.?(seat, null, 40, 40, 15, 1);
    events.key.?(seat, null, 40, 40, 15, 0);
    Row.now += 2000;
    if (server.switcher_tick) |tick| try expect(tick(seat));
    const original = Row.snapshot.cards[1];
    seat.x = c.wl_fixed_from_double((original.left + original.right) / 2);
    seat.y = c.wl_fixed_from_double((original.left_top + original.left_bottom) / 2);
    c.seat_button(seat, null, 40, 40, 272, 1);
    try expect(seat.switcher.flow == null and seat.switcher.count == 0 and seat.selected == &surfaces[2]);
    try expect(server.switcher_frame == null and server.switcher_refresh == null and server.switcher_lost == null);
    c.seat_button(seat, null, 40, 40, 272, 0);

    // The same place takes its window once the frame is out. A later frame
    // that is only staged leaves the published places alone.
    surfaces[2].focus_order = 100;
    surfaces[0].focus_order = 90;
    surfaces[1].focus_order = 80;
    seat.x = c.wl_fixed_from_int(-550);
    seat.y = c.wl_fixed_from_int(400);
    events.key.?(seat, null, 40, 40, 15, 1);
    events.key.?(seat, null, 40, 40, 15, 0);
    Row.now += 2000;
    if (server.switcher_tick) |tick| try expect(tick(seat));
    const rowFrame = server.switcher_frame.?;
    const row_head = seat.switcher.head;
    rowFrame(seat, c.ROW_DRAWN, 0);
    rowFrame(seat, c.ROW_SUBMITTED, row_head);
    rowFrame(seat, c.ROW_SHOWN, row_head);
    try expect(std.meta.eql(original, Row.snapshot.cards[1]));
    events.key.?(seat, null, 40, 40, 15, 1);
    events.key.?(seat, null, 40, 40, 15, 0);
    Row.now += 2000;
    if (server.switcher_tick) |tick| try expect(tick(seat));
    try expect(!std.meta.eql(original, Row.snapshot.cards[1]));
    // Drawn but not submitted while the earlier frame flips, then submitted
    // but not flipped, except on another display: still the row on show.
    rowFrame(seat, c.ROW_DRAWN, 0);
    rowFrame(seat, c.ROW_SHOWN, row_head);
    rowFrame(seat, c.ROW_SUBMITTED, row_head);
    rowFrame(seat, c.ROW_SHOWN, 1 - row_head);
    seat.x = c.wl_fixed_from_double((original.left + original.right) / 2);
    seat.y = c.wl_fixed_from_double((original.left_top + original.left_bottom) / 2);
    c.seat_button(seat, null, 40, 40, 272, 1);
    try expect(seat.switcher.flow == null and seat.switcher.count == 0 and seat.switcher_pointer_grab and seat.selected == &surfaces[0]);
    c.seat_button(seat, null, 40, 40, 272, 0);
    try expect(!seat.switcher_pointer_grab and seat.keys.size == 0);
    host.switcher_flow = null;
    server.switcher_row = null;
    try expect(c.seat_focus_window_id(seat, surfaces[2].map_id) == 1);
    c.seat_motion(seat, null, 40, c.wl_fixed_from_int(-550), c.wl_fixed_from_int(400));
    surfaces[2].focus_order = 100;
    surfaces[0].focus_order = 90;
    surfaces[1].focus_order = 80;
    server.polar_ready = Ring.ready;
    seat.inside = true;
    seat.x = c.wl_fixed_from_int(-550);
    seat.y = c.wl_fixed_from_int(400);
    shortcut = c.SHORTCUT_NEXT;
    events.key.?(seat, null, 40, 40, 15, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    events.key.?(seat, null, 40, 40, 15, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(seat.switcher.circle != null and switcher_selection == 2 and switcher_box.x < 0);
    shortcut = c.SHORTCUT_NONE;
    events.key.?(seat, null, 40, 40, 30, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    events.key.?(seat, null, 40, 40, 30, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(switcher_selection == 2);
    shortcut = c.SHORTCUT_NEXT;
    events.key.?(seat, null, 40, 40, 15, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    events.key.?(seat, null, 40, 40, 15, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(switcher_selection == 0);
    shortcut = c.SHORTCUT_NONE;
    for ([_]u32{ 41, 108 }, 0..) |key, i| {
        events.key.?(seat, null, 40, 40, key, c.WL_KEYBOARD_KEY_STATE_PRESSED);
        events.key.?(seat, null, 40, 40, key, c.WL_KEYBOARD_KEY_STATE_RELEASED);
        try expect(switcher_selection == 1 - i);
    }
    shortcut = c.SHORTCUT_NEXT;
    events.key.?(seat, null, 40, 40, 15, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    events.key.?(seat, null, 40, 40, 15, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(switcher_selection == 2);
    Ring.clock = 3000;
    if (server.switcher_tick) |tick| try expect(tick(seat));
    try expect(server.switcher_tick == null);
    c.seat_motion(seat, null, 40, c.wl_fixed_from_int(-550), c.wl_fixed_from_int(switcher_box.y + 600));
    try expect(server.switcher_tick != null);
    _ = server.switcher_tick.?(seat);
    Ring.clock = 4500;
    if (server.switcher_tick) |tick| _ = tick(seat);
    try expect(hub_id == surfaces[2].map_id and hub_count == 2 and hub_highlight == 1 and switcher_selection == 2);
    try expect(server.switcher_tick == null);
    const before_icon = switcher_draw_count;
    c.desktop_switcher_icon_ready(&server);
    try expect(server.switcher_tick != null and server.switcher_tick.?(seat));
    try expect(server.switcher_tick == null and switcher_draw_count == before_icon + 1);
    // A stale child at the selected sector cannot redirect a press.
    seat.x = c.wl_fixed_from_int(switcher_box.x + 360);
    seat.y = c.wl_fixed_from_int(switcher_box.y + 120);
    seat.switcher.circle_stale = true;
    c.seat_button(seat, null, 40, 40, 272, c.WL_POINTER_BUTTON_STATE_PRESSED);
    c.seat_button(seat, null, 40, 40, 272, c.WL_POINTER_BUTTON_STATE_RELEASED);
    try expect(seat.selected == &surfaces[2] and seat.switcher.circle == null and server.switcher_fallback == null);
    events.key.?(seat, null, 40, 40, 15, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    events.key.?(seat, null, 40, 40, 15, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(server.switcher_fallback.?(seat));
    try expect(seat.switcher.circle == null and switcher_selection == 2 and switcher_box.height == 284);
    shortcut = c.SHORTCUT_NONE;
    events.key.?(seat, null, 40, 40, 1, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    events.key.?(seat, null, 40, 40, 1, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    // With a fresh lease the identical press must actually activate the other app.
    shortcut = c.SHORTCUT_NEXT;
    seat.inside = true;
    events.key.?(seat, null, 40, 40, 15, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    events.key.?(seat, null, 40, 40, 15, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    Ring.clock = 6000;
    if (server.switcher_tick) |tick| try expect(tick(seat));
    c.seat_button(seat, null, 40, 40, 272, c.WL_POINTER_BUTTON_STATE_PRESSED);
    c.seat_button(seat, null, 40, 40, 272, c.WL_POINTER_BUTTON_STATE_RELEASED);
    try expect(seat.selected == &surfaces[1] and seat.switcher.circle != null and server.switcher_tick != null);
    const before_close = switcher_hide_count;
    c.seat_motion(seat, null, 40, c.wl_fixed_from_int(-550), c.wl_fixed_from_int(switcher_box.y + 600));
    Ring.clock += 16;
    try expect(server.switcher_tick.?(seat) and switcher_hide_count == before_close and hub_id == surfaces[1].map_id);
    c.seat_button(seat, null, 40, 40, 272, c.WL_POINTER_BUTTON_STATE_PRESSED);
    c.seat_button(seat, null, 40, 40, 272, c.WL_POINTER_BUTTON_STATE_RELEASED);
    try expect(seat.selected == &surfaces[1] and seat.switcher.circle != null);
    Ring.clock += 3000;
    try expect(server.switcher_tick.?(seat));
    try expect(switcher_hide_count == before_close + 1 and seat.switcher.circle == null and server.switcher_tick == null);
    // A disappearing member while collapsing retires without waiting for time.
    seat.inside = true;
    shortcut = c.SHORTCUT_NEXT;
    events.key.?(seat, null, 40, 40, 15, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    events.key.?(seat, null, 40, 40, 15, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    Ring.clock += 3000;
    if (server.switcher_tick) |tick| _ = tick(seat);
    shortcut = c.SHORTCUT_NONE;
    events.key.?(seat, null, 40, 40, 1, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    events.key.?(seat, null, 40, 40, 1, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(seat.switcher.circle != null and server.switcher_tick != null);
    const lost_id = surfaces[0].map_id;
    surfaces[0].map_id = 0;
    server.sync_focus.?(seat);
    try expect(seat.switcher.circle == null and server.switcher_tick == null);
    surfaces[0].map_id = lost_id;
    c.desktop_switcher_icon_ready(&server);
    try expect(server.switcher_tick == null);
    switcher_time(Ring.clock, true);
    shortcut = c.SHORTCUT_NEXT;
    events.key.?(seat, null, 40, 40, 15, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    events.key.?(seat, null, 40, 40, 15, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(seat.switcher.circle != null and server.switcher_tick == null);
    shortcut = c.SHORTCUT_NONE;
    events.key.?(seat, null, 40, 40, 1, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    events.key.?(seat, null, 40, 40, 1, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(seat.switcher.circle == null and server.switcher_tick == null);
    switcher_time(Ring.clock, false);
    surfaces[0].app_id = old0;
    surfaces[2].app_id = old2;
    server.polar_ready = null;
    server.graphics = null;
    // The existing lock reset retires the visible leaf and key ownership.
    shortcut = c.SHORTCUT_NEXT;
    events.key.?(seat, null, 41, 41, 15, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    try expect(seat.switcher.count == 3);
    server.locker = &server.guard;
    server.reset_input.?(seat);
    try expect(seat.switcher.count == 0 and !seat.switcher_pointer_grab and seat.keys.size == 0);
    for (seat.switcher_keys) |word| try expect(word == 0);
    server.locker = null;
    shortcut = c.SHORTCUT_NONE;
    under = 0;
    Fixture.mods = 0;
}

const RimProbe = struct {
    var enabled = false;
    var resize_edges: u32 = 0;
    var outer_reach = false;
    var wire: [2]usize = .{ 0, 0 };
    var remembered: [2]usize = .{ 0, 0 };
    fn event(id: usize, opcode: u32) usize {
        if ((id == 12 or id == 13) and opcode == c.WL_POINTER_BUTTON) wire[id - 12] += 1;
        return 0;
    }
    fn button(seat: *Seat, code: u32, down: bool) void {
        c.seat_button(seat, null, 0, 1, code, @intFromBool(down));
    }
};
export fn rim_outer_reach() bool {
    return RimProbe.outer_reach;
}
export fn rim_resize_edges() u32 {
    return RimProbe.resize_edges;
}
export fn bottom_control() ?*Surface {
    return if (RimProbe.enabled) &surfaces[0] else null;
}

test "minimizing A by its rim cannot give B a release or input serial" {
    const seat = try setup();
    defer c.seat_finish(seat);
    const saved = trace.event_arguments;
    trace.event_arguments = RimProbe.event;
    defer trace.event_arguments = saved;
    seat.active = true;
    seat.inside = true;
    seat.keymap = 0;
    defer seat.keymap = -1;
    popup = null;
    panel = false;
    menu = false;
    modal = null;
    exclusive = null;
    under = null;
    defer under = null;
    surfaces[1].owner = null;
    seat.observed |= c.WL_SEAT_CAPABILITY_POINTER;
    device(0, 0);
    device(0, 1);
    RimProbe.enabled = true;
    defer RimProbe.enabled = false;
    RimProbe.wire = @splat(0);
    RimProbe.remembered = @splat(0);
    // Losing the target or keyboard cancels the action, not ownership.
    const Cancel = enum { unmap, keyboard, lock };
    for (std.enums.values(Cancel)) |why| {
        RimProbe.button(seat, 272, true);
        try expect(seat.band_buttons and seat.grab.target == &surfaces[0]);
        switch (why) {
            .unmap => server.forget_grab.?(seat, &surfaces[0]),
            .keyboard => c.seat_keyboard_events.leave.?(seat, null, 0, null),
            .lock => {
                server.locker = &server.guard;
                server.reset_input.?(seat);
            },
        }
        try expect(seat.band_buttons and seat.buttons == 1 and seat.grab.target == null);
        RimProbe.button(seat, 272, false);
        try expect(!seat.band_buttons and seat.buttons == 0 and !surfaces[0].minimized);
        server.locker = null;
        seat.active = true;
        server.sync_focus.?(seat);
    }
    // Parent leave resets the entire pointer stream, including ownership.
    RimProbe.button(seat, 272, true);
    c.seat_leave(seat, null, 0, null);
    try expect(!seat.band_buttons and seat.buttons == 0 and seat.grab.target == null);
    c.seat_enter(seat, null, 1, null, 0, 0);
    // A chord cancels the click but all its buttons remain compositor-owned.
    for ([_]bool{ false, true }) |left_first| {
        RimProbe.button(seat, 272, true);
        RimProbe.button(seat, 273, true);
        RimProbe.button(seat, if (left_first) 272 else 273, false);
        try expect(seat.buttons == 1);
        RimProbe.button(seat, if (left_first) 273 else 272, false);
        try expect(seat.buttons == 0 and seat.grab.target == null and !surfaces[0].minimized);
    }
    RimProbe.button(seat, 272, true);
    try expect(seat.grab.target == &surfaces[0] and seat.buttons == 1);
    RimProbe.button(seat, 272, false);
    try expect(surfaces[0].minimized and seat.hover == &surfaces[1] and seat.focus == &surfaces[1]);
    try std.testing.expectEqualDeep([2]usize{ 0, 0 }, RimProbe.wire);
    try std.testing.expectEqualDeep([2]usize{ 0, 0 }, RimProbe.remembered);
    try expect(seat.menu_release_serial == 0 and seat.buttons == 0);
    // A regular press and release still go to B after the consumed interval.
    RimProbe.button(seat, 272, true);
    try expect(seat.press_serial != 0);
    RimProbe.button(seat, 272, false);
    try std.testing.expectEqualDeep([2]usize{ 0, 2 }, RimProbe.wire);
    try std.testing.expectEqualDeep([2]usize{ 0, 2 }, RimProbe.remembered);
}

test "physical first press raises the managed modal target only after the original pointer delivery" {
    const seat = try setup();
    defer c.seat_finish(seat);
    seat.active = true;
    seat.keymap = std.c.dup(0);
    try expect(seat.keymap >= 0);
    seat.inside = true;
    popup = null;
    panel = false;
    under = 0;
    defer under = null;
    menu = false;
    exclusive = null;
    modal = 1;
    defer modal = null;
    inside_target = true;
    seat.touch.emulating = false;
    trace.listener(c.struct_wl_seat_listener, 1).capabilities.?(seat, trace.proxy(c.struct_wl_seat, 1), c.WL_SEAT_CAPABILITY_POINTER);
    device(0, 0);
    device(0, 1);
    try expect(slots[12].requests != null and slots[13].requests != null);
    seat.selected = &surfaces[0];
    server.sync_focus.?(seat);
    try expect(seat.hover == &surfaces[0] and seat.selected == &surfaces[1]);
    const old_hook = trace.event_arguments;
    trace.event_arguments = observeButtonWire;
    defer trace.event_arguments = old_hook;
    raise_probe = true;
    defer raise_probe = false;
    redirect_after_raise = 1; // A changed scene hit must not steal the held press.
    defer redirect_after_raise = null;
    raised = -1;
    wire_buttons = 0;
    const raises = calls.count(.window_raise);
    const paints = calls.count(.repaint);
    c.seat_button(seat, null, 5, 5, 272, c.WL_POINTER_BUTTON_STATE_PRESSED);
    try expect(raised == 1 and calls.count(.window_raise) == raises + 1);
    try expect(calls.count(.repaint) == paints + 1);
    try expect(buttons_before_raise == 1 and serial_before_raise == seat.press_serial and seat.press_serial != 0);
    try expect(last_button_slot == 12 and seat.hover == &surfaces[0] and seat.buttons == 1);
    c.seat_button(seat, null, 6, 6, 273, c.WL_POINTER_BUTTON_STATE_PRESSED);
    try expect(calls.count(.window_raise) == raises + 1 and wire_buttons == 2 and last_button_slot == 12);
    c.seat_button(seat, null, 7, 7, 273, c.WL_POINTER_BUTTON_STATE_RELEASED);
    c.seat_button(seat, null, 8, 8, 272, c.WL_POINTER_BUTTON_STATE_RELEASED);
    try expect(wire_buttons == 4 and last_button_slot == 12 and seat.buttons == 0);
    try expect(calls.count(.window_raise) == raises + 1 and seat.hover == &surfaces[1]);
}

test "first press leaves popup layer lock and unmanaged selection ordering alone" {
    const seat = try setup();
    defer c.seat_finish(seat);
    seat.active = true;
    seat.keymap = std.c.dup(0);
    try expect(seat.keymap >= 0);
    seat.inside = true;
    panel = false;
    menu = false;
    exclusive = null;
    popup = null;
    modal = null;
    inside_target = true;
    defer {
        under = null;
        popup = null;
        exclusive = null;
    }
    const raises = calls.count(.window_raise);
    for (0..4) |mode| {
        server.locker = null;
        server.layer_count = 0;
        popup = null;
        exclusive = null;
        surfaces[5].x_unmanaged = false;
        switch (mode) {
            0 => {
                popup = 4;
                under = 4;
                surfaces[4].root = &surfaces[0];
            },
            1 => {
                server.layer_count = 1;
                exclusive = 3;
                under = 0;
            },
            2 => {
                server.locker = &server.guard;
                under = 2;
            },
            3 => {
                surfaces[5].x_unmanaged = true;
                under = 5;
            },
            else => unreachable,
        }
        server.sync_focus.?(seat);
        c.seat_button(seat, null, 10, 10, 272, c.WL_POINTER_BUTTON_STATE_PRESSED);
        c.seat_button(seat, null, 11, 11, 272, c.WL_POINTER_BUTTON_STATE_RELEASED);
        try expect(calls.count(.window_raise) == raises);
    }
}

test "locked pointer retains focus through scene occlusion until keyboard focus genuinely changes" {
    const seat = try setup();
    defer c.seat_finish(seat);
    defer {
        fixture_locked = false;
        under = null;
    }
    popup = null;
    panel = false;
    menu = false;
    exclusive = null;
    modal = null;
    inside_target = true;
    seat.active = true;
    seat.inside = true;
    seat.keymap = std.c.dup(0);
    try expect(seat.keymap >= 0);
    surfaces[1].owner = null;
    seat.selected = &surfaces[0];
    seat.focus = &surfaces[0];
    seat.hover = &surfaces[0];
    seat.x = c.wl_fixed_from_int(30);
    seat.y = c.wl_fixed_from_int(40);
    seat.sx = c.wl_fixed_from_int(10);
    seat.sy = c.wl_fixed_from_int(20);
    seat.protocols.active = @ptrCast(&opaque_slot);
    fixture_locked = true;
    under = 1;
    // An unrelated scene change places another window beneath the stationary
    // locked cursor. Neither pointer focus nor client-local coordinates move.
    const serials = trace.wire.count(.serial);
    const events = trace.wire.count(.event);
    server.sync_focus.?(seat);
    try expect(fixture_locked and seat.hover == &surfaces[0] and seat.focus == &surfaces[0]);
    try expect(seat.sx == c.wl_fixed_from_int(10) and seat.sy == c.wl_fixed_from_int(20));
    try expect(trace.wire.count(.serial) == serials and trace.wire.count(.event) == events);
    // A genuine selection change releases the lock and repicks in this same
    // sync; the old game must not retain a stale pointer on the next event.
    server.pending_focus = surfaces[1].map_id;
    server.sync_focus.?(seat);
    try expect(!fixture_locked and seat.protocols.active == null);
    try expect(seat.focus == &surfaces[1] and seat.hover == &surfaces[1]);
}

fn retirementPublish(_: [*c]Server) callconv(.c) bool {
    return true;
}

test "unhinted lock retirement repicks the occluding client without synthetic motion or repeated sync" {
    const seat = try setup();
    defer c.seat_finish(seat);
    defer {
        for (12..14) |i| if (slots[i].requests != null) trace.wl_resource_destroy(&slots[i].resource);
        under = null;
    }
    server.publish = retirementPublish;
    popup = null;
    panel = false;
    menu = false;
    exclusive = null;
    modal = null;
    inside_target = true;
    fixture_locked = false;
    seat.active = true;
    seat.inside = true;
    seat.observed = c.WL_SEAT_CAPABILITY_POINTER;
    seat.focus = &surfaces[0];
    seat.hover = &surfaces[0];
    seat.x = c.wl_fixed_from_int(30);
    seat.y = c.wl_fixed_from_int(40);
    seat.protocols.active = null;
    device(0, 0);
    device(0, 1);
    under = 1;
    const events = trace.wire.count(.event);
    const serials = trace.wire.count(.serial);
    const syncs = calls.count(.pointer_sync);
    c.seat_pointer_lock_released(seat);
    try expect(seat.hover == &surfaces[1] and seat.focus == &surfaces[0]);
    // v3 leave, v9 enter + frame, no synthetic motion.
    try expect(trace.wire.count(.event) == events + 3 and trace.wire.count(.serial) == serials + 2);
    try expect(calls.count(.pointer_sync) == syncs + 1);
    c.seat_pointer_lock_released(seat);
    try expect(trace.wire.count(.event) == events + 3 and trace.wire.count(.serial) == serials + 2);
    try expect(calls.count(.pointer_sync) == syncs + 1);
}

test "launcher snapshots stable owner roots across workspaces and only activates a live chosen identity" {
    const t = std.testing;
    const seat = try setup();
    defer c.seat_finish(seat);
    defer {
        popup = null;
        exclusive = null;
        modal = null;
        under = null;
        direct_touch_active = false;
        seat.keymap = -1;
    }
    popup = null;
    exclusive = null;
    modal = null;
    under = null;
    panel = false;
    menu = false;
    direct_touch_active = false;
    seat.active = true;
    seat.desktop_focus = true;
    seat.keymap = 0;
    server.workspace_enabled = true;
    server.workspace_id = 1;
    server.windows_revision = 7;

    const app = "org.example.App";
    const other = "org.example.Other";
    surfaces[0].app_id = @constCast(app);
    surfaces[0].title = @constCast("Alpha");
    surfaces[0].workspace_id = 1;
    surfaces[0].minimized = true;
    surfaces[1].owner = null;
    surfaces[1].app_id = @constCast(app);
    surfaces[1].title = @constCast("Beta");
    surfaces[1].workspace_id = 2;
    surfaces[2].lock_head = null;
    surfaces[2].app_id = @constCast(other);
    surfaces[2].title = @constCast("Other");
    surfaces[2].workspace_id = 1;
    // The synthetic fixture has otherwise window-like role metadata on
    // its X11 popup; it must never appear as a launcher choice.
    surfaces[5].app_id = @constCast(app);
    seat.selected = &surfaces[2];

    var revision: u64 = 0;
    var rows: [4]c.struct_desktop_launcher_window = undefined;
    try t.expectEqual(@as(usize, 3), c.desktop_launcher_windows(&server, null, 0, &revision));
    try t.expectEqual(@as(u64, 7), revision);
    try t.expectEqual(@as(usize, 3), c.desktop_launcher_windows(&server, &rows, 1, &revision));
    try t.expectEqual(@as(usize, 3), c.desktop_launcher_windows(&server, &rows, rows.len, &revision));
    try t.expectEqual(surfaces[0].map_id, rows[0].id);
    try t.expectEqual(surfaces[1].map_id, rows[1].id);
    try t.expectEqual(surfaces[2].map_id, rows[2].id);
    try t.expectEqualStrings("Alpha", std.mem.span(rows[0].title));
    try t.expectEqualStrings(app, std.mem.span(rows[1].app_id));
    try expect(rows[0].minimized and rows[0].workspace == 1 and !rows[0].active);
    try expect(rows[1].workspace == 2 and !rows[1].active and rows[2].active);

    const first = rows[0].id;
    const second = rows[1].id;
    const different = rows[2].id;
    // Invalid or lost authority cannot focus, restore, raise or switch.
    const raises = calls.count(.window_raise);
    // A regular launcher action is not a completed physical preview rim
    // gesture. Even an eligible-looking minimized card may not restore.
    const bottom: u32 = 7; // ui.window_chrome.Slot.bottom
    try expect(c.desktop_launcher_action_allowed(&server, false));
    try expect(c.desktop_launcher_preview_valid(&server, first, app, app.len, revision));
    try expect(c.desktop_launcher_preview_valid(&server, second, app, app.len, revision)); // another workspace
    try expect(!c.desktop_launcher_preview_valid(&server, first, app, app.len, revision - 1));
    try expect(!c.desktop_launcher_preview_valid(&server, different, app, app.len, revision));
    server.capture_suspended = true;
    try expect(!c.desktop_launcher_preview_valid(&server, first, app, app.len, revision));
    server.capture_suspended = false;
    try expect(!seat.notification_dispatch);
    try expect(!c.desktop_launcher_band_action(&server, first, app, app.len, revision, bottom));
    try t.expectEqual(@as(u32, 0), c.desktop_launcher_band_mask(&server, first, app, app.len, revision - 1));
    try t.expectEqual(@as(u32, 0), c.desktop_launcher_band_mask(&server, different, app, app.len, revision));
    // Even within the bounded gesture fence, stale rows and wrong raw app
    // identities cannot reach the native command path.
    seat.notification_dispatch = true;
    try expect(!c.desktop_launcher_band_action(&server, first, app, app.len, revision - 1, bottom));
    try expect(!seat.notification_dispatch);
    seat.notification_dispatch = true;
    try expect(!c.desktop_launcher_band_action(&server, different, app, app.len, revision, bottom));
    try expect(!seat.notification_dispatch);
    try expect(surfaces[0].minimized);
    // Closing answers to the same row, identity and revision.
    try expect(!c.desktop_launcher_command(&server, second, app, app.len, revision - 1, false, c.LAUNCHER_CLOSE));
    try expect(!c.desktop_launcher_command(&server, different, app, app.len, revision, false, c.LAUNCHER_MOVE_HERE));
    try expect(!c.desktop_launcher_command(&server, second, app, app.len, revision, true, c.LAUNCHER_CLOSE));
    try expect(!c.desktop_launcher_activate(&server, second, app, app.len, revision - 1, false));
    try expect(!c.desktop_launcher_activate(&server, different, app, app.len, revision, false));
    try expect(!c.desktop_launcher_activate(&server, surfaces[5].map_id, app, app.len, revision, false));
    seat.grab.target = &surfaces[0];
    try expect(!c.desktop_launcher_activate(&server, second, app, app.len, revision, false));
    seat.grab.target = null;
    seat.buttons = 1;
    try expect(!c.desktop_launcher_activate(&server, second, app, app.len, revision, false));
    seat.buttons = 0;
    direct_touch_active = true;
    try expect(!c.desktop_launcher_activate(&server, second, app, app.len, revision, false));
    direct_touch_active = false;
    popup = 4;
    try expect(!c.desktop_launcher_activate(&server, second, app, app.len, revision, false));
    popup = null;
    server.layer_count = 1;
    exclusive = 3;
    try expect(!c.desktop_launcher_activate(&server, second, app, app.len, revision, false));
    exclusive = null;
    server.layer_count = 0;
    server.locker = &server.guard;
    try expect(!c.desktop_launcher_activate(&server, second, app, app.len, revision, false));
    try t.expectEqual(std.math.maxInt(usize), c.desktop_launcher_windows(&server, null, 0, &revision));
    server.locker = null;
    seat.active = false;
    try expect(!c.desktop_launcher_activate(&server, second, app, app.len, revision, false));
    try t.expectEqual(std.math.maxInt(usize), c.desktop_launcher_windows(&server, null, 0, &revision));
    seat.active = true;
    seat.keymap = -1;
    try t.expectEqual(std.math.maxInt(usize), c.desktop_launcher_windows(&server, null, 0, &revision));
    try expect(!c.desktop_launcher_activate(&server, second, app, app.len, revision, false));
    seat.keymap = 0;
    server.capture_suspended = true;
    try t.expectEqual(std.math.maxInt(usize), c.desktop_launcher_windows(&server, null, 0, &revision));
    try expect(!c.desktop_launcher_activate(&server, second, app, app.len, revision, false));
    server.capture_suspended = false;
    server.failed = 1;
    try t.expectEqual(std.math.maxInt(usize), c.desktop_launcher_windows(&server, null, 0, &revision));
    try expect(!c.desktop_launcher_activate(&server, second, app, app.len, revision, false));
    server.failed = 0;
    seat.desktop_focus = false;
    try expect(!c.desktop_launcher_action_allowed(&server, false));
    seat.desktop_focus = true;
    try expect(c.desktop_launcher_action_allowed(&server, false));
    try expect(!c.desktop_launcher_action_allowed(&server, true));
    const saved_shortcut = shortcut;
    defer {
        launcher_probe = false;
        menu = false;
        shortcut = saved_shortcut;
    }
    shortcut = c.SHORTCUT_NONE;
    menu = true;
    launcher_probe = true;
    launcher_probe_count = 0;
    const key = c.seat_keyboard_events.key.?;
    // Actual shellKey consumes Enter before its client-held array update,
    // but the synchronous host callback has the bounded authorization.
    key(seat, null, 0, 7, 28, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    try expect(launcher_probe_count == 1 and launcher_key_allowed and !launcher_pointer_allowed);
    try expect(seat.keys.size == 0 and !seat.launcher_enter_dispatch);
    try expect(!c.desktop_launcher_action_allowed(&server, true));
    key(seat, null, 0, 8, 28, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    key(seat, null, 0, 9, 96, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    try expect(launcher_probe_count == 2 and launcher_key_allowed and !seat.launcher_enter_dispatch);
    key(seat, null, 0, 10, 96, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    const held: *u32 = @ptrCast(@alignCast(c.wl_array_add(&seat.keys, @sizeOf(u32)) orelse return error.OutOfMemory));
    held.* = 30;
    try expect(!c.desktop_launcher_action_allowed(&server, false));
    try expect(!c.desktop_launcher_action_allowed(&server, true));
    key(seat, null, 0, 11, 28, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    try expect(launcher_probe_count == 3 and !launcher_key_allowed and !launcher_pointer_allowed);
    held.* = 28; // An old client-held Enter must not grant the menu a lease.
    try expect(!c.desktop_launcher_action_allowed(&server, true));
    key(seat, null, 0, 12, 28, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    try expect(launcher_probe_count == 4 and !launcher_key_allowed and !launcher_pointer_allowed);
    seat.keys.size = 0;
    launcher_probe = false;
    menu = false;
    // A genuinely empty eligible desktop is a successful zero, never the
    // denial sentinel, even with the same revision.
    surfaces[0].app_id = null;
    surfaces[1].app_id = null;
    surfaces[2].app_id = null;
    try t.expectEqual(@as(usize, 0), c.desktop_launcher_windows(&server, null, 0, &revision));
    surfaces[0].app_id = @constCast(app);
    surfaces[1].app_id = @constCast(app);
    surfaces[2].app_id = @constCast(other);
    try expect(server.workspace_id == 1 and surfaces[0].minimized and seat.selected == &surfaces[2]);
    try t.expectEqual(raises, calls.count(.window_raise));

    // Choose the second window: switch to its real workspace, not to the
    // newest or first matching app, and never use taskbar toggle/minimize.
    try expect(c.desktop_launcher_activate(&server, second, app, app.len, revision, false));
    try expect(server.workspace_id == 2 and seat.selected == &surfaces[1] and !surfaces[1].minimized);
    try expect(c.desktop_launcher_activate(&server, second, app, app.len, server.windows_revision, false));
    try expect(!surfaces[1].minimized);
    try expect(c.desktop_launcher_activate(&server, first, app, app.len, server.windows_revision, false));
    try expect(server.workspace_id == 1 and seat.selected == &surfaces[0] and !surfaces[0].minimized);

    // A modal child is never a competing root choice; selecting its owner
    // delegates to the normal modal authority.
    surfaces[2].owner = &surfaces[0];
    modal = 2;
    server.windows_revision += 1;
    try t.expectEqual(@as(usize, 2), c.desktop_launcher_windows(&server, &rows, rows.len, &revision));
    try expect(c.desktop_launcher_activate(&server, first, app, app.len, revision, false));
    try expect(seat.selected == &surfaces[2]);

    // A remapped window of the same app cannot inherit an old selection.
    surfaces[1].map_id = 99;
    server.windows_revision += 1;
    try expect(!c.desktop_launcher_activate(&server, second, app, app.len, server.windows_revision, false));
    try expect(!c.desktop_launcher_activate(&server, 99, app, app.len, revision, false));
    surfaces[1].app_id = @constCast(other);
    try expect(!c.desktop_launcher_activate(&server, 99, app, app.len, server.windows_revision, false));
    try expect(server.workspace_id == 1 and seat.selected == &surfaces[2]);
}

test "native lone Super tap follows normal key release and cancels on intervening input" {
    const Fixture = struct {
        var toggles: usize = 0;
        var launches: usize = 0;
        var released_first: bool = false;
        fn launch(_: ?*anyopaque, action: c_int) callconv(.c) bool {
            if (action != c.SHORTCUT_START) return false;
            launches += 1;
            return true;
        }
        fn tap(_: ?*anyopaque, code: u32, pressed: bool) callconv(.c) bool {
            if (code != 125 and code != 126) return false;
            if (pressed) return shortcut == c.SHORTCUT_NONE;
            released_first = server.seat.*.keys.size == 0;
            toggles += 1;
            return true;
        }
        fn send(seat: *Seat, code: u32, pressed: bool, genuine: bool) void {
            c.seat_physical_key(seat, 10, code, @intFromBool(pressed), genuine);
        }
    };
    const seat = try setup();
    defer c.seat_finish(seat);
    var host = Host.table;
    host.super_tap = Fixture.tap;
    host.shell_shortcut = Fixture.launch;
    seat.server.*.desktop_input = &host;
    seat.active = true;
    seat.desktop_focus = false;
    seat.focus = &surfaces[0];
    seat.selected = &surfaces[0];
    seat.keymap = -1; // Fixture callback supplies the actual symbol decision.
    seat.server.*.locker = null;
    locks_key = false;
    popup = null;
    exclusive = null;
    menu = false;
    shortcut = c.SHORTCUT_NONE;
    seat.observed |= c.WL_SEAT_CAPABILITY_KEYBOARD;
    device(1, 0);
    try expect(slots[14].requests != null);
    Fixture.toggles = 0;
    const before = calls.count(.remember);
    Fixture.send(seat, 125, true, true);
    try expect(Fixture.toggles == 0 and seat.keys.size == 4);
    Fixture.send(seat, 125, false, true);
    try expect(Fixture.toggles == 1 and Fixture.released_first and calls.count(.remember) == before + 2);
    // Return to the selected client to test the other key and cancellations.
    seat.desktop_focus = false;
    seat.focus = &surfaces[0];
    Fixture.send(seat, 126, true, true);
    Fixture.send(seat, 126, false, true);
    try expect(Fixture.toggles == 2);
    seat.desktop_focus = false;
    seat.focus = &surfaces[0];

    // A consumed chord still cancels (it never enters delivered seat.keys).
    Fixture.send(seat, 125, true, true);
    shortcut = c.SHORTCUT_NOOP;
    Fixture.send(seat, 30, true, false);
    Fixture.send(seat, 30, false, true);
    shortcut = c.SHORTCUT_NONE;
    Fixture.send(seat, 125, false, true);
    try expect(Fixture.toggles == 2);
    // A configured Super+Space retains its press-time launcher dispatch.
    // Releasing Super afterward must not also open anchored Start.
    Fixture.launches = 0;
    Fixture.send(seat, 125, true, true);
    shortcut = c.SHORTCUT_START;
    Fixture.send(seat, 57, true, false);
    Fixture.send(seat, 57, false, true);
    shortcut = c.SHORTCUT_NONE;
    Fixture.send(seat, 125, false, true);
    try expect(Fixture.launches == 1 and Fixture.toggles == 2);
    // An inherited depressed modifier or suspended/failed front cannot arm.
    seat.depressed = 1;
    Fixture.send(seat, 125, true, true);
    Fixture.send(seat, 125, false, true);
    seat.depressed = 0;
    seat.server.*.capture_suspended = true;
    Fixture.send(seat, 125, true, true);
    Fixture.send(seat, 125, false, true);
    seat.server.*.capture_suspended = false;
    seat.server.*.failed = 1;
    Fixture.send(seat, 125, true, true);
    Fixture.send(seat, 125, false, true);
    seat.server.*.failed = 0;
    try expect(Fixture.toggles == 2);
    // A held key from a previously consumed shortcut prevents a later tap.
    shortcut = c.SHORTCUT_NOOP;
    Fixture.send(seat, 30, true, true);
    shortcut = c.SHORTCUT_NONE;
    Fixture.send(seat, 125, true, false);
    Fixture.send(seat, 125, false, true);
    Fixture.send(seat, 30, false, true);
    try expect(Fixture.toggles == 2);
    // Pointer movement, captured before any hit testing.
    Fixture.send(seat, 125, true, true);
    c.seat_motion(seat, null, 11, seat.x + 256, seat.y);
    Fixture.send(seat, 125, false, true);
    try expect(Fixture.toggles == 2);
    seat.desktop_focus = false;
    seat.focus = &surfaces[0];
    // An unplug-generated release can never complete a gesture.
    Fixture.send(seat, 125, true, true);
    Fixture.send(seat, 125, false, false);
    try expect(Fixture.toggles == 2);
    // Reset on lock engagement, even if the lock disappears before release.
    Fixture.send(seat, 125, true, true);
    seat.server.*.reset_input.?(seat);
    Fixture.send(seat, 125, false, true);
    try expect(Fixture.toggles == 2);
    // An existing popup cannot be stolen by this gesture.
    popup = 4;
    Fixture.send(seat, 125, true, true);
    Fixture.send(seat, 125, false, true);
    try expect(Fixture.toggles == 2);
    popup = null;
}

var pair_fixture: bool = false;
var half_boxes: [3]c.struct_half_placement = @splat(.{});
var half_writes: usize = 0;

export fn window_half_target(surface: *Surface, half: *c.struct_half_placement, _: bool) bool {
    if (!pair_fixture or surface.tile == 0 or surface.tile > 2 or surface.maximized or surface.minimized) return false;
    const id: usize = @intCast(index(surface));
    if (id >= half_boxes.len or half_boxes[id].output_id == 0) return false;
    half.* = half_boxes[id];
    return true;
}

export fn window_half_resize(surface: *Surface, expected: *const c.struct_half_placement, box: c.struct_rediwm_snap, _: bool) bool {
    const id: usize = @intCast(index(surface));
    if (!pair_fixture or id >= half_boxes.len or !std.meta.eql(expected.*, half_boxes[id])) return false;
    half_boxes[id].box = box;
    half_writes += 1;
    return true;
}

test "manual half inner edge resizes both clients and cancels safely on unmap" {
    const seat = try setup();
    defer c.seat_finish(seat);
    seat.active = true;
    seat.inside = true;
    locks_key = false;
    popup = null;
    panel = false;
    under = 0;
    defer under = null;
    menu = false;
    exclusive = null;
    modal = null;
    inside_target = true;
    pair_fixture = true;
    defer pair_fixture = false;
    const left = c.struct_rediwm_snap{ .x = 8, .y = 8, .width = 388, .height = 560 };
    const right = c.struct_rediwm_snap{ .x = 404, .y = 8, .width = 388, .height = 560 };
    half_boxes = .{
        .{ .base = left, .box = left, .tile = 1, .workspace = 1, .output_id = 17 },
        .{ .base = right, .box = right, .tile = 2, .workspace = 1, .output_id = 17 },
        .{},
    };
    half_writes = 0;
    surfaces[0].tile = 1;
    surfaces[1].tile = 2;
    surfaces[1].owner = null;
    surfaces[0].window.limits = .{ .min_width = 200, .max_width = 600 };
    surfaces[1].window.limits = .{ .min_width = 300 };
    resize_fixture_bounds = left;
    defer resize_fixture_bounds = null;
    seat.hover = &surfaces[0];
    seat.buttons = 1;
    seat.press_serial = 99;
    seat.x = 395 * 256;
    seat.y = 200 * 256;
    seat.press_x = seat.x;
    seat.press_y = seat.y;
    const binding = &slots[8].resource;
    server.begin_grab.?(&surfaces[0], binding, 99, c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT);
    try expect(seat.grab.target == null);
    server.begin_grab.?(&surfaces[0], binding, 99, c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT);
    try expect(seat.grab.target == &surfaces[0] and seat.grab.peer == &surfaces[1]);
    c.seat_motion(seat, null, 1, 595 * 256, 230 * 256);
    try expect(half_boxes[0].box.width == 476 and half_boxes[1].box.width == 300 and half_boxes[1].box.x == 492 and half_boxes[0].box.height == 560);
    c.seat_keyboard_events.key.?(seat, null, 2, 2, 1, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    try expect(seat.grab.target == null and std.meta.eql(half_boxes[0].box, left) and std.meta.eql(half_boxes[1].box, right));
    c.seat_keyboard_events.key.?(seat, null, 3, 3, 1, c.WL_KEYBOARD_KEY_STATE_RELEASED);

    // Mirror the drag from the right edge of the pair; the disappearing
    // peer is never configured after resetRole's lifetime callback.
    resize_fixture_bounds = right;
    seat.hover = &surfaces[1];
    seat.buttons = 1;
    seat.press_serial = 100;
    seat.x = 405 * 256;
    seat.press_x = seat.x;
    seat.press_y = seat.y;
    server.begin_grab.?(&surfaces[1], &slots[9].resource, 100, c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT);
    try expect(seat.grab.target == &surfaces[1] and seat.grab.peer == &surfaces[0]);
    c.seat_motion(seat, null, 4, 305 * 256, seat.y);
    try expect(half_boxes[0].box.width == 288 and half_boxes[1].box.width == 488 and half_boxes[1].box.x == 304);
    const before = half_writes;
    server.forget_grab.?(seat, &surfaces[0]);
    try expect(seat.grab.target == null and half_writes == before + 1 and std.meta.eql(half_boxes[1].box, right));

    half_boxes[0].box = left;
    resize_fixture_bounds = left;
    seat.hover = &surfaces[0];
    seat.press_serial = 101;
    seat.press_x = seat.x;
    seat.press_y = seat.y;
    // Multiple matching peers must not pick an arbitrary window.
    surfaces[2].tile = 2;
    half_boxes[2] = half_boxes[1];
    server.begin_grab.?(&surfaces[0], binding, 101, c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT);
    try expect(seat.grab.target == null);
    half_boxes[2].output_id = 18; // Different connector is never a peer.
    server.begin_grab.?(&surfaces[0], binding, 101, c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT);
    try expect(seat.grab.peer == &surfaces[1]);
    c.seat_motion(seat, null, 5, seat.x - 40 * 256, seat.y);
    c.seat_button(seat, null, 6, 6, 272, c.WL_POINTER_BUTTON_STATE_RELEASED);
    try expect(seat.grab.target == null and half_boxes[0].box.width == 348 and half_boxes[1].box.width == 428);
    try expect(half_boxes[1].box.x - (half_boxes[0].box.x + half_boxes[0].box.width) == 8);

    // The outer frames, not the inset client rectangles, share the gap.
    // When the right client has a 7px rim, its 300px minimum requires a
    // 314px outer width. The left client has a different 5px rim.
    half_boxes[0].box = left;
    half_boxes[0].rim_depth = 5;
    half_boxes[1].box = right;
    half_boxes[1].rim_depth = 7;
    resize_fixture_bounds = .{ .x = left.x + 5, .y = left.y + 5, .width = left.width - 10, .height = left.height - 10 };
    seat.hover = &surfaces[0];
    seat.buttons = 1;
    seat.press_serial = 102;
    seat.x = 395 * 256;
    seat.press_x = seat.x;
    seat.press_y = seat.y;
    server.begin_grab.?(&surfaces[0], binding, 102, c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT);
    try expect(seat.grab.peer == &surfaces[1] and std.meta.eql(seat.grab.initial, left));
    c.seat_motion(seat, null, 7, 595 * 256, seat.y);
    try expect(half_boxes[0].box.width == 462 and half_boxes[1].box.width == 314);
    try expect(half_boxes[1].box.x - (half_boxes[0].box.x + half_boxes[0].box.width) == 8);
    try expect(seat.grab.seam.side == 0); // Resistance never consumes a resize.
    c.seat_button(seat, null, 8, 8, 272, c.WL_POINTER_BUTTON_STATE_RELEASED);
    try expect(seat.grab.target == null and half_boxes[0].box.width == 462 and half_boxes[1].box.width == 314);
}

test "Buttons rim authorizes only inner paired resize and consumes the whole input stream" {
    const seat = try setup();
    defer c.seat_finish(seat);
    const saved = trace.event_arguments;
    trace.event_arguments = RimProbe.event;
    defer trace.event_arguments = saved;
    seat.active = true;
    seat.inside = true;
    seat.keymap = 0;
    defer seat.keymap = -1;
    popup = null;
    panel = false;
    menu = false;
    modal = null;
    exclusive = null;
    under = null;
    defer under = null;
    surfaces[1].owner = null;
    seat.observed |= c.WL_SEAT_CAPABILITY_POINTER;
    device(0, 0);
    device(0, 1);
    RimProbe.enabled = true;
    defer RimProbe.enabled = false;
    defer RimProbe.resize_edges = 0;
    RimProbe.wire = @splat(0);
    RimProbe.remembered = @splat(0);
    pair_fixture = true;
    defer pair_fixture = false;
    const left = c.struct_rediwm_snap{ .x = 8, .y = 8, .width = 388, .height = 560 };
    const right = c.struct_rediwm_snap{ .x = 404, .y = 8, .width = 388, .height = 560 };
    half_boxes = .{
        .{ .base = left, .box = left, .tile = 1, .workspace = 1, .output_id = 17, .rim_depth = 2 },
        .{ .base = right, .box = right, .tile = 2, .workspace = 1, .output_id = 17, .rim_depth = 6 },
        .{},
    };
    half_writes = 0;
    surfaces[0].tile = 1;
    surfaces[1].tile = 2;
    surfaces[0].window.limits = .{ .min_width = 200, .max_width = 600 };
    surfaces[1].window.limits = .{ .min_width = 300 };
    resize_fixture_bounds = .{ .x = left.x + 2, .y = left.y + 2, .width = left.width - 4, .height = left.height - 4 };
    defer resize_fixture_bounds = null;
    seat.x = 395 * 256;
    seat.y = 200 * 256;

    // Outer and corner rims are not pair requests even with a valid peer.
    for ([_]u32{ c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT, c.XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM_RIGHT }) |edge| {
        RimProbe.resize_edges = edge;
        RimProbe.button(seat, 272, true);
        try expect(seat.band_buttons and seat.grab.target == null and seat.press_serial == 0);
        RimProbe.button(seat, 272, false);
        try expect(!seat.band_buttons and seat.buttons == 0);
    }
    // A peer on another connector cannot acquire the pair.
    RimProbe.resize_edges = c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT;
    half_boxes[1].output_id = 19;
    RimProbe.button(seat, 272, true);
    try expect(seat.band_buttons and seat.grab.target == null);
    RimProbe.button(seat, 272, false);
    half_boxes[1].output_id = 17;
    try expect(half_writes == 0);

    RimProbe.button(seat, 272, true);
    try expect(seat.band_buttons and seat.grab.target == &surfaces[0] and seat.grab.peer == &surfaces[1] and seat.press_serial == 0);
    c.seat_motion(seat, null, 1, 595 * 256, seat.y);
    try expect(half_boxes[0].box.width == 464 and half_boxes[1].box.width == 312);
    try expect(half_boxes[1].box.x - (half_boxes[0].box.x + half_boxes[0].box.width) == 8);
    try expect(seat.grab.seam.side == 0);
    RimProbe.button(seat, 272, false);
    try expect(!seat.band_buttons and seat.grab.target == null and seat.buttons == 0);
    try expect(half_boxes[0].box.width == 464 and half_boxes[1].box.width == 312);
    try expect(!surfaces[0].minimized and surfaces[0].tile == 1 and surfaces[1].tile == 2);
    try std.testing.expectEqualDeep([2]usize{ 0, 0 }, RimProbe.wire);
    try std.testing.expectEqualDeep([2]usize{ 0, 0 }, RimProbe.remembered);
    try expect(seat.menu_release_serial == 0);

    // An invalid fixed edge is not advertised by the compositor.
    RimProbe.resize_edges = c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT;
    server.sync_focus.?(seat);
    try expect(seat.cursor.shape == c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_DEFAULT);
    RimProbe.resize_edges = c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT;
    server.sync_focus.?(seat);
    try expect(seat.cursor.shape == c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_E_RESIZE);
    // Ordinary floating Buttons resize still follows the normal grab,
    // without manufacturing a pair or invoking a band command.
    surfaces[0].tile = 0;
    server.sync_focus.?(seat);
    try expect(seat.cursor.shape == c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_E_RESIZE);
    RimProbe.button(seat, 272, true);
    try expect(seat.band_buttons and seat.grab.target == &surfaces[0] and seat.grab.peer == null and seat.grab.edges == c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT);
    try expect(seat.cursor.shape == c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_E_RESIZE);
    RimProbe.enabled = false;
    RimProbe.button(seat, 272, false);
    try expect(!seat.band_buttons and seat.grab.target == null and !surfaces[0].minimized);
    try expect(seat.cursor.shape == c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_DEFAULT);
}

test "only a real hover transition records a normal selection enter and retires the previous grant" {
    const seat = try setup();
    defer c.seat_finish(seat);
    defer {
        for (12..14) |i| if (slots[i].requests != null) trace.wl_resource_destroy(&slots[i].resource);
        under = null;
    }
    server.publish = retirementPublish;
    popup = null;
    panel = false;
    menu = false;
    exclusive = null;
    modal = null;
    fixture_locked = false;
    inside_target = true;
    seat.active = true;
    seat.inside = true;
    seat.observed = c.WL_SEAT_CAPABILITY_POINTER;
    seat.focus = &surfaces[0];
    seat.hover = &surfaces[0];
    surfaces[4].root = &surfaces[0];
    const count = selection_enter_count;
    device(0, 0);
    // A newly bound pointer can receive a replayed enter, never a grant.
    try expect(selection_enter_count == count);
    seat.selection_enter_serial = 123;
    under = 4;
    const events = trace.wire.count(.event);
    c.seat_pointer_lock_released(seat);
    try expect(seat.hover == &surfaces[4] and seat.selection_enter_serial == 0);
    try expect(selection_enter_count == count + 1 and selection_enter_resource == &slots[12].resource);
    try expect(selection_enter_event_count > events);
    // Return from the client popup to the existing keyboard owner.
    under = 0;
    c.seat_pointer_lock_released(seat);
    try expect(seat.hover == &surfaces[0] and selection_enter_count == count + 2);
    // No new wire enter means no grant.
    c.seat_pointer_lock_released(seat);
    try expect(selection_enter_count == count + 2);
    // Pointer leaves the client without entering another resource.
    seat.selection_enter_serial = 456;
    under = null;
    c.seat_pointer_lock_released(seat);
    try expect(seat.hover == null and seat.selection_enter_serial == 0 and selection_enter_count == count + 2);
}

test "Super grid owns only a clean click, cancels on travel, and revalidates the action target" {
    const GridHost = struct {
        var current: u64 = 0;
        fn travel(_: ?*anyopaque, x: f64, _: f64, initial: bool) callconv(.c) bool {
            if (initial or x <= 205) return false;
            menuKey(null, 9, true);
            return true;
        }
        fn enabled(_: ?*anyopaque) callconv(.c) bool {
            return true;
        }
        fn show(_: ?*anyopaque, id: u64, _: i32, _: i32, geom: [*c]const c.struct_desktop_window_menu_geometry) callconv(.c) bool {
            if (!geom.*.grid or geom.*.head != 0) return false;
            current = id;
            menu = true;
            panel = true;
            return true;
        }
        fn active(_: ?*anyopaque, output: [*c]u32) callconv(.c) u64 {
            output.* = 0;
            return current;
        }
        fn dismiss(_: ?*anyopaque) callconv(.c) void {
            current = 0;
            menu = false;
            panel = false;
        }
        fn menuKey(_: ?*anyopaque, code: u32, down: bool) callconv(.c) void {
            if (!down or (code != 1 and code != 9)) return;
            const id = current;
            dismiss(null);
            if (code == 9) c.desktop_window_action(&server, id, c.WINDOW_GRID_FULLSCREEN);
        }
        fn primary(seat: *Seat, down: bool) void {
            seat.notification_hardware = true;
            defer seat.notification_hardware = false;
            c.seat_button(seat, null, 0, 1, 0x110, @intFromBool(down));
        }
        fn tap(seat: *Seat, code: u32) void {
            c.seat_physical_key(seat, 2, code, 1, true);
            c.seat_physical_key(seat, 3, code, 0, true);
        }
    };
    const seat = try setup();
    defer c.seat_finish(seat);
    var host = Host.table;
    host.window_grid_enabled = GridHost.enabled;
    host.window_grid_motion = GridHost.travel;
    host.show_window_menu = GridHost.show;
    host.xdg_window_menu = GridHost.active;
    host.dismiss_xdg_window_menu = GridHost.dismiss;
    host.key = GridHost.menuKey;
    server.desktop_input = &host;
    server.head_count = 1;
    server.heads[0].box = .{ .width = 800, .height = 600 };
    server.heads[0].global = @ptrCast(&opaque_slot);
    surfaces[0].phase = c.ACKED;
    seat.active = true;
    seat.inside = true;
    seat.keymap = 0;
    defer seat.keymap = -1;
    seat.selected = &surfaces[0];
    seat.focus = &surfaces[0];
    seat.hover = &surfaces[0];
    seat.x = 100 * 256;
    seat.y = 100 * 256;
    GridHost.dismiss(null);
    defer GridHost.dismiss(null);
    locks_key = false;
    popup = null;
    modal = null;
    exclusive = null;
    under = 0;
    defer under = null;
    inside_target = true;
    shortcut = c.SHORTCUT_NONE;
    move_modifier = true;
    defer move_modifier = false;
    toggle_modes = 0;
    GridHost.primary(seat, true);
    try expect(seat.grab.grid_id == surfaces[0].map_id and seat.press_serial == 0 and GridHost.current == 0);
    c.seat_motion(seat, null, 2, 104 * 256, 100 * 256);
    try expect(!seat.grab.moved);
    GridHost.primary(seat, false);
    try expect(seat.xdg_grid and GridHost.current == surfaces[0].map_id and seat.buttons == 0);
    c.desktop_window_action(&server, GridHost.current, c.WINDOW_GRID_FULLSCREEN);
    try expect(toggle_modes == 0);
    c.seat_physical_key(seat, 2, 9, 1, false);
    c.seat_physical_key(seat, 3, 9, 0, false);
    try expect(toggle_modes == 0 and seat.xdg_grid);
    GridHost.tap(seat, 9);
    try expect(toggle_modes == 1 and last_fullscreen and !seat.xdg_grid and seat.keys.size == 0);

    GridHost.primary(seat, true);
    GridHost.primary(seat, false);
    c.seat_motion(seat, null, 3, 220 * 256, 100 * 256); // untrusted warp
    try expect(seat.xdg_grid and toggle_modes == 1);
    c.seat_motion(seat, null, 3, 104 * 256, 100 * 256);
    seat.grid_physical_motion = true;
    c.seat_motion(seat, null, 3, 220 * 256, 100 * 256);
    try expect(!seat.xdg_grid and !seat.grid_dispatch and !seat.grid_physical_motion and toggle_modes == 2);
    c.seat_motion(seat, null, 3, 104 * 256, 100 * 256);

    GridHost.primary(seat, true);
    c.seat_motion(seat, null, 4, 107 * 256, 104 * 256);
    try expect(seat.grab.moved and seat.grab.grid_id == 0);
    c.seat_motion(seat, null, 5, 104 * 256, 100 * 256);
    GridHost.primary(seat, false);
    try expect(GridHost.current == 0 and seat.press_serial == 0);
    GridHost.primary(seat, true);
    GridHost.primary(seat, false);
    try expect(seat.xdg_grid);
    GridHost.tap(seat, 1);
    try expect(!seat.xdg_grid and GridHost.current == 0);
    GridHost.primary(seat, true);
    GridHost.primary(seat, false);
    try expect(seat.xdg_grid);
    surfaces[0].map_id = 99;
    server.sync_focus.?(seat);
    try expect(!seat.xdg_grid and GridHost.current == 0);
    GridHost.primary(seat, true);
    GridHost.primary(seat, false);
    try expect(seat.xdg_grid);
    server.locker = &server.guard;
    server.sync_focus.?(seat);
    try expect(!seat.xdg_grid and GridHost.current == 0 and toggle_modes == 2);
    server.locker = null;
}

test "Super+left moves the selected floating client without exposing the press serial" {
    const seat = try setup();
    defer c.seat_finish(seat);
    seat.active = true;
    seat.inside = true;
    locks_key = false;
    popup = null;
    panel = false;
    under = 0;
    defer under = null;
    menu = false;
    exclusive = null;
    modal = null;
    inside_target = true;
    move_modifier = true;
    defer move_modifier = false;
    seat.hover = &surfaces[0];
    seat.x = 10 * 256;
    seat.y = 10 * 256;
    seat.inhibited = true; // A playing video only holds off idle.
    defer seat.inhibited = false;
    c.seat_button(seat, null, 1, 1, 0x110, c.WL_POINTER_BUTTON_STATE_PRESSED);
    try expect(seat.band_buttons and seat.buttons == 1 and seat.press_serial == 0 and seat.grab.target == &surfaces[0]);
    c.seat_motion(seat, null, 2, 30 * 256, 40 * 256);
    try expect(seat.grab.moved);
    try expect(trees[0].node.x == seat.grab.initial.x + 20 - surfaces[0].window.geometry.x);
    try expect(trees[0].node.y == seat.grab.initial.y + 30 - surfaces[0].window.geometry.y);
    c.seat_button(seat, null, 3, 3, 0x110, c.WL_POINTER_BUTTON_STATE_RELEASED);
    try expect(!seat.band_buttons and seat.buttons == 0 and seat.grab.target == null);

    seat.hover = &surfaces[0];
    seat.shortcuts_active = seat; // Super is the client's.
    c.seat_button(seat, null, 4, 4, 0x110, c.WL_POINTER_BUTTON_STATE_PRESSED);
    try expect(!seat.band_buttons and seat.grab.target == null);
    c.seat_button(seat, null, 5, 5, 0x110, c.WL_POINTER_BUTTON_STATE_RELEASED);
    seat.shortcuts_active = null;
}

test "client title drag requires the actual first button serial and moves its own window" {
    const seat = try setup();
    defer c.seat_finish(seat);
    seat.active = true;
    seat.inside = true;
    locks_key = false;
    popup = null;
    panel = false;
    under = 0;
    defer under = null;
    menu = false;
    exclusive = null;
    modal = null;
    inside_target = true;
    seat.hover = &surfaces[0];
    seat.x = 10 * 256;
    seat.y = 10 * 256;
    device(0, 0);
    c.seat_button(seat, null, 1, 1, 0x110, c.WL_POINTER_BUTTON_STATE_PRESSED);
    const serial = seat.press_serial;
    try expect(serial != 0 and seat.buttons == 1);
    server.begin_grab.?(&surfaces[1], &slots[9].resource, serial, 0);
    try expect(seat.grab.target == null and seat.press_serial == serial);
    server.begin_grab.?(&surfaces[0], &slots[8].resource, serial +% 1, 0);
    try expect(seat.grab.target == null and seat.press_serial == serial);
    server.begin_grab.?(&surfaces[0], &slots[8].resource, serial, 0);
    try expect(seat.grab.target == &surfaces[0] and seat.press_serial == 0);
    const initial = seat.grab.initial;
    c.seat_motion(seat, null, 2, 30 * 256, 40 * 256);
    try expect(trees[0].node.x == initial.x + 20 - surfaces[0].window.geometry.x);
    try expect(trees[0].node.y == initial.y + 30 - surfaces[0].window.geometry.y);
    c.seat_button(seat, null, 3, 3, 0x110, c.WL_POINTER_BUTTON_STATE_RELEASED);
    try expect(seat.grab.target == null and seat.buttons == 0);
}

test "top floating reach retires the lower cursor but not its keyboard focus" {
    const seat = try setup();
    defer c.seat_finish(seat);
    const saved = trace.event_arguments;
    trace.event_arguments = RimProbe.event;
    defer trace.event_arguments = saved;
    seat.active = true;
    seat.inside = true;
    seat.keymap = 0;
    defer seat.keymap = -1;
    popup = null;
    panel = false;
    menu = false;
    modal = null;
    exclusive = null;
    under = 1;
    defer under = null;
    surfaces[1].owner = null;
    seat.observed |= c.WL_SEAT_CAPABILITY_POINTER;
    device(0, 0);
    device(0, 1);
    RimProbe.outer_reach = true;
    defer RimProbe.outer_reach = false;
    RimProbe.resize_edges = c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT;
    defer RimProbe.resize_edges = 0;
    RimProbe.enabled = false;
    defer RimProbe.enabled = false;
    RimProbe.wire = @splat(0);
    RimProbe.remembered = @splat(0);
    seat.selected = &surfaces[1];
    server.sync_focus.?(seat);
    try expect(seat.hover == &surfaces[1] and seat.focus == &surfaces[1] and seat.cursor.client != null);
    const old_serial = seat.cursor.child_serial;
    RimProbe.enabled = true;
    server.sync_focus.?(seat);
    try expect(seat.hover == null and seat.focus == &surfaces[1] and seat.cursor.client == null);
    try expect(seat.cursor.child_serial != old_serial and seat.cursor.shape == c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_E_RESIZE);
    // Neither a right nor a middle press leaks to the covered client,
    // opens a desktop grab, changes keyboard focus or creates a serial.
    for ([_]u32{ 273, 274 }) |code| {
        RimProbe.button(seat, code, true);
        try expect(seat.band_buttons and seat.grab.target == null and seat.focus == &surfaces[1] and !seat.desktop_grab and seat.press_serial == 0);
        RimProbe.button(seat, code, false);
        try expect(seat.buttons == 0 and !seat.band_buttons);
    }
    // Removing the reach restores the lower client's pointer authority.
    RimProbe.enabled = false;
    server.sync_focus.?(seat);
    try expect(seat.hover == &surfaces[1] and seat.focus == &surfaces[1] and seat.cursor.client != null);
    try expect(seat.cursor.shape == c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_DEFAULT);
    RimProbe.enabled = true;
    // A modal owner blocks its parent even when the frame is topmost.
    modal = 1;
    server.sync_focus.?(seat);
    try expect(seat.hover == &surfaces[1] and seat.cursor.client != null);
    modal = null;
    server.sync_focus.?(seat);
    try expect(seat.hover == null and seat.cursor.client == null);
    RimProbe.button(seat, 272, true);
    try expect(seat.band_buttons and seat.grab.target == &surfaces[0] and seat.grab.edges == c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT);
    try expect(seat.focus == &surfaces[0] and seat.press_serial == 0 and seat.cursor.shape == c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_E_RESIZE);
    RimProbe.enabled = false;
    RimProbe.button(seat, 272, false);
    try expect(!seat.band_buttons and seat.buttons == 0 and seat.hover == &surfaces[1] and seat.cursor.client != null);
    try std.testing.expectEqualDeep([2]usize{ 0, 0 }, RimProbe.wire);
    try std.testing.expectEqualDeep([2]usize{ 0, 0 }, RimProbe.remembered);
}

test "first taskbar middle press closes only the current chip and consumes release" {
    const seat = try setup();
    defer c.seat_finish(seat);
    seat.active = true;
    seat.inside = true;
    seat.keymap = 0;
    defer seat.keymap = -1;
    popup = null;
    exclusive = null;
    modal = null;
    under = null;
    panel = true;
    defer panel = false;
    menu = false;
    defer panel_id = 0;
    surfaces[1].owner = null;
    seat.selected = &surfaces[1];
    server.sync_focus.?(seat);
    const focus_before = seat.focus;
    const selected_before = seat.selected;
    const before = calls.count(.window_close);
    const raises = calls.count(.window_raise);
    const minimizes = calls.count(.window_minimize);
    panel_id = surfaces[0].map_id;
    c.seat_button(seat, null, 0, 1, 0x112, 1);
    try expect(calls.count(.window_close) == before + 1 and last_closed_index == 0);
    try expect(seat.panel_grab and seat.buttons == 1);
    try expect(seat.focus == focus_before and seat.selected == selected_before);
    try expect(calls.count(.window_raise) == raises and calls.count(.window_minimize) == minimizes);
    // The button's release belongs to the panel even if its chip disappears
    // or a different chip is now under the pointer.
    panel_id = surfaces[1].map_id;
    c.seat_button(seat, null, 0, 2, 0x112, 0);
    try expect(calls.count(.window_close) == before + 1 and seat.buttons == 0 and !seat.panel_grab);
    // A chord cannot close a second chip; a stale or modal-blocked id
    // cannot bypass the existing menu's close policy either.
    panel_id = 0;
    c.seat_button(seat, null, 0, 3, 0x111, 1);
    panel_id = surfaces[0].map_id;
    c.seat_button(seat, null, 0, 4, 0x112, 1);
    c.seat_button(seat, null, 0, 5, 0x111, 0);
    c.seat_button(seat, null, 0, 6, 0x112, 0);
    try expect(calls.count(.window_close) == before + 1 and seat.buttons == 0);
    panel_id = 999;
    c.seat_button(seat, null, 0, 7, 0x112, 1);
    c.seat_button(seat, null, 0, 8, 0x112, 0);
    panel_id = surfaces[0].map_id;
    modal = 1;
    c.seat_button(seat, null, 0, 9, 0x112, 1);
    c.seat_button(seat, null, 0, 10, 0x112, 0);
    modal = null;
    try expect(calls.count(.window_close) == before + 1 and seat.buttons == 0);
}

test "physical panel completion alone holds a scoped notification action grant" {
    const seat = try setup();
    defer c.seat_finish(seat);
    seat.active = true;
    seat.inside = true;
    seat.keymap = 0;
    defer seat.keymap = -1;
    popup = null;
    panel = true;
    defer panel = false;
    menu = false;
    modal = null;
    exclusive = null;
    under = null;
    panel_id = 0;
    server.sync_focus.?(seat);
    notification_grants = 0;
    c.seat_button(seat, null, 0, 1, 272, 1); // private/synthetic input
    c.seat_button(seat, null, 0, 2, 272, 0);
    try expect(notification_grants == 0 and !seat.notification_dispatch);
    seat.notification_hardware = true;
    c.seat_button(seat, null, 0, 3, 272, 1);
    try expect(notification_grants == 0 and seat.notification_press);
    c.seat_button(seat, null, 0, 4, 272, 0);
    try expect(notification_grants == 1 and !seat.notification_dispatch and !seat.notification_press);
    c.seat_button(seat, null, 0, 5, 272, 1);
    c.seat_button(seat, null, 0, 6, 273, 1);
    c.seat_button(seat, null, 0, 7, 273, 0);
    c.seat_button(seat, null, 0, 8, 272, 0);
    try expect(notification_grants == 1 and !seat.notification_dispatch and !seat.notification_press);
}


test "wire receipt distinguishes normal Alt release handoff from early switcher acceptance" {
    const Fixture = struct {
        var mods: u32 = 0;
        var len: usize = 0;
        var wire: [128]trace.KeyboardReceipt = undefined;
        // This synthetic bit is independent of SWITCHER_ALT/CTRL.
        const shift_mask: u32 = 0x80;
        fn observe(event: trace.KeyboardReceipt) void {
            if (len >= wire.len) return;
            wire[len] = event;
            len += 1;
        }
        fn modifiers(_: ?*anyopaque, depressed: u32, _: u32, _: u32, _: u32) callconv(.c) void {
            mods = depressed;
        }
        fn held(_: ?*anyopaque) callconv(.c) u32 {
            return mods;
        }
        fn paint(_: ?*anyopaque, _: [*c]const c.struct_desktop_window, _: usize, _: usize, _: usize, _: i32, _: i32, _: [*c]u32) callconv(.c) bool {
            return true;
        }
        fn key(seat: *Seat, code: u32, down: bool) void {
            c.seat_keyboard_events.key.?(seat, null, 0, 1, code, @intFromBool(down));
        }
        fn mod(seat: *Seat, mask: u32) void {
            c.seat_keyboard_events.modifiers.?(seat, null, 0, mask, 0, 0, 0);
        }
        fn enter(slot: usize) ?trace.KeyboardReceipt {
            for (wire[0..len]) |event| if (event.slot == slot and event.opcode == c.WL_KEYBOARD_ENTER) return event;
            return null;
        }
        fn countKey(slot: usize, code: u32, down: bool) usize {
            var count: usize = 0;
            for (wire[0..len]) |event| {
                if (event.slot == slot and event.opcode == c.WL_KEYBOARD_KEY and event.code == code and event.state == @intFromBool(down)) count += 1;
            }
            return count;
        }
    };
    const seat = try setup();
    defer c.seat_finish(seat);
    var host = Host.table;
    host.modifiers = Fixture.modifiers;
    host.switcher_modifiers = Fixture.held;
    host.switcher_navigation = switcherNavigation;
    host.switcher_paint = Fixture.paint;
    server.desktop_input = &host;
    seat.active = true;
    seat.inside = true;
    seat.keymap = std.c.dup(0);
    try expect(seat.keymap >= 0);
    seat.selected = &surfaces[0];
    seat.focus = &surfaces[0];
    seat.hover = &surfaces[0];
    server.head_count = 1;
    server.heads[0].box = .{ .width = 1280, .height = 800 };
    server.heads[0].global = @ptrCast(&opaque_slot);
    surfaces[1].owner = null;
    surfaces[2].lock_head = null;
    surfaces[2].minimized = true;
    surfaces[5].map_id = 0;
    surfaces[0].focus_order = 10;
    surfaces[1].focus_order = 9; // distinct Wayland client, next MRU
    surfaces[2].focus_order = 4;
    popup = null;
    modal = null;
    exclusive = null;
    menu = false;
    panel = false;
    under = 0;
    inside_target = true;
    locks_key = false;
    seat.observed |= c.WL_SEAT_CAPABILITY_KEYBOARD;
    device(1, 0);
    device(1, 1);
    try expect(slots[14].requests != null and slots[15].requests != null);
    const saved = trace.keyboard_receipt;
    defer trace.keyboard_receipt = saved;
    trace.keyboard_receipt = Fixture.observe;
    Fixture.len = 0;
    Fixture.mods = 0;
    shortcut = c.SHORTCUT_NONE;
    Fixture.key(seat, 42, true);
    Fixture.mod(seat, Fixture.shift_mask);
    Fixture.key(seat, 56, true);
    Fixture.mod(seat, c.SWITCHER_ALT | Fixture.shift_mask);
    shortcut = c.SHORTCUT_NEXT;
    Fixture.key(seat, 15, true);
    Fixture.key(seat, 15, false);
    try expect(seat.switcher.count == 3 and seat.focus == &surfaces[0]);
    shortcut = c.SHORTCUT_NONE;
    Fixture.key(seat, 56, false);
    Fixture.mod(seat, Fixture.shift_mask);
    try expect(seat.focus == &surfaces[1]);
    const destination = Fixture.enter(15) orelse return error.MissingDestinationEnter;
    try expect(destination.shift and !destination.alt and !destination.tab);
    try expect(Fixture.countKey(14, 56, true) == 1 and Fixture.countKey(14, 56, false) == 1);
    try expect(Fixture.countKey(14, 15, true) == 0 and Fixture.countKey(15, 15, true) == 0);
    try expect(Fixture.countKey(15, 56, true) == 0 and Fixture.countKey(15, 56, false) == 0);
    var receipt_step: u8 = 0;
    for (Fixture.wire[0..Fixture.len]) |event| {
        if (receipt_step == 0 and event.slot == 14 and event.opcode == c.WL_KEYBOARD_KEY and event.code == 56 and event.state == 0) receipt_step = 1
        else if (receipt_step == 1 and event.slot == 14 and event.opcode == c.WL_KEYBOARD_MODIFIERS and event.depressed == Fixture.shift_mask) receipt_step = 2
        else if (receipt_step == 2 and event.slot == 14 and event.opcode == c.WL_KEYBOARD_LEAVE) receipt_step = 3
        else if (receipt_step == 3 and event.slot == 15 and event.opcode == c.WL_KEYBOARD_ENTER) receipt_step = 4
        else if (receipt_step == 4 and event.slot == 15 and event.opcode == c.WL_KEYBOARD_MODIFIERS and event.depressed == Fixture.shift_mask) receipt_step = 5;
    }
    try expect(receipt_step == 5);
    Fixture.key(seat, 42, false);
    Fixture.mod(seat, 0);
    try expect(Fixture.countKey(15, 42, false) == 1 and seat.keys.size == 0);

    // Observed current behavior, not a proposed policy: accepting Return
    // while Alt is held hands the already-delivered Alt to the next client.
    // This fixture exposes the distinction; never suppress just the release.
    Fixture.len = 0;
    surfaces[1].focus_order = 11;
    shortcut = c.SHORTCUT_NONE;
    Fixture.key(seat, 56, true);
    Fixture.mod(seat, c.SWITCHER_ALT);
    shortcut = c.SHORTCUT_NEXT;
    Fixture.key(seat, 15, true);
    Fixture.key(seat, 15, false);
    try expect(seat.switcher.count == 3);
    shortcut = c.SHORTCUT_NONE;
    Fixture.key(seat, 28, true);
    Fixture.key(seat, 28, false);
    try expect(seat.focus == &surfaces[0]);
    const early = Fixture.enter(14) orelse return error.MissingEarlyEnter;
    try expect(early.alt and !early.tab);
    Fixture.key(seat, 56, false);
    Fixture.mod(seat, 0);
    try expect(Fixture.countKey(14, 56, false) == 1 and seat.keys.size == 0);

    // Escape cancellation keeps the origin's real modifier pair and never
    // enters the selected card. A parent keyboard leave also retires it.
    Fixture.len = 0;
    Fixture.key(seat, 56, true);
    Fixture.mod(seat, c.SWITCHER_ALT);
    shortcut = c.SHORTCUT_NEXT;
    Fixture.key(seat, 15, true);
    Fixture.key(seat, 15, false);
    shortcut = c.SHORTCUT_NONE;
    Fixture.key(seat, 1, true);
    Fixture.key(seat, 1, false);
    Fixture.key(seat, 56, false);
    Fixture.mod(seat, 0);
    try expect(seat.focus == &surfaces[0] and Fixture.enter(15) == null);
    try expect(Fixture.countKey(14, 56, true) == 1 and Fixture.countKey(14, 56, false) == 1);
    Fixture.key(seat, 56, true);
    Fixture.mod(seat, c.SWITCHER_ALT);
    shortcut = c.SHORTCUT_NEXT;
    Fixture.key(seat, 15, true);
    try expect(seat.switcher.count == 3);
    c.seat_keyboard_events.leave.?(seat, null, 0, null);
    try expect(seat.switcher.count == 0 and seat.keys.size == 0 and seat.focus == null and Fixture.enter(15) == null);
    shortcut = c.SHORTCUT_NONE;
}

test "an automatic tile's edge holds its divider, never the window's own resize" {
    const seat = try setup();
    defer c.seat_finish(seat);
    seat.active = true;
    locks_key = false;
    seat.inside = true;
    popup = null;
    panel = false;
    under = 0;
    defer under = null;
    menu = false;
    exclusive = null;
    modal = null;
    inside_target = true;
    surfaces[0].automatic_box = .{ .width = 388, .height = 584 };
    const binding = &slots[8].resource;
    const edge = c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT;
    seat.x = 10 * 256;
    seat.y = 10 * 256;
    const End = enum { refused, release, tile_lost, window_gone };
    for (std.enums.values(End), 200..) |how, press| {
        errdefer std.debug.print("{t}\n", .{how});
        divider_allowed = how != .refused;
        divider_steps = 0;
        divider_ends = 0;
        seat.hover = &surfaces[0];
        seat.buttons = 1;
        seat.press_serial = @intCast(press);
        seat.press_x = seat.x;
        seat.press_y = seat.y;
        server.begin_grab.?(&surfaces[0], binding, @intCast(press), edge);
        try expect((seat.grab.target != null) == (how != .refused) and seat.grab.divider == (how != .refused));
        if (how == .refused) continue;
        try expect(seat.grab.edges == edge and !seat.grab.restore_mode);
        c.seat_motion(seat, null, 1, seat.x + 20 * 256, seat.y);
        try expect(divider_steps >= 2 and seat.grab.requested.width == 0);
        switch (how) {
            .refused => unreachable,
            .release => c.seat_button(seat, null, 2, 2, 272, c.WL_POINTER_BUTTON_STATE_RELEASED),
            .tile_lost => {
                divider_held = false;
                c.seat_motion(seat, null, 3, seat.x + 256, seat.y);
            },
            .window_gone => server.forget_grab.?(seat, &surfaces[0]),
        }
        try expect(divider_ends == 1 and divider_cancelled == (how != .release) and seat.grab.target == null);
        seat.buttons = 0;
    }
    surfaces[0].automatic_box = .{};
}

test "automatic divider accepts the physical Super quadrant and painted rim without a client serial" {
    const seat = try setup();
    defer c.seat_finish(seat);
    seat.active = true;
    seat.inside = true;
    locks_key = false;
    popup = null;
    panel = false;
    under = 0;
    defer under = null;
    menu = false;
    exclusive = null;
    modal = null;
    inside_target = true;
    move_modifier = true;
    defer move_modifier = false;
    seat.hover = &surfaces[0];
    seat.x = 10 * 256;
    seat.y = 10 * 256;
    surfaces[0].automatic_box = .{ .width = 388, .height = 584 };
    divider_allowed = true;
    divider_ends = 0;
    RimProbe.button(seat, 0x111, true);
    try expect(!seat.band_buttons and !seat.grab.divider);
    RimProbe.button(seat, 0x111, false);
    seat.hover = &surfaces[0];
    seat.notification_hardware = true;
    RimProbe.button(seat, 0x111, true);
    seat.notification_hardware = false;
    try expect(seat.band_buttons and seat.buttons == 1 and seat.press_serial == 0);
    try expect(seat.grab.divider and seat.grab.peer == null and seat.grab.edges == c.XDG_TOPLEVEL_RESIZE_EDGE_TOP_LEFT);
    RimProbe.button(seat, 0x111, false);
    try expect(!seat.band_buttons and seat.buttons == 0 and divider_ends == 1 and !divider_cancelled);

    under = null;
    seat.hover = null;
    RimProbe.enabled = true;
    defer RimProbe.enabled = false;
    RimProbe.resize_edges = c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT;
    defer RimProbe.resize_edges = 0;
    RimProbe.button(seat, 272, true);
    try expect(seat.band_buttons and seat.grab.divider and seat.grab.peer == null and seat.press_serial == 0);
    try expect(seat.grab.edges == RimProbe.resize_edges);
    RimProbe.button(seat, 272, false);
    try expect(!seat.band_buttons and seat.buttons == 0 and divider_ends == 2 and !divider_cancelled);
}

test "a taskbar preview shows and focuses only this workspace's windows while the shell owns the input" {
    const seat = try setup();
    defer c.seat_finish(seat);
    popup = null;
    exclusive = null;
    modal = null;
    under = null;
    panel = false;
    menu = false;
    seat.active = true;
    // A client has the keyboard: the desktop does not have to.
    seat.desktop_focus = false;
    seat.keymap = 0;
    defer seat.keymap = -1;
    server.workspace_enabled = true;
    server.workspace_id = 1;
    surfaces[0].workspace_id = 1;
    surfaces[0].minimized = true;
    surfaces[1].owner = null;
    surfaces[1].workspace_id = 2;
    const id = surfaces[0].map_id;
    var width: c_int = 0;
    var height: c_int = 0;
    try expect(c.desktop_chip_preview_source(&server, id, &width, &height) and width > 0 and height > 0);
    try expect(!c.desktop_chip_preview_source(&server, surfaces[1].map_id, &width, &height));
    try expect(!c.desktop_chip_preview_source(&server, 0, &width, &height));
    const Owner = enum { capture, drag, switcher, popup, held };
    for (std.enums.values(Owner)) |owner| {
        errdefer std.debug.print("{t}\n", .{owner});
        switch (owner) {
            .capture => server.capture_suspended = true,
            .drag => seat.grab.target = &surfaces[2],
            .switcher => seat.switcher.count = 1,
            .popup => popup = 4,
            .held => seat.buttons = 1,
        }
        // A held button only delays the focus.
        try expect(c.desktop_chip_preview_source(&server, id, &width, &height) == (owner == .held));
        try expect(!c.desktop_chip_preview_activate(&server, id) and surfaces[0].minimized);
        server.capture_suspended = false;
        seat.grab.target = null;
        seat.switcher.count = 0;
        popup = null;
        seat.buttons = 0;
    }
    try expect(c.desktop_chip_preview_activate(&server, id));
    try expect(!surfaces[0].minimized and seat.selected == &surfaces[0]);
    // Again on the focused window: unlike its chip, never a minimize.
    try expect(c.desktop_chip_preview_activate(&server, id) and !surfaces[0].minimized);
}
