// Replays one long pseudo-random session through the seat. Every protocol
// event, collaborator call and the resulting seat state feed a trace hash.
// The expected hash was recorded from the original seat.c at 49a3a2cd.
const std = @import("std");
const c = @import("native_scene");
const trace = @import("trace.zig");
const expect = std.testing.expect;
const Surface = c.struct_surface;
const Seat = c.struct_seat;
const Server = c.struct_server;
const Resource = trace.Resource;
const Fixed = c.wl_fixed_t;
const recorded: u64 = 12530981220707638625;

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
var panel = false;
var locks_key = false;
var serial_ok = true;
var shortcut: c_int = 0;
var panel_id: u64 = 0;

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
export fn idle_init(_: *Seat) bool {
    return true;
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
export fn pointer_sync(_: *Seat) void {
    log(.pointer_sync, .{});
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
export fn cursor_focus(_: *c.struct_cursor, surface: [*c]Surface, serial: u32) void {
    log(.cursor_focus, .{ index(surface), serial });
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
    log(.remember, .{ number(resource), serial });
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
var menu_draws: usize = 0;
var menu_hides: usize = 0;
export fn desktop_window_menu_draw(_: *Server) bool {
    menu_draws += 1;
    return true;
}
export fn desktop_window_menu_hide(_: *Server) void {
    menu_hides += 1;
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
export fn window_close(surface: [*c]Surface) void {
    log(.window_close, .{index(surface)});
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
}
export fn window_raise(surface: [*c]Surface) void {
    log(.window_raise, .{index(surface)});
}
export fn window_refresh(_: *Server) void {
    log(.window_refresh, .{});
}
export fn window_resize(surface: [*c]Surface, box: c.struct_rediwm_snap, edges: u32, active: bool) void {
    log(.window_resize, .{ index(surface), box.x, box.y, box.width, box.height, edges, active });
}

const Host = struct {
    fn blur(_: ?*anyopaque) callconv(.c) void {
        log(.host_blur, .{});
    }
    fn button(_: ?*anyopaque, code: u32, pressed: bool) callconv(.c) void {
        log(.host_button, .{ code, pressed });
    }
    fn key(_: ?*anyopaque, code: u32, pressed: bool) callconv(.c) void {
        log(.host_key, .{ code, pressed });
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
    fn menuOpen(_: ?*anyopaque) callconv(.c) bool {
        return menu;
    }
    fn shortcutFor(_: ?*anyopaque, _: u32) callconv(.c) c_int {
        return shortcut;
    }
    fn panelButton(_: ?*anyopaque, code: u32, pressed: bool) callconv(.c) u64 {
        log(.host_panel, .{ code, pressed });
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
    seat.inhibited = true;
    try expect(!c.desktop_emoji_valid(&isolated_server, &current));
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

test "native menu fences pointer serial, map identity and consumes opener" {
    const Fixture = struct {
        fn paint(_: ?*anyopaque, _: [*c]const c.struct_window_menu, _: [*c]u32) callconv(.c) bool {
            return true;
        }
    };
    const seat = try setup();
    defer c.seat_finish(seat);
    var host = Host.table;
    host.window_menu_paint = Fixture.paint;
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
    server.head_count = 1;
    server.heads[0].box = .{ .x = -500, .width = 800, .height = 600 };
    server.heads[0].usable = server.heads[0].box;
    surfaces[0].phase = c.ACKED;
    trees[0].node.x = -300;
    surfaces[0].visual.box = .{ .x = -300, .width = 400, .height = 350 };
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
    menu_draws = 0;
    menu_hides = 0;
    toggle_modes = 0;
    const client = slots[8].resource.client;
    const binding = &slots[8].resource;
    const request = server.show_window_menu.?;
    request(&surfaces[0], client, binding, 41, 20, 20);
    request(&surfaces[0], client, &slots[9].resource, 42, 20, 20);
    request(&surfaces[0], client, binding, 42, 9999, 20);
    serial_ok = false;
    request(&surfaces[0], client, binding, 42, 20, 20);
    try expect(server.window_menu.count == 0 and menu_draws == 0);
    serial_ok = true;
    // Touch-emulated serials and ordinary keyboard serials do not open it.
    seat.menu_press_serial = 0;
    request(&surfaces[0], client, binding, 42, 20, 20);
    try expect(server.window_menu.count == 0);
    seat.menu_press_serial = 42;
    request(&surfaces[0], client, binding, 42, 20, 20);
    try expect(server.window_menu.count == 3 and server.window_menu.box.x == -280 and server.window_menu.box.y == 25);
    try expect(seat.menu_grab and seat.press_serial == 0 and seat.focus == &surfaces[0] and seat.hover == null);
    c.seat_button(seat, null, 0, 1, 273, c.WL_POINTER_BUTTON_STATE_RELEASED);
    try expect(server.window_menu.count == 3 and !seat.menu_grab and toggle_modes == 0);
    c.seat_motion(seat, null, 2, c.wl_fixed_from_int(-270), c.wl_fixed_from_int(40));
    try expect(server.window_menu.selected == 0 and menu_draws == 2);
    c.seat_motion(seat, null, 3, c.wl_fixed_from_int(-270), c.wl_fixed_from_int(40));
    try expect(menu_draws == 2);
    c.seat_button(seat, null, 0, 4, 272, c.WL_POINTER_BUTTON_STATE_PRESSED);
    c.seat_button(seat, null, 0, 5, 272, c.WL_POINTER_BUTTON_STATE_RELEASED);
    try expect(server.window_menu.count == 0 and toggle_modes == 1 and menu_hides == 1);
    request(&surfaces[0], client, binding, 42, 20, 20);
    try expect(server.window_menu.count == 0);
    seat.observed |= c.WL_SEAT_CAPABILITY_POINTER;
    device(0, 0);
    c.seat_button(seat, null, 0, 6, 273, c.WL_POINTER_BUTTON_STATE_PRESSED);
    const open_press = seat.press_serial;
    c.seat_button(seat, null, 0, 7, 273, c.WL_POINTER_BUTTON_STATE_RELEASED);
    try expect(open_press != 0 and seat.menu_release_target == surfaces[0].map_id and seat.menu_release_press_serial == open_press);
    const completed_click = seat.menu_release_serial;
    try expect(completed_click != 0);
    request(&surfaces[0], client, binding, completed_click, 20, 20);
    try expect(server.window_menu.count == 3 and seat.menu_release_serial == 0);
    c.seat_keyboard_events.key.?(seat, null, 0, 6, 1, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    c.seat_keyboard_events.key.?(seat, null, 0, 7, 1, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(server.window_menu.count == 0 and seat.keys.size == 0 and menu_hides == 2);
    seat.menu_release_target = surfaces[0].map_id;
    seat.menu_release_serial = 56;
    request(&surfaces[0], client, binding, 56, 20, 20);
    try expect(server.window_menu_valid.?(&server));
    surfaces[0].map_id = 99;
    try expect(!server.window_menu_valid.?(&server));
    server.sync_focus.?(seat);
    try expect(server.window_menu.count == 0 and menu_hides == 3);
    seat.menu_release_target = surfaces[0].map_id;
    seat.menu_release_serial = 57;
    server.locker = &server.guard;
    request(&surfaces[0], client, binding, 57, 20, 20);
    try expect(server.window_menu.count == 0);
    server.locker = null;
    request(&surfaces[0], client, binding, 57, 20, 20);
    try expect(server.window_menu.count == 3);
    try expect(!c.seat_touch_focus(seat, &surfaces[0]));
    try expect(server.window_menu.count == 0);
    surfaces[0].fullscreen = true;
    seat.menu_release_target = surfaces[0].map_id;
    seat.menu_release_serial = 58;
    request(&surfaces[0], client, binding, 58, 20, 20);
    try expect(server.window_menu.count == 3 and server.window_menu.actions[0] == 5);
    c.seat_keyboard_events.key.?(seat, null, 0, 8, 108, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    c.seat_keyboard_events.key.?(seat, null, 0, 9, 108, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    c.seat_keyboard_events.key.?(seat, null, 0, 10, 28, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    c.seat_keyboard_events.key.?(seat, null, 0, 11, 28, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(server.window_menu.count == 0 and toggle_modes == 2 and last_fullscreen);
    surfaces[0].fullscreen = false;
    surfaces[0].maximized = true;
    seat.menu_release_target = surfaces[0].map_id;
    seat.menu_release_serial = 59;
    request(&surfaces[0], client, binding, 59, 20, 20);
    try expect(server.window_menu.count == 3 and server.window_menu.actions[0] == 2);
    // Two down presses select Minimize, not a shortcut on the client.
    for (0..2) |_| {
        c.seat_keyboard_events.key.?(seat, null, 0, 12, 108, c.WL_KEYBOARD_KEY_STATE_PRESSED);
        c.seat_keyboard_events.key.?(seat, null, 0, 13, 108, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    }
    c.seat_keyboard_events.key.?(seat, null, 0, 14, 28, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    c.seat_keyboard_events.key.?(seat, null, 0, 15, 28, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(server.window_menu.count == 0 and surfaces[0].minimized);
    seat.keymap = -1;
}
