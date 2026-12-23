// Replays one long pseudo-random session through the seat. Every protocol
// event, collaborator call and the resulting seat state feed a trace hash.
// The expected hash was recorded from the original seat.c at 49a3a2cd.
const std = @import("std");
const c = @import("native_scene");
const expect = std.testing.expect;
const Surface = c.struct_surface;
const Seat = c.struct_seat;
const Server = c.struct_server;
const Resource = [*c]c.struct_wl_resource;
const Fixed = c.wl_fixed_t;
const recorded: u64 = 3527015917244311572;

var hash: u64 = 0;
var calls: std.EnumArray(Call, usize) = .initFill(0);
const Call = enum {
    event,
    post_error,
    serial,
    proxy,
    listen,
    destroy_proxy,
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

fn log(call: Call, values: anytype) void {
    calls.getPtr(call).* += 1;
    var state = std.hash.Wyhash.init(hash);
    state.update(@tagName(call));
    inline for (values) |value| {
        const word: i64 = switch (@typeInfo(@TypeOf(value))) {
            .bool => @intFromBool(value),
            .float => @bitCast(@as(f64, value)),
            else => @intCast(value),
        };
        state.update(std.mem.asBytes(&word));
    }
    hash = state.final();
}

var server: Server = undefined;
var surfaces: [6]Surface = undefined;
var trees: [6]c.struct_rediwm_tree = undefined;
var buffers: [6]c.struct_rediwm_buffer = undefined;
var layer: c.struct_layer = undefined;
var clients: [2]u64 align(16) = undefined;
var proxies: [4]u64 align(16) = undefined;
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

const Slot = struct { resource: c.struct_wl_resource = .{}, requests: ?*const anyopaque = null, data: ?*anyopaque = null, gone: c.wl_resource_destroy_func_t = null, version: c_int = 0 };
var slots: [32]Slot = undefined;
fn slotOf(resource: Resource) *Slot {
    const inner: *c.struct_wl_resource = resource;
    return @fieldParentPtr("resource", inner);
}
fn number(resource: Resource) i64 {
    return @intCast((@intFromPtr(slotOf(resource)) - @intFromPtr(&slots)) / @sizeOf(Slot));
}
export fn wl_resource_create(client: ?*c.struct_wl_client, _: [*c]const c.struct_wl_interface, version: c_int, id: u32) Resource {
    slots[id] = .{ .version = version };
    slots[id].resource.client = client;
    return &slots[id].resource;
}
export fn wl_resource_set_implementation(resource: Resource, requests: ?*const anyopaque, data: ?*anyopaque, gone: c.wl_resource_destroy_func_t) void {
    const slot = slotOf(resource);
    slot.requests = requests;
    slot.data = data;
    slot.gone = gone;
}
export fn wl_resource_get_user_data(resource: Resource) ?*anyopaque {
    return slotOf(resource).data;
}
export fn wl_resource_get_version(resource: Resource) c_int {
    return slotOf(resource).version;
}
export fn wl_resource_get_client(resource: Resource) ?*c.struct_wl_client {
    return resource.*.client;
}
export fn wl_resource_get_link(resource: Resource) [*c]c.struct_wl_list {
    return &resource.*.link;
}
export fn wl_resource_from_link(link: [*c]c.struct_wl_list) Resource {
    const inner: *c.struct_wl_list = link;
    const resource: *c.struct_wl_resource = @fieldParentPtr("link", inner);
    return resource;
}
export fn wl_resource_destroy(resource: Resource) void {
    if (slotOf(resource).gone) |gone| gone(resource);
    slotOf(resource).* = .{};
}
export fn wl_client_post_no_memory(_: ?*c.struct_wl_client) void {}
export fn wl_resource_post_event(resource: Resource, opcode: u32, ...) void {
    log(.event, .{ number(resource), opcode });
}
export fn wl_resource_post_error(resource: Resource, code: u32, _: [*c]const u8, ...) void {
    log(.post_error, .{ number(resource), code });
}
var bind: c.wl_global_bind_func_t = null;
export fn wl_global_create(_: ?*c.struct_wl_display, _: [*c]const c.struct_wl_interface, version: c_int, _: ?*anyopaque, callback: c.wl_global_bind_func_t) ?*c.struct_wl_global {
    log(.serial, .{version});
    bind = callback;
    return @ptrCast(&opaque_slot);
}
var next_serial: u32 = 0;
export fn wl_display_next_serial(_: ?*c.struct_wl_display) u32 {
    next_serial += 1;
    log(.serial, .{next_serial});
    return next_serial;
}

const Proxy = ?*c.struct_wl_proxy;
var seat_events: ?*const c.struct_wl_seat_listener = null;
fn proxyIndex(proxy: Proxy) usize {
    return (@intFromPtr(proxy) - @intFromPtr(&proxies)) / 8;
}
export fn wl_proxy_marshal_flags(proxy: Proxy, opcode: u32, interface: ?*const c.struct_wl_interface, version: u32, flags: u32, ...) Proxy {
    log(.proxy, .{ opcode, version, flags });
    _ = proxy;
    if (interface == &c.wl_seat_interface) return @ptrCast(&proxies[1]);
    if (interface == &c.wl_pointer_interface) return @ptrCast(&proxies[2]);
    if (interface == &c.wl_keyboard_interface) return @ptrCast(&proxies[3]);
    return null;
}
export fn wl_proxy_add_listener(proxy: Proxy, events: ?*const anyopaque, _: ?*anyopaque) c_int {
    log(.listen, .{proxyIndex(proxy)});
    if (proxyIndex(proxy) == 1) seat_events = @ptrCast(@alignCast(events));
    return 0;
}
export fn wl_proxy_destroy(proxy: Proxy) void {
    log(.destroy_proxy, .{proxyIndex(proxy)});
}
var proxy_version: u32 = 9;
export fn wl_proxy_get_version(_: Proxy) u32 {
    return proxy_version;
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
export fn window_bounds(surface: [*c]Surface) c.struct_rediwm_snap {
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
    slots = @splat(.{});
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
    bind.?(@ptrCast(&clients[0]), seat, 3, 8);
    bind.?(@ptrCast(&clients[1]), seat, 9, 9);
    c.seat_bind_parent(seat, @ptrCast(&proxies[0]), 44, 7);
    return seat;
}

const Bindings = c.struct_wl_seat_interface;
fn device(kind: usize, client: usize) void {
    const binding = &slots[8 + client];
    const requests: *const Bindings = @ptrCast(@alignCast(binding.requests.?));
    const id: u32 = @intCast(12 + kind * 2 + client);
    if (slots[id].requests != null) return wl_resource_destroy(&slots[id].resource);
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
        proxy_version = if (random.boolean()) 9 else 2;
        seat_events.?.capabilities.?(seat, @ptrCast(&proxies[1]), flags);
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
    hash = 0;
    const seat = try setup();
    const requests: *const Bindings = @ptrCast(@alignCast(slots[8].requests.?));
    requests.get_keyboard.?(slots[8].resource.client, &slots[8].resource, 30);
    requests.get_touch.?(slots[8].resource.client, &slots[8].resource, 30);
    try expect(calls.get(.post_error) == 2 and slots[30].requests == null);
    seat_events.?.capabilities.?(seat, @ptrCast(&proxies[1]), 7);
    requests.get_touch.?(slots[8].resource.client, &slots[8].resource, 30);
    var prng = std.Random.DefaultPrng.init(541);
    for (0..40_000) |_| {
        step(seat, prng.random());
        record(seat);
    }
    c.seat_remove_parent(seat, 45);
    try expect(seat.parent != null);
    for (12..16) |i| if (slots[i].requests != null) wl_resource_destroy(&slots[i].resource);
    c.seat_finish(seat);
    // The session must have exercised every collaborator.
    for (std.enums.values(Call)) |call| {
        if (calls.get(call) == 0) {
            std.debug.print("never reached: {t}\n", .{call});
            return error.IncompleteSession;
        }
    }
    try std.testing.expectEqual(recorded, hash);
}
