// Runs the X11 window manager between a fake X server and a small model of
// the scene. Requests, replies, map order and ownership enter the trace, and
// each session must free everything. The expected hash was recorded from
// xwm.c at 49a3a2cd.
const std = @import("std");
const c = @import("native_scene");
const trace = @import("trace.zig");
const expect = std.testing.expect;
const Surface = c.struct_surface;
const Resource = trace.Resource;
const slots = &trace.slots;
// Since then, map and unmap events that a client sent itself are ignored. The
// port gave 3511381950598067715, and still does if they are not.
const recorded: u64 = 13897098749227155698;

const calls = trace.Log(enum { session, init, failed, ready, client, client_error, timer, watch, check, settings, display, selections, change, attributes, property, configure, window, map, focus, close, node, owner, unparent, changed, repaint, map_content, position, association, forget, hangup, expired });
const log = calls.log;

var prng: std.Random.DefaultPrng = undefined;
fn below(limit: u32) u32 {
    return prng.random().uintLessThan(u32, limit);
}
fn chance(one_in: u32) bool {
    return below(one_in) == 0;
}
fn digest(bytes: []const u8) u32 {
    return @truncate(std.hash.Wyhash.hash(3, bytes));
}
var trouble: u32 = 1000;
var word: [4]u64 align(16) = undefined;

// Every allocation of the module passes here, also those of libc for it.
var allocations: isize = 0;
extern fn __libc_malloc(size: usize) ?*anyopaque;
extern fn __libc_calloc(count: usize, size: usize) ?*anyopaque;
extern fn __libc_realloc(memory: ?*anyopaque, size: usize) ?*anyopaque;
extern fn __libc_free(memory: ?*anyopaque) void;
export fn malloc(size: usize) ?*anyopaque {
    allocations += 1;
    return __libc_malloc(size);
}
export fn calloc(count: usize, size: usize) ?*anyopaque {
    allocations += 1;
    return __libc_calloc(count, size);
}
export fn realloc(memory: ?*anyopaque, size: usize) ?*anyopaque {
    if (memory == null) allocations += 1;
    return __libc_realloc(memory, size);
}
export fn free(memory: ?*anyopaque) void {
    if (memory != null) allocations -= 1;
    __libc_free(memory);
}

// The X server.
const legacy_names = 7;
const names = [_][]const u8{ "WL_SURFACE_SERIAL", "WM_PROTOCOLS", "WM_DELETE_WINDOW", "_NET_WM_STATE", "_NET_WM_STATE_MODAL", "WM_S0", "_NET_WM_CM_S0", "_NET_WM_STATE_FULLSCREEN", "_NET_WM_STATE_MAXIMIZED_HORZ", "_NET_WM_STATE_MAXIMIZED_VERT", "_NET_SUPPORTED", "_NET_SUPPORTING_WM_CHECK", "_NET_WM_NAME", "UTF8_STRING", "_NET_WM_PID", "_MOTIF_WM_HINTS", "WM_STATE", "WM_CHANGE_STATE", "_NET_WM_MOVERESIZE", "_NET_WM_STATE_HIDDEN", "_NET_WM_STATE_DEMANDS_ATTENTION", "_NET_ACTIVE_WINDOW" };
const fullscreen_atom = first_atom + legacy_names;
const pid_atom = first_atom + names.len - 8;
const motif_atom = pid_atom + 1;
const wm_state_atom = motif_atom + 1;
const change_state_atom = wm_state_atom + 1;
const move_resize_atom = change_state_atom + 1;
const hidden_atom = move_resize_atom + 1;
const attention_atom = hidden_atom + 1;
const active_atom = attention_atom + 1;
const horizontal_atom = fullscreen_atom + 1;
const vertical_atom = fullscreen_atom + 2;
const supported_atom = fullscreen_atom + 3;
const supporting_atom = fullscreen_atom + 4;
const name_atom = fullscreen_atom + 5;
const utf8_atom = fullscreen_atom + 6;
var mode_fixture = false;
var mode_values: [16]u32 = undefined;
var mode_count: usize = 0;
var fixture_config: c.xcb_configure_window_value_list_t = .{};
var fixture_sequence: u32 = 0;
var fixture_configures: usize = 0;
var fixture_synthetic: usize = 0;
var fixture_synthetic_event: c.xcb_configure_notify_event_t = .{};
var fixture_supported: [11]u32 = undefined;
var fixture_support_count: usize = 0;
var fixture_check_count: usize = 0;
var fixture_named = false;
var fixture_wm_states: [16]u32 = undefined;
var fixture_wm_count: usize = 0;
var fixture_map_count: usize = 0;
var fixture_normal_hints: ?[18]u32 = null;
var fixture_wm_hints: ?[9]u32 = null;
var fixture_pid: ?u32 = null;
const first_atom = 100;
const serial_atom = first_atom;
const state_atom = first_atom + 3;
const modal_atom = first_atom + 4;
const root = 30;
const window_count = 6;
var missing_atom: usize = 99;
var broken = false;
var pending: [4][36]u8 align(8) = undefined;
var pending_count: usize = 0;
var asked: struct { atom: u32, window: u32 } = undefined;
const cookie_only = std.mem.zeroes(c.xcb_void_cookie_t);
const Connection = ?*c.xcb_connection_t;

export fn xcb_connect_to_fd(fd: c_int, auth: ?*anyopaque) Connection {
    log(.client, .{ fd >= 0, auth != null });
    _ = std.c.close(fd);
    broken = !mode_fixture and chance(20);
    return @ptrCast(&word);
}
export fn xcb_disconnect(_: Connection) void {
    log(.client, .{});
}
export fn xcb_connection_has_error(_: Connection) c_int {
    return @intFromBool(broken);
}
export fn xcb_get_file_descriptor(_: Connection) c_int {
    return 7;
}
export fn xcb_get_setup(_: Connection) *const anyopaque {
    return &word;
}
var screen: c.xcb_screen_t = .{ .root = root };
export fn xcb_setup_roots_iterator(_: *const anyopaque) c.xcb_screen_iterator_t {
    return .{ .data = &screen, .rem = 1 };
}
export fn xcb_flush(_: Connection) c_int {
    trace.mix("flush", .{});
    return 1;
}
export fn xcb_generate_id(_: Connection) u32 {
    return 900;
}
export fn xcb_intern_atom(_: Connection, only: u8, length: u16, name: [*]const u8) c.xcb_intern_atom_cookie_t {
    for (names, 0..) |known, i| if (std.mem.eql(u8, known, name[0..length])) {
        // Keep the C-port replay hash for original traffic. The new EWMH
        // atom registration is independently asserted in the mode fixture.
        if (i < legacy_names or mode_fixture) trace.mix("intern", .{ i, only });
        return .{ .sequence = @intCast(i) };
    };
    unreachable;
}
export fn xcb_intern_atom_reply(_: Connection, cookie: c.xcb_intern_atom_cookie_t, _: ?*anyopaque) ?*c.xcb_intern_atom_reply_t {
    if (cookie.sequence == missing_atom) return null;
    const reply: *c.xcb_intern_atom_reply_t = @ptrCast(@alignCast(malloc(@sizeOf(c.xcb_intern_atom_reply_t)).?));
    reply.* = .{ .atom = first_atom + cookie.sequence };
    return reply;
}
export fn xcb_change_window_attributes(_: Connection, window: u32, mask: u32, values: *const u32) c.xcb_void_cookie_t {
    log(.attributes, .{ window, mask, values.* });
    return cookie_only;
}
export fn xcb_composite_redirect_subwindows(_: Connection, window: u32, update: u8) c.xcb_void_cookie_t {
    log(.window, .{ window, update });
    return cookie_only;
}
export fn xcb_create_window(_: Connection, depth: u8, id: u32, parent: u32, x: i16, y: i16, width: u16, height: u16, border: u16, class: u16, visual: u32, mask: u32, values: ?*const u32) c.xcb_void_cookie_t {
    log(.window, .{ depth, id, parent, x, y, width, height, border, class, visual, mask, values != null });
    return cookie_only;
}
export fn xcb_set_selection_owner(_: Connection, owner: u32, selection: u32, time: u32) c.xcb_void_cookie_t {
    log(.window, .{ owner, selection, time });
    return cookie_only;
}
export fn xcb_kill_client(_: Connection, window: u32) c.xcb_void_cookie_t {
    log(.close, .{window});
    return .{};
}
export fn xcb_map_window(_: Connection, window: u32) c.xcb_void_cookie_t {
    if (mode_fixture) fixture_map_count += 1;
    log(.map, .{window});
    return cookie_only;
}
export fn xcb_configure_window(_: Connection, window: u32, mask: u16, values: *const u32) c.xcb_void_cookie_t {
    log(.configure, .{ window, mask, values.* });
    return cookie_only;
}
export fn xcb_configure_window_aux(_: Connection, window: u32, mask: u16, values: *const c.xcb_configure_window_value_list_t) c.xcb_void_cookie_t {
    log(.configure, .{ window, mask, values.x, values.y, values.width, values.height, values.stack_mode });
    if (mode_fixture) {
        fixture_configures += 1;
        fixture_sequence +%= 1;
        fixture_config = values.*;
        return .{ .sequence = fixture_sequence };
    }
    return cookie_only;
}
export fn xcb_set_input_focus(_: Connection, revert: u8, window: u32, time: u32) c.xcb_void_cookie_t {
    log(.focus, .{ revert, window, time });
    return cookie_only;
}
export fn xcb_send_event(_: Connection, propagate: u8, target: u32, mask: u32, event: *const [32]u8) c.xcb_void_cookie_t {
    log(.close, .{ propagate, target, mask, digest(event) });
    if (mode_fixture and mask == c.XCB_EVENT_MASK_STRUCTURE_NOTIFY and event[0] == c.XCB_CONFIGURE_NOTIFY) {
        fixture_synthetic += 1;
        fixture_synthetic_event = std.mem.bytesToValue(c.xcb_configure_notify_event_t, event[0..@sizeOf(c.xcb_configure_notify_event_t)]);
    }
    return cookie_only;
}
export fn xcb_change_property(_: Connection, mode: u8, window: u32, property: u32, kind: u32, format: u8, count: u32, data: ?*const anyopaque) c.xcb_void_cookie_t {
    if (property == supported_atom or property == supporting_atom or property == name_atom) {
        if (mode_fixture) {
            if (property == supported_atom and window == root and kind == c.XCB_ATOM_ATOM and format == 32 and count == fixture_supported.len) {
                @memcpy(&fixture_supported, @as([*]const u32, @ptrCast(@alignCast(data.?)))[0..count]);
                fixture_support_count = count;
            }
            if (property == supporting_atom and (window == root or window == 900) and kind == c.XCB_ATOM_WINDOW and format == 32 and count == 1 and @as(*const u32, @ptrCast(@alignCast(data.?))).* == 900) fixture_check_count += 1;
            if (property == name_atom and window == 900 and kind == utf8_atom and format == 8 and count == 6 and std.mem.eql(u8, @as([*]const u8, @ptrCast(data.?))[0..count], "RediWM")) fixture_named = true;
        }
        return cookie_only;
    }
    // WM_STATE is asserted by the deterministic EWMH test, independently
    // of the historical C-port replay hash.
    if (property == wm_state_atom) {
        if (mode_fixture) {
            std.debug.assert(window == 1 and kind == wm_state_atom and format == 32 and mode == c.XCB_PROP_MODE_REPLACE and count == 2);
            const words: [*]const u32 = @ptrCast(@alignCast(data.?));
            std.debug.assert(words[1] == c.XCB_NONE);
            fixture_wm_states[fixture_wm_count] = words[0];
            fixture_wm_count += 1;
        }
        return cookie_only;
    }
    // The window with the focus came later than the replay too.
    if (property == active_atom) {
        std.debug.assert(window == root and kind == c.XCB_ATOM_WINDOW and format == 32 and count == 1);
        return cookie_only;
    }
    if (mode_fixture and property == state_atom and format == 32) {
        if (mode == c.XCB_PROP_MODE_REPLACE) mode_count = 0;
        @memcpy(mode_values[mode_count..][0..count], @as([*]const u32, @ptrCast(@alignCast(data.?)))[0..count]);
        mode_count += count;
    }
    log(.change, .{ mode, window, property, kind, format, count });
    if (count != 0) trace.mix("data", .{digest(@as([*]const u8, @ptrCast(data.?))[0 .. count * format / 8])});
    return cookie_only;
}
export fn xcb_get_property(_: Connection, delete: u8, window: u32, property: u32, kind: u32, offset: u32, length: u32) c.xcb_get_property_cookie_t {
    // New, independently tested normal hints request; the old replay
    // still covers precisely its recorded XWM property traffic.
    // The same goes for the process, the Motif hints and the first state,
    // which came later.
    if ((property != c.XCB_ATOM_WM_NORMAL_HINTS and property != c.XCB_ATOM_WM_HINTS and property != pid_atom and property != motif_atom) or mode_fixture) log(.property, .{ delete, window, property, kind, offset, length });
    asked = .{ .atom = property, .window = window };
    return .{};
}
const texts = [_][]const u8{ "", "Terminal", "xterm\x00XTerm\x00", "xterm\x00", "\x00Class", "\x00", "a\x00b", "no end\x00\x00" };
export fn xcb_get_property_reply(_: Connection, _: c.xcb_get_property_cookie_t, _: ?*anyopaque) ?*c.xcb_get_property_reply_t {
    if ((asked.atom == c.XCB_ATOM_WM_NORMAL_HINTS or asked.atom == c.XCB_ATOM_WM_HINTS or asked.atom == pid_atom or asked.atom == motif_atom) and !mode_fixture) return null;
    if (chance(trouble)) return null;
    var words: [4]u32 = undefined;
    var bytes: []const u8 = undefined;
    var kind: u32 = c.XCB_ATOM_STRING;
    var format: u8 = 8;
    if (mode_fixture) {
        bytes = if (asked.atom == state_atom) std.mem.sliceAsBytes(mode_values[0..mode_count]) else if (asked.atom == c.XCB_ATOM_WM_NORMAL_HINTS and fixture_normal_hints != null) std.mem.sliceAsBytes(&fixture_normal_hints.?) else if (asked.atom == c.XCB_ATOM_WM_HINTS and fixture_wm_hints != null) std.mem.sliceAsBytes(&fixture_wm_hints.?) else if (asked.atom == pid_atom and fixture_pid != null) std.mem.asBytes(&fixture_pid.?) else "";
        kind = if (asked.atom == state_atom) c.XCB_ATOM_ATOM else if (asked.atom == c.XCB_ATOM_WM_NORMAL_HINTS and fixture_normal_hints != null) c.XCB_ATOM_WM_SIZE_HINTS else if (asked.atom == c.XCB_ATOM_WM_HINTS and fixture_wm_hints != null) c.XCB_ATOM_WM_HINTS else if (asked.atom == pid_atom and fixture_pid != null) c.XCB_ATOM_CARDINAL else c.XCB_NONE;
        format = if (kind == c.XCB_NONE) 0 else 32;
    } else if (asked.atom == state_atom) {
        for (&words) |*value| value.* = if (chance(3)) modal_atom else 300 + below(4);
        bytes = std.mem.sliceAsBytes(words[0..below(5)]);
        kind = c.XCB_ATOM_ATOM;
        format = 32;
    } else if (asked.atom == c.XCB_ATOM_WM_TRANSIENT_FOR) {
        words[0] = 1 + below(window_count);
        bytes = std.mem.sliceAsBytes(words[0..if (chance(10)) below(3) else 1]);
        kind = c.XCB_ATOM_WINDOW;
        format = 32;
    } else bytes = texts[below(texts.len)];
    if (!mode_fixture and chance(4)) {
        bytes = "";
        kind = 0;
        format = 0;
    }
    if (!mode_fixture and chance(20)) kind = 7;
    if (!mode_fixture and chance(20) and asked.atom != state_atom) format = 16;
    const size = @sizeOf(c.xcb_get_property_reply_t);
    const memory: [*]align(16) u8 = @ptrCast(@alignCast(malloc(size + bytes.len + 4).?));
    const reply: *c.xcb_get_property_reply_t = @ptrCast(memory);
    reply.* = .{ .bytes_after = @intFromBool(!mode_fixture and chance(20)), .format = format, .type = kind, .value_len = if (format == 0) 0 else @intCast(bytes.len * 8 / format) };
    @memcpy(memory[size..][0..bytes.len], bytes);
    return reply;
}
export fn xcb_get_property_value(reply: [*]const c.xcb_get_property_reply_t) *const anyopaque {
    return reply + 1;
}
export fn xcb_get_property_value_length(reply: *const c.xcb_get_property_reply_t) c_int {
    return @intCast(reply.value_len * reply.format / 8);
}
export fn xcb_poll_for_event(_: Connection) ?*anyopaque {
    if (pending_count == 0) return null;
    const event: *[36]u8 = @ptrCast(malloc(36).?);
    event.* = pending[0];
    pending_count -= 1;
    std.mem.copyForwards([36]u8, pending[0..3], pending[1..4]);
    return event;
}
fn push(event: anytype) void {
    const bytes = std.mem.asBytes(&event);
    pending[pending_count] = @splat(0);
    const wire = bytes[0..@min(bytes.len, 32)];
    @memcpy(pending[pending_count][0..wire.len], wire);
    if (!mode_fixture and chance(4)) pending[pending_count][0] |= 0x80;
    pending_count += 1;
}

// The event loop. The replay fires the sources itself.
const Event = struct { active: bool = false, checked: bool = false, timer: c.wl_event_loop_timer_func_t = null, watch: c.wl_event_loop_fd_func_t = null, fd: c_int = -1, data: ?*anyopaque = null };
var events: [4]Event = @splat(.{});
fn addEvent(event: Event) ?*c.struct_wl_event_source {
    if (chance(trouble)) return null;
    for (&events) |*slot| if (!slot.active) {
        slot.* = event;
        slot.active = true;
        return @ptrCast(slot);
    };
    unreachable;
}
export fn wl_display_get_event_loop(_: ?*c.struct_wl_display) ?*c.struct_wl_event_loop {
    return null;
}
export fn wl_event_loop_add_timer(_: ?*c.struct_wl_event_loop, callback: c.wl_event_loop_timer_func_t, data: ?*anyopaque) ?*c.struct_wl_event_source {
    log(.timer, .{});
    return addEvent(.{ .timer = callback, .data = data });
}
export fn wl_event_source_timer_update(_: ?*c.struct_wl_event_source, delay: c_int) c_int {
    log(.timer, .{delay});
    return if (chance(trouble)) -1 else 0;
}
export fn wl_event_loop_add_fd(_: ?*c.struct_wl_event_loop, fd: c_int, mask: u32, callback: c.wl_event_loop_fd_func_t, data: ?*anyopaque) ?*c.struct_wl_event_source {
    log(.watch, .{ mask, fd == 7 });
    return addEvent(.{ .watch = callback, .fd = fd, .data = data });
}
export fn wl_event_source_remove(raw: *c.struct_wl_event_source) c_int {
    const event: *Event = @ptrCast(@alignCast(raw));
    if (!event.active) std.debug.panic("event source removed twice", .{});
    trace.mix("remove", .{event.timer != null});
    event.active = false;
    return 0;
}
export fn wl_event_source_check(raw: *c.struct_wl_event_source) void {
    const event: *Event = @ptrCast(@alignCast(raw));
    // libwayland permanently links this source into check_list. Registering
    // an already linked source corrupts that intrusive list.
    if (!event.active or event.checked) std.debug.panic("event source checked twice or after removal", .{});
    event.checked = true;
    log(.check, .{});
}

// The Xwayland client. Destroying it takes its surfaces along.
var world: *World = undefined;
var client_gone: ?*c.struct_wl_listener = null;
var client_socket: c_int = -1;
export fn wl_client_create(_: ?*c.struct_wl_display, fd: c_int) ?*c.struct_wl_client {
    client_socket = fd;
    const refused = chance(trouble);
    log(.client, .{refused});
    return if (refused) null else @ptrCast(&word[1]);
}
export fn wl_client_add_destroy_listener(_: *c.struct_wl_client, listener: *c.struct_wl_listener) void {
    c.wl_list_init(&listener.link);
    client_gone = listener;
}
export fn wl_client_destroy(_: *c.struct_wl_client) void {
    log(.client, .{});
    const listener = client_gone orelse std.debug.panic("client destroyed twice", .{});
    client_gone = null;
    listener.notify.?(listener, null);
    for (0..surface_count) |i| world.destroySurface(i);
}
export fn wl_client_post_implementation_error(_: ?*c.struct_wl_client, _: [*:0]const u8, ...) void {
    log(.client_error, .{});
}

// The scene. A surface maps once it has an image and a window.
fn numberOf(surface: ?*const Surface) usize {
    const found = surface orelse return 0;
    return (@intFromPtr(found) - @intFromPtr(&world.surfaces)) / @sizeOf(Surface) + 1;
}
var next_map: u64 = 0;
export fn map_content(surface: *Surface) void {
    log(.map_content, .{ numberOf(surface), surface.x_unmanaged, surface.xwindow != null, numberOf(surface.owner) });
    if (surface.base == null or !surface.committed or surface.map_id != 0 or (surface.top == null and (surface.xwindow == null or surface.x_unmanaged))) return;
    next_map += 1;
    surface.map_id = next_map;
    if (surface.xwindow != null) c.xwm_mapped(surface);
}
export fn window_set_owner(surface: *Surface, owner: ?*Surface) bool {
    log(.owner, .{ numberOf(surface), numberOf(owner) });
    var ancestor: ?*Surface = owner;
    while (ancestor) |item| : (ancestor = item.owner) if (item == surface) return false;
    surface.owner = owner;
    return true;
}
export fn window_unparent(surface: *Surface) void {
    log(.unparent, .{numberOf(surface)});
    surface.owner = null;
    for (&world.surfaces) |*other| if (other.owner == surface) {
        other.owner = null;
    };
}
export fn rediwm_node_set_enabled(node: *c.struct_rediwm_node, enabled: bool) void {
    log(.node, .{ numberOf(@ptrCast(@alignCast(node.data))), enabled });
    node.enabled = enabled;
}
export fn rediwm_node_set_position(node: *c.struct_rediwm_node, x: c_int, y: c_int) void {
    log(.position, .{ numberOf(@ptrCast(@alignCast(node.data))), x, y });
    if (mode_fixture) {
        node.x = x;
        node.y = y;
    }
}
export fn native_x11_geometry(box: *c.struct_rediwm_snap, factor: f64, to_x: bool) void {
    trace.mix("geometry", .{ box.x, box.y, factor, to_x });
    if (mode_fixture) {
        std.debug.assert(!to_x);
        box.x = @intFromFloat(@floor(@as(f64, @floatFromInt(box.x)) / factor + 1e-9));
        box.y = @intFromFloat(@floor(@as(f64, @floatFromInt(box.y)) / factor + 1e-9));
    } else box.x = @divFloor(box.x, 2);
}

export fn output_area(surface: *Surface, whole: bool) c.struct_rediwm_snap {
    std.debug.assert(mode_fixture);
    return if (whole) surface.server.*.heads[0].box else surface.server.*.heads[0].usable;
}
// Without a frame, a place is the client's.
export fn window_x11_area(surface: *Surface) c.struct_rediwm_snap {
    return output_area(surface, false);
}
export fn window_x11_fit(_: *Surface, box: c.struct_rediwm_snap) c.struct_rediwm_snap {
    return box;
}
export fn window_x11_placed(_: *Surface) void {}
// Nothing in these recordings asks for it.
export fn window_set_attention(_: *Surface, _: bool) void {
    @panic("no attention in the replay");
}
export fn window_minimize(surface: *Surface) void {
    std.debug.assert(mode_fixture and !surface.minimized);
    surface.minimized = true;
    c.xwm_set_minimized(surface, true);
}
export fn repaint(_: *c.struct_server) void {
    log(.repaint, .{});
}
export fn desktop_changed(_: *c.struct_server) void {}
export fn desktop_windows_changed(_: *c.struct_server) void {
    log(.changed, .{});
    for (&world.surfaces) |*surface| for ([_][*c]const u8{ surface.title, surface.app_id }) |text| {
        if (text != null) trace.mix(std.mem.span(text), .{});
    };
}
var failures: usize = 0;
export fn desktop_session_failed(_: ?*anyopaque) void {
    failures += 1;
    log(.failed, .{});
}
export fn ready(server: *c.struct_server) void {
    log(.ready, .{server.awaiting_x11});
}
export fn xselections_start(_: *c.struct_server, _: Connection, parent: u32, window: u32) ?*c.struct_xselections {
    log(.selections, .{ parent, window });
    return if (chance(4)) null else @ptrCast(&word[2]);
}
export fn xselections_event(selections: ?*c.struct_xselections, raw: *const c.xcb_generic_event_t) void {
    log(.selections, .{ selections != null, raw.response_type });
}
export fn xselections_finish(selections: ?*c.struct_xselections) void {
    log(.selections, .{selections != null});
}

const surface_count = 6;
const role_slot = 10;
const shell_slot = 20;
const World = struct {
    server: c.struct_server = .{},
    host: c.struct_desktop_host = .{},
    scene: c.struct_rediwm_scene = .{},
    surfaces: [surface_count]Surface = @splat(.{}),
    trees: [surface_count]c.struct_rediwm_tree = @splat(.{}),
    next_serial: u32 = 1,

    fn startX(_: ?*anyopaque, out: [*c]c_int) callconv(.c) bool {
        const ok = !chance(trouble);
        log(.init, .{ok});
        if (ok) @memcpy(out[0..3], &world.sockets());
        return ok;
    }
    fn sockets(_: *World) [3]c_int {
        handed_over = true;
        return .{ std.c.dup(2), std.c.dup(2), ready_pipe };
    }
    fn settings(_: ?*anyopaque, highest: u32, out: [*c]c.struct_x11_settings) callconv(.c) void {
        log(.settings, .{ highest, out.*.scale });
        out.*.scale = 1.5;
        out.*.resources[0..8].* = "Xft.dpi:".*;
        out.*.length = below(9);
    }
    fn display(_: ?*anyopaque, number: [*c]const u8) callconv(.c) bool {
        log(.display, .{number != null});
        if (number != null) trace.mix(std.mem.span(number), .{});
        return !chance(trouble);
    }

    fn start(self: *World) bool {
        const server = &self.server;
        server.desktop_input = &self.host;
        server.scene = &self.scene;
        server.publish = if (chance(2)) publish else null;
        server.head_count = 1 + below(3);
        for (server.heads[0..3]) |*head| head.mode.scale = 60 + below(200);
        server.logical = .{ .x = 5, .y = -7 };
        c.wl_list_init(&server.surfaces);
        c.wl_list_init(&self.scene.tree.children);
        self.host.x11_settings = settings;
        if (!chance(5)) self.host.x11_display = display;
        const launched = self.host.x11_display != null and chance(2);
        if (launched) self.host.start_x11 = startX else {
            const fds = self.sockets();
            self.host.xwayland_fd = fds[0];
            self.host.wm_fd = fds[1];
            self.host.ready_fd = fds[2];
        }
        const ok = c.xwm_init(server);
        log(.init, .{ok});
        return ok;
    }

    // A surface of the client that can hold an xwayland_surface_v1.
    fn createSurface(self: *World, i: usize) void {
        const surface = &self.surfaces[i];
        const tree = &self.trees[i];
        tree.* = .{};
        tree.node.type = c.REDIWM_NODE_TREE;
        tree.node.enabled = !chance(5);
        tree.node.data = if (!mode_fixture and chance(12)) null else surface;
        c.wl_list_insert(&self.scene.tree.children, &tree.node.link);
        slots[i + 1] = .{ .data = surface };
        surface.* = .{ .server = &self.server, .base = &slots[i + 1].resource, .tree = tree, .was_child = !mode_fixture and chance(20) };
        c.wl_list_insert(&self.server.surfaces, &surface.link);
        // The real node keeps its surface, only this list entry may be bare.
        const shell = &slots[shell_slot];
        shell.as(c.struct_xwayland_shell_v1_interface).get_xwayland_surface.?(self.server.xwayland, &shell.resource, @intCast(role_slot + i), surface.base);
    }
    fn destroySurface(self: *World, i: usize) void {
        const surface = &self.surfaces[i];
        if (surface.base == null) return;
        log(.forget, .{ i, surface.xwindow != null });
        if (surface.xwayland) c.xwm_forget(surface);
        window_unparent(surface);
        if (surface.xrole != null) trace.wl_resource_destroy(surface.xrole);
        c.wl_list_remove(&surface.link);
        c.wl_list_remove(&self.trees[i].node.link);
        free(surface.title);
        free(surface.app_id);
        surface.* = .{};
    }
    fn commit(self: *World, i: usize) void {
        const surface = &self.surfaces[i];
        if (surface.base == null) return;
        if (surface.pending_xserial != 0) {
            surface.xserial = surface.pending_xserial;
            surface.pending_xserial = 0;
            log(.association, .{ i, surface.xserial });
            c.xwm_associate(surface);
        }
        surface.committed = true;
        map_content(surface);
    }

    fn pushEvent(self: *World) void {
        const id = 1 + below(window_count);
        switch (below(16)) {
            0, 1 => push(c.xcb_create_notify_event_t{ .response_type = c.XCB_CREATE_NOTIFY, .window = id, .x = @intCast(below(50)), .y = -3 }),
            2 => push(c.xcb_map_request_event_t{ .response_type = c.XCB_MAP_REQUEST, .window = id }),
            3, 4 => push(c.xcb_map_notify_event_t{ .response_type = c.XCB_MAP_NOTIFY, .window = id, .override_redirect = @intFromBool(chance(3)) }),
            5, 6 => push(c.xcb_property_notify_event_t{ .response_type = c.XCB_PROPERTY_NOTIFY, .window = id, .atom = ([_]u32{ state_atom, c.XCB_ATOM_WM_NAME, c.XCB_ATOM_WM_CLASS, c.XCB_ATOM_WM_TRANSIENT_FOR, c.XCB_ATOM_WM_TRANSIENT_FOR, 5 })[below(6)] }),
            7 => push(c.xcb_configure_request_event_t{ .response_type = c.XCB_CONFIGURE_REQUEST, .window = id, .x = -4, .y = 9, .width = 20, .height = 30, .value_mask = @intCast(below(128)), .stack_mode = 1 }),
            8, 9 => push(c.xcb_configure_notify_event_t{ .response_type = c.XCB_CONFIGURE_NOTIFY, .window = id, .x = @intCast(below(90)), .y = @intCast(below(90)) }),
            10...12 => {
                var message: c.xcb_client_message_event_t = .{ .response_type = c.XCB_CLIENT_MESSAGE, .format = if (chance(12)) 8 else 32, .window = id, .type = serial_atom, .data = undefined };
                message.data.data32 = .{ if (self.next_serial > 6 and chance(3)) self.next_serial - below(6) else self.next_serial, 0, 0, 0, 0 };
                push(message);
            },
            13 => {
                var message: c.xcb_client_message_event_t = .{ .response_type = c.XCB_CLIENT_MESSAGE, .format = 32, .window = id, .type = state_atom, .data = undefined };
                message.data.data32 = .{ below(4), if (chance(3)) 5 else modal_atom, if (chance(3)) modal_atom else 0, 0, 0 };
                push(message);
            },
            14 => push(c.xcb_unmap_notify_event_t{ .response_type = c.XCB_UNMAP_NOTIFY, .window = id }),
            else => if (chance(2)) push(c.xcb_destroy_notify_event_t{ .response_type = c.XCB_DESTROY_NOTIFY, .window = id }) else push(c.xcb_generic_event_t{ .response_type = 2 }),
        }
    }

    fn fire(hangup: bool) void {
        for (&events) |*event| if (event.active and event.watch != null) {
            _ = event.watch.?(event.fd, if (hangup) c.WL_EVENT_HANGUP else c.WL_EVENT_READABLE, event.data);
            return;
        };
    }

    fn step(self: *World) void {
        const i = below(surface_count);
        const surface = &self.surfaces[i];
        switch (below(12)) {
            0...4 => {
                for (0..1 + below(4)) |_| self.pushEvent();
                fire(false);
            },
            5 => if (surface.base == null) self.createSurface(i),
            6 => if (surface.xrole != null) {
                const role: *trace.Slot = &slots[role_slot + i];
                // Repeated and old serials are protocol errors.
                role.as(c.struct_xwayland_surface_v1_interface).set_serial.?(self.server.xwayland, surface.xrole, self.next_serial, @intFromBool(chance(30)));
                if (!chance(6)) self.next_serial += 1;
            },
            7, 8 => self.commit(i),
            9 => if (chance(4)) self.destroySurface(i),
            10 => {
                c.xwm_focus(&self.server, if (surface.base != null and !chance(5)) surface else null);
                if (surface.xwindow != null and chance(3)) c.xwm_close(surface);
            },
            else => switch (below(30)) {
                0 => {
                    broken = chance(2);
                    log(.hangup, .{broken});
                    fire(!broken);
                },
                1...4 => {
                    const shell = &slots[shell_slot];
                    const base = surface.base orelse return;
                    shell.as(c.struct_xwayland_shell_v1_interface).get_xwayland_surface.?(self.server.xwayland, &shell.resource, 30, base);
                },
                5...7 => c.xwm_refresh_scale(&self.server),
                8 => trace.bindGlobal(&c.xwayland_shell_v1_interface, &word[3], &self.server, 1, 29),
                else => {},
            },
        }
    }
};

fn publish(_: [*c]c.struct_server) callconv(.c) bool {
    unreachable;
}
var ready_pipe: c_int = -1;
var handed_over = false;
fn nextDescriptor() c_int {
    const fd = std.c.dup(2);
    _ = std.c.close(fd);
    return fd;
}

test "the window manager drives X11 and the scene like the recording" {
    trace.reset();
    prng = .init(541);
    const descriptor = nextDescriptor();
    for (0..400) |session| {
        trouble = ([_]u32{ 12, 300, 1_000_000_000 })[below(3)];
        missing_atom = if (chance(12)) below(legacy_names) else 99;
        broken = false;
        pending_count = 0;
        client_socket = -1;
        const before = allocations;
        var state: World = .{};
        world = &state;
        const server = &state.server;

        var pipes: [2]c_int = undefined;
        try expect(std.c.pipe(&pipes) == 0);
        const numbers = [_][]const u8{ "42\n", "42\n", "7\n", "1024\n", "42\n", "9\n", "", "\n", "12", "4x\n", "3\n4\n" };
        const number = numbers[below(numbers.len)];
        try expect(std.c.write(pipes[1], number.ptr, number.len) == number.len);
        _ = std.c.close(pipes[1]);
        ready_pipe = pipes[0];
        handed_over = false;

        const started = state.start();
        for (&events) |*event| if (event.active and event.timer != null and chance(4)) log(.expired, .{event.timer.?(event.data)});
        c.xwm_refresh_scale(server);
        if (started) World.fire(false);
        log(.session, .{ session, server.xwayland != null, server.awaiting_x11, server.x11_scale });
        if (started and server.xwayland != null) {
            trace.bindGlobal(&c.xwayland_shell_v1_interface, server.xwayland, server, 1, shell_slot);
            for (0..600) |_| if (server.xwayland != null) state.step();
        }
        if (server.xwayland) |client| wl_client_destroy(client);
        c.xwm_finish(server);

        // libwayland would own the client socket. A refused launch gave none.
        if (client_socket >= 0) _ = std.c.close(client_socket);
        if (!handed_over) _ = std.c.close(ready_pipe);
        for (events) |event| try expect(!event.active);
        try std.testing.expectEqual(before, allocations);
        try expect(nextDescriptor() == descriptor and server.xwm == null);
        trace.dropGlobals();
    }
    try calls.expectComplete();
    try std.testing.expectEqual(recorded, trace.hash);
}

// One startup of an X server of our own (or a given one), up to its number.
const Startup = struct {
    world: World = .{},
    writer: c_int,
    allocated: isize,

    fn begin(self: *Startup, launched: bool) !void {
        trace.reset();
        prng = .init(7);
        trouble = 1_000_000_000;
        missing_atom = 99;
        broken = false;
        pending_count = 0;
        failures = 0;
        client_socket = -1;
        self.* = .{ .writer = -1, .allocated = allocations };
        events = @splat(.{}); // A failed test leaves some.
        client_gone = null;
        world = &self.world;
        const server = &self.world.server;
        const host = &self.world.host;
        server.desktop_input = host;
        server.scene = &self.world.scene;
        server.publish = publish;
        server.head_count = 1;
        server.heads[0].mode.scale = 120;
        c.wl_list_init(&server.surfaces);
        c.wl_list_init(&self.world.scene.tree.children);
        host.x11_settings = World.settings;
        host.x11_display = World.display;
        var pipes: [2]c_int = undefined;
        try expect(std.c.pipe(&pipes) == 0);
        ready_pipe = pipes[0];
        self.writer = pipes[1];
        handed_over = false;
        if (launched) host.start_x11 = World.startX else {
            host.xwayland_fd, host.wm_fd, host.ready_fd = self.world.sockets();
        }
        try expect(c.xwm_init(server));
    }

    fn write(self: *Startup, text: []const u8) !void {
        try expect(std.c.write(self.writer, text.ptr, text.len) == @as(isize, @intCast(text.len)));
    }

    fn hangUp(self: *Startup) void {
        if (self.writer >= 0) _ = std.c.close(self.writer);
        self.writer = -1;
    }

    fn waiting(self: *const Startup) bool {
        return self.world.server.xwayland != null and self.world.server.awaiting_x11 and failures == 0;
    }

    fn end(self: *Startup) !void {
        const server = &self.world.server;
        self.hangUp();
        if (server.xwayland) |client| wl_client_destroy(client);
        c.xwm_finish(server);
        if (client_socket >= 0) _ = std.c.close(client_socket);
        trace.dropGlobals();
        for (events) |event| try expect(!event.active);
        try std.testing.expectEqual(self.allocated, allocations);
    }
};

test "the display number arrives in any pieces" {
    const descriptor = nextDescriptor();
    for ([_][]const []const u8{ &.{"42\n"}, &.{ "42", "\n" }, &.{ "4", "2", "\n" } }) |pieces| {
        var startup: Startup = undefined;
        try startup.begin(true);
        for (pieces) |piece| {
            try expect(startup.waiting());
            try startup.write(piece);
            World.fire(false);
        }
        const server = &startup.world.server;
        try expect(server.xwayland != null and !server.awaiting_x11 and failures == 0);
        // The deadline went with it, and only the X connection is watched.
        for (events) |event| try expect(!event.active or event.timer == null);
        try startup.end();
        try expect(nextDescriptor() == descriptor);
    }
}

test "a broken or missing display number ends the startup once" {
    const descriptor = nextDescriptor();
    const Case = struct { pieces: []const []const u8, hang_up: bool = false };
    for ([_]Case{
        .{ .pieces = &.{""}, .hang_up = true },
        .{ .pieces = &.{ "42", "" }, .hang_up = true },
        .{ .pieces = &.{"\n"} },
        .{ .pieces = &.{ "4", "x\n" } },
        .{ .pieces = &.{"-1\n"} },
        .{ .pieces = &.{"3\n4\n"} },
        .{ .pieces = &.{"3\n4"} },
        .{ .pieces = &.{ "11111111111111111111", "111111111111" } }, // All that fits.
        .{ .pieces = &.{"1111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111"} },
    }) |case| {
        var startup: Startup = undefined;
        try startup.begin(true);
        for (case.pieces, 1..) |piece, count| {
            try expect(startup.waiting());
            try startup.write(piece);
            if (case.hang_up and count == case.pieces.len) startup.hangUp();
            World.fire(false);
        }
        const server = &startup.world.server;
        try expect(server.xwayland == null and server.awaiting_x11);
        try std.testing.expectEqual(@as(usize, 1), failures);
        try startup.end();
        try expect(nextDescriptor() == descriptor);
    }
}

test "a display number that cannot be read or never ends runs into an error or the deadline" {
    const descriptor = nextDescriptor();
    var startup: Startup = undefined;
    // An error of the descriptor: its number now names the writing end.
    try startup.begin(true);
    try expect(std.c.dup2(startup.writer, ready_pipe) == ready_pipe);
    World.fire(false);
    try expect(startup.world.server.xwayland == null and failures == 1);
    try startup.end();

    // Half a number, and then nothing.
    try startup.begin(true);
    try startup.write("4");
    World.fire(false);
    try expect(startup.waiting());
    for (&events) |*event| if (event.active and event.timer != null) {
        _ = event.timer.?(event.data);
    };
    try std.testing.expectEqual(@as(usize, 1), failures);
    try startup.end();
    try expect(nextDescriptor() == descriptor);
}

test "an event with nothing to read never holds up the event loop" {
    for ([_]bool{ true, false }) |launched| {
        var startup: Startup = undefined;
        try startup.begin(launched);
        try expect(std.c.fcntl(ready_pipe, c.F_GETFL) & c.O_NONBLOCK != 0);
        // The X server writes as before.
        try expect(std.c.fcntl(startup.writer, c.F_GETFL) & c.O_NONBLOCK == 0);
        World.fire(false);
        World.fire(false);
        try expect(startup.world.server.xwayland != null and failures == 0);
        try startup.write("42\n");
        World.fire(false);
        try expect(startup.world.server.xwayland != null and !startup.world.server.awaiting_x11);
        try startup.end();
    }
}

test "a given X server needs no number, only a sign of life" {
    const descriptor = nextDescriptor();
    for ([_][]const u8{ "42\n", "42", "\n" }) |text| {
        var startup: Startup = undefined;
        try startup.begin(false);
        const server = &startup.world.server;
        try expect(server.xwayland != null and !server.awaiting_x11);
        try startup.write(text);
        World.fire(false);
        try expect(server.xwayland != null and failures == 0);
        for (events) |event| try expect(!event.active or event.fd != ready_pipe);
        try startup.end();
        try expect(nextDescriptor() == descriptor);
    }
}

fn modeEvent(action: u32, first: u32, second: u32) void {
    push(c.xcb_client_message_event_t{ .response_type = c.XCB_CLIENT_MESSAGE, .format = 32, .window = 1, .type = state_atom, .data = .{ .data32 = .{ action, first, second, 0, 0 } } });
    World.fire(false);
}

fn notifyGeometry(sequence: u32, synthetic: bool) void {
    const value = fixture_config;
    push(c.xcb_configure_notify_event_t{ .response_type = @as(u8, c.XCB_CONFIGURE_NOTIFY) | @as(u8, if (synthetic) 0x80 else 0), .window = 1, .x = @intCast(value.x), .y = @intCast(value.y), .width = @intCast(value.width), .height = @intCast(value.height) });
    @memcpy(pending[pending_count - 1][32..36], std.mem.asBytes(&sequence));
    World.fire(false);
}

fn commitGeometry(surface: *Surface) void {
    surface.client_width = @intCast(fixture_config.width);
    surface.client_height = @intCast(fixture_config.height);
    c.xwm_commit_mode(surface);
}

test "native XWM advertises and applies real EWMH cover geometry only after X and content confirm" {
    const t = std.testing;
    trace.reset();
    mode_fixture = true;
    defer mode_fixture = false;
    prng = .init(45);
    trouble = 1_000_000_000;
    missing_atom = 99;
    broken = false;
    pending_count = 0;
    fixture_configures = 0;
    fixture_sequence = 1000;
    fixture_synthetic = 0;
    fixture_support_count = 0;
    fixture_check_count = 0;
    fixture_named = false;
    fixture_wm_count = 0;
    fixture_map_count = 0;
    fixture_normal_hints = null;
    fixture_pid = 77;
    defer fixture_pid = null;
    mode_count = 1;
    mode_values[0] = 300; // unrelated state must survive all requests
    const before = allocations;
    var state: World = .{};
    world = &state;
    const server = &state.server;
    server.desktop_input = &state.host;
    server.scene = &state.scene;
    server.head_count = 1;
    server.heads[0].mode.scale = 180;
    server.heads[0].box = .{ .width = 800, .height = 600 };
    server.heads[0].usable = .{ .width = 800, .height = 570 };
    server.logical = server.heads[0].box;
    c.wl_list_init(&server.surfaces);
    c.wl_list_init(&state.scene.tree.children);
    state.host.x11_settings = World.settings;
    var pipes: [2]c_int = undefined;
    try expect(std.c.pipe(&pipes) == 0);
    try expect(std.c.write(pipes[1], "42\n", 3) == 3);
    _ = std.c.close(pipes[1]);
    ready_pipe = pipes[0];
    handed_over = false;
    const fds = state.sockets();
    state.host.xwayland_fd = fds[0];
    state.host.wm_fd = fds[1];
    state.host.ready_fd = fds[2];
    try expect(c.xwm_init(server));
    defer {
        if (server.xwayland) |client| wl_client_destroy(client);
        c.xwm_finish(server);
        if (client_socket >= 0) _ = std.c.close(client_socket);
        trace.dropGlobals();
        std.debug.assert(allocations == before);
    }
    World.fire(false);
    try expect(server.xwayland != null);
    try t.expectEqual(@as(usize, 11), fixture_support_count);
    try t.expectEqualSlices(u32, &.{ supporting_atom, name_atom, move_resize_atom, state_atom, modal_atom, fullscreen_atom, horizontal_atom, vertical_atom, hidden_atom, attention_atom, active_atom }, &fixture_supported);
    try t.expectEqual(@as(usize, 2), fixture_check_count);
    try expect(fixture_named);
    trace.bindGlobal(&c.xwayland_shell_v1_interface, server.xwayland, server, 1, shell_slot);
    push(c.xcb_create_notify_event_t{ .response_type = c.XCB_CREATE_NOTIFY, .window = 1, .x = 75, .y = 90, .width = 300, .height = 240 });
    push(c.xcb_map_request_event_t{ .response_type = c.XCB_MAP_REQUEST | 0x80, .window = 1 });
    push(c.xcb_map_notify_event_t{ .response_type = c.XCB_MAP_NOTIFY | 0x80, .window = 1 });
    World.fire(false);
    try expect(fixture_map_count == 0 and fixture_wm_count == 0);
    push(c.xcb_map_request_event_t{ .response_type = c.XCB_MAP_REQUEST, .window = 1 });
    World.fire(false);
    // The actual request is accepted, but NormalState needs MapNotify.
    try expect(fixture_map_count == 1 and fixture_wm_count == 0);
    push(c.xcb_map_notify_event_t{ .response_type = c.XCB_MAP_NOTIFY, .window = 1 });
    push(c.xcb_client_message_event_t{ .response_type = c.XCB_CLIENT_MESSAGE, .format = 32, .window = 1, .type = serial_atom, .data = .{ .data32 = .{ 1, 0, 0, 0, 0 } } });
    World.fire(false);
    state.createSurface(0);
    const surface = &state.surfaces[0];
    const role = &slots[role_slot];
    role.as(c.struct_xwayland_surface_v1_interface).set_serial.?(server.xwayland, surface.xrole, 1, 0);
    var buffer: c.struct_rediwm_buffer = .{};
    buffer.image = @ptrCast(&word);
    surface.visual.buffer = &buffer;
    surface.client_width = 300;
    surface.client_height = 240;
    state.commit(0);
    try expect(surface.xwindow != null);
    try expect(c.xwm_geometry_settled(surface));
    try t.expectEqualSlices(u32, &.{1}, fixture_wm_states[0..fixture_wm_count]);
    try expect(!surface.fullscreen and surface.window.ack.state == 0);
    try t.expectEqual(@as(i32, 77), surface.x_pid);
    try t.expectEqual(@as(i32, 50), surface.tree.*.node.x);
    try t.expectEqual(@as(i32, 60), surface.tree.*.node.y);

    modeEvent(1, fullscreen_atom, fullscreen_atom);
    try t.expectEqualSlices(u32, &.{ 300, fullscreen_atom }, mode_values[0..mode_count]);
    try t.expectEqual(@as(u32, 1200), fixture_config.width);
    try t.expectEqual(@as(u32, 900), fixture_config.height);
    try expect(surface.fullscreen and surface.window.ack.state == 0);
    try expect(!c.xwm_geometry_settled(surface));
    notifyGeometry(fixture_sequence, true);
    commitGeometry(surface);
    try expect(surface.window.ack.state == 0);
    notifyGeometry(fixture_sequence - 1, false);
    try expect(surface.window.ack.state == 0);
    try expect(!c.xwm_geometry_settled(surface));
    notifyGeometry(fixture_sequence, false);
    try t.expectEqual(@as(u32, c.XDG_TOPLEVEL_STATE_FULLSCREEN), surface.window.ack.state);
    try expect(c.xwm_geometry_settled(surface));
    try t.expectEqual(@as(i32, 0), surface.tree.*.node.x);
    try t.expectEqual(@as(i32, 0), surface.tree.*.node.y);
    const initial_configures = fixture_configures;
    push(c.xcb_configure_request_event_t{ .response_type = c.XCB_CONFIGURE_REQUEST, .window = 1, .width = 12, .height = 20, .value_mask = c.XCB_CONFIG_WINDOW_WIDTH | c.XCB_CONFIG_WINDOW_HEIGHT });
    World.fire(false);
    try t.expectEqual(initial_configures, fixture_configures);
    try t.expectEqual(@as(usize, 1), fixture_synthetic);
    try t.expectEqual(@as(u16, 1200), fixture_synthetic_event.width);

    try expect(c.xwm_toggle_mode(surface, false));
    try expect(surface.fullscreen and surface.maximized);
    try t.expectEqual(initial_configures, fixture_configures);
    try expect(c.xwm_toggle_mode(surface, true));
    try expect(!surface.fullscreen and surface.maximized);
    try t.expectEqual(@as(u32, 855), fixture_config.height);
    notifyGeometry(fixture_sequence, false);
    try t.expectEqual(@as(u32, c.XDG_TOPLEVEL_STATE_FULLSCREEN), surface.window.ack.state);
    commitGeometry(surface);
    try t.expectEqual(@as(u32, c.XDG_TOPLEVEL_STATE_MAXIMIZED), surface.window.ack.state);
    server.heads[0].usable.height = 560;
    c.xwm_reconfigure(surface);
    try t.expectEqual(@as(u32, 840), fixture_config.height);
    notifyGeometry(fixture_sequence, false);
    commitGeometry(surface);
    try t.expectEqual(@as(u32, c.XDG_TOPLEVEL_STATE_MAXIMIZED), surface.window.ack.state);
    try expect(c.xwm_toggle_mode(surface, false));
    try t.expectEqual(@as(u32, 300), fixture_config.width);
    try t.expectEqual(@as(u32, 240), fixture_config.height);
    commitGeometry(surface);
    notifyGeometry(fixture_sequence, false);
    try expect(!surface.fullscreen and !surface.maximized and surface.window.ack.state == 0);
    try t.expectEqualSlices(u32, &.{300}, mode_values[0..mode_count]);
    try t.expectEqual(@as(i32, 50), surface.tree.*.node.x);
    try t.expectEqual(@as(i32, 60), surface.tree.*.node.y);

    modeEvent(1, horizontal_atom, 0);
    notifyGeometry(fixture_sequence, false);
    commitGeometry(surface);
    try t.expectEqual(@as(u32, 1200), fixture_config.width);
    try t.expectEqual(@as(u32, 240), fixture_config.height);
    push(c.xcb_configure_request_event_t{ .response_type = c.XCB_CONFIGURE_REQUEST, .window = 1, .x = 80, .y = 120, .width = 45, .height = 320, .value_mask = c.XCB_CONFIG_WINDOW_X | c.XCB_CONFIG_WINDOW_Y | c.XCB_CONFIG_WINDOW_WIDTH | c.XCB_CONFIG_WINDOW_HEIGHT });
    World.fire(false);
    try t.expectEqual(@as(i32, 0), fixture_config.x);
    try t.expectEqual(@as(i32, 120), fixture_config.y);
    try t.expectEqual(@as(u32, 1200), fixture_config.width);
    try t.expectEqual(@as(u32, 320), fixture_config.height);
    notifyGeometry(fixture_sequence, false);
    commitGeometry(surface);
    modeEvent(0, horizontal_atom, 0);
    try t.expectEqual(@as(i32, 75), fixture_config.x);
    try t.expectEqual(@as(i32, 120), fixture_config.y);
    try t.expectEqual(@as(u32, 300), fixture_config.width);
    try t.expectEqual(@as(u32, 320), fixture_config.height);
    notifyGeometry(fixture_sequence, false);
    commitGeometry(surface);
    var hints: [18]u32 = @splat(0);
    hints[0] = (1 << 4) | (1 << 5);
    hints[5] = 200;
    hints[6] = 150;
    hints[7] = 1000;
    hints[8] = 900;
    fixture_normal_hints = hints;
    push(c.xcb_property_notify_event_t{ .response_type = c.XCB_PROPERTY_NOTIFY, .window = 1, .atom = c.XCB_ATOM_WM_NORMAL_HINTS });
    World.fire(false);
    try t.expectEqual(@as(i32, 134), surface.window.limits.min_width);
    try t.expectEqual(@as(i32, 666), surface.window.limits.max_width);
    // Snap is a real X configure, and fullscreen restores the snap.
    try expect(c.xwm_apply_snap(surface, 1, false));
    try t.expectEqual(@as(u32, 1), surface.tile);
    try t.expectEqual(@as(u32, 600), fixture_config.width);
    try t.expectEqual(@as(u32, 840), fixture_config.height);
    notifyGeometry(fixture_sequence, false);
    commitGeometry(surface);
    try expect(c.xwm_toggle_mode(surface, true));
    notifyGeometry(fixture_sequence, false);
    commitGeometry(surface);
    try expect(c.xwm_toggle_mode(surface, true));
    try t.expectEqual(@as(u32, 600), fixture_config.width);
    notifyGeometry(fixture_sequence, false);
    commitGeometry(surface);
    try expect(c.xwm_apply_snap(surface, 0, false));
    try t.expectEqual(@as(u32, 300), fixture_config.width);
    try t.expectEqual(@as(u32, 320), fixture_config.height);
    notifyGeometry(fixture_sequence, false);
    commitGeometry(surface);
    // The shared automatic tree supplies logical rectangles; the X host
    // observes its constraints, and retains a new split intent under cover.
    surface.automatic_box = .{ .x = 10, .y = 10, .width = 780, .height = 540 };
    c.xwm_reconfigure(surface);
    try t.expectEqual(@as(u32, 1000), fixture_config.width);
    notifyGeometry(fixture_sequence, false);
    commitGeometry(surface);
    try expect(c.xwm_toggle_mode(surface, true));
    notifyGeometry(fixture_sequence, false);
    commitGeometry(surface);
    const cover_configures = fixture_configures;
    surface.automatic_box = .{ .x = 410, .y = 10, .width = 380, .height = 540 };
    c.xwm_reconfigure(surface);
    try t.expectEqual(cover_configures, fixture_configures);
    try expect(c.xwm_toggle_mode(surface, true));
    try t.expectEqual(@as(i32, 615), fixture_config.x);
    try t.expectEqual(@as(u32, 570), fixture_config.width);
    notifyGeometry(fixture_sequence, false);
    commitGeometry(surface);
    surface.automatic_box = .{};
    c.xwm_reconfigure(surface);
    try t.expectEqual(@as(u32, 300), fixture_config.width);
    try t.expectEqual(@as(u32, 320), fixture_config.height);
    notifyGeometry(fixture_sequence, false);
    commitGeometry(surface);

    // A synthetic unmap is not an authoritative withdrawal.
    push(c.xcb_unmap_notify_event_t{ .response_type = c.XCB_UNMAP_NOTIFY | 0x80, .window = 1 });
    World.fire(false);
    try expect(surface.xwindow != null);
    try t.expectEqualSlices(u32, &.{1}, fixture_wm_states[0..fixture_wm_count]);
    // Mapped again without its process: the old one no longer counts.
    push(c.xcb_unmap_notify_event_t{ .response_type = c.XCB_UNMAP_NOTIFY, .window = 1 });
    World.fire(false);
    try expect(surface.xwindow == null);
    try t.expectEqualSlices(u32, &.{ 1, 0 }, fixture_wm_states[0..fixture_wm_count]);
    // Override-redirect maps receive no managed state, including remaps
    // of the same XID that has a stale withdrawn property.
    push(c.xcb_map_notify_event_t{ .response_type = c.XCB_MAP_NOTIFY, .window = 1, .override_redirect = 1 });
    push(c.xcb_unmap_notify_event_t{ .response_type = c.XCB_UNMAP_NOTIFY, .window = 1 });
    World.fire(false);
    try t.expectEqualSlices(u32, &.{ 1, 0 }, fixture_wm_states[0..fixture_wm_count]);
    fixture_pid = null;
    // Premap EWMH request takes effect through the same existing geometry
    // plan; WM_STATE acknowledges the map, it never creates the request.
    mode_values[1] = fullscreen_atom;
    mode_count = 2;
    push(c.xcb_map_request_event_t{ .response_type = c.XCB_MAP_REQUEST, .window = 1 });
    push(c.xcb_map_notify_event_t{ .response_type = c.XCB_MAP_NOTIFY, .window = 1 });
    push(c.xcb_client_message_event_t{ .response_type = c.XCB_CLIENT_MESSAGE, .format = 32, .window = 1, .type = serial_atom, .data = .{ .data32 = .{ 2, 0, 0, 0, 0 } } });
    World.fire(false);
    state.createSurface(1);
    const again = &state.surfaces[1];
    slots[role_slot + 1].as(c.struct_xwayland_surface_v1_interface).set_serial.?(server.xwayland, again.xrole, 2, 0);
    again.visual.buffer = &buffer;
    state.commit(1);
    try expect(again.xwindow != null);
    try t.expectEqual(@as(i32, 0), again.x_pid);
    try t.expectEqualSlices(u32, &.{ 1, 0, 1 }, fixture_wm_states[0..fixture_wm_count]);
    try expect(again.fullscreen and again.window.ack.state == 0);
    notifyGeometry(fixture_sequence, false);
    commitGeometry(again);
    try t.expectEqual(@as(u32, c.XDG_TOPLEVEL_STATE_FULLSCREEN), again.window.ack.state);
    // A Wine-like withdrawn client explicitly asks for IconicState.
    push(c.xcb_unmap_notify_event_t{ .response_type = c.XCB_UNMAP_NOTIFY, .window = 1 });
    World.fire(false);
    state.destroySurface(1);
    fixture_wm_hints = .{ 2, 0, 3, 0, 0, 0, 0, 0, 0 };
    defer fixture_wm_hints = null;
    mode_count = 1;
    push(c.xcb_map_request_event_t{ .response_type = c.XCB_MAP_REQUEST, .window = 1 });
    push(c.xcb_map_notify_event_t{ .response_type = c.XCB_MAP_NOTIFY, .window = 1 });
    push(c.xcb_client_message_event_t{ .response_type = c.XCB_CLIENT_MESSAGE, .format = 32, .window = 1, .type = serial_atom, .data = .{ .data32 = .{ 3, 0, 0, 0, 0 } } });
    World.fire(false);
    state.createSurface(2);
    const iconic = &state.surfaces[2];
    slots[role_slot + 2].as(c.struct_xwayland_surface_v1_interface).set_serial.?(server.xwayland, iconic.xrole, 3, 0);
    iconic.visual.buffer = &buffer;
    state.commit(2);
    try expect(iconic.xwindow != null and iconic.map_id != 0 and iconic.minimized and !iconic.fullscreen);
    try t.expectEqualSlices(u32, &.{ 1, 0, 1, 0, 3 }, fixture_wm_states[0..fixture_wm_count]);
    // A later owner-authorized restore acknowledges real visibility.
    iconic.minimized = false;
    c.xwm_set_minimized(iconic, false);
    try t.expectEqualSlices(u32, &.{ 1, 0, 1, 0, 3, 1 }, fixture_wm_states[0..fixture_wm_count]);
    // Only IconicState is a request, and once is enough.
    const Ask = struct {
        fn change(value: u32) void {
            push(c.xcb_client_message_event_t{ .response_type = c.XCB_CLIENT_MESSAGE | 0x80, .format = 32, .window = 1, .type = change_state_atom, .data = .{ .data32 = .{ value, 0, 0, 0, 0 } } });
            World.fire(false);
        }
    };
    Ask.change(1);
    try expect(!iconic.minimized);
    Ask.change(3);
    Ask.change(3);
    try expect(iconic.minimized);
    try t.expectEqualSlices(u32, &.{ 1, 0, 1, 0, 3, 1, 3 }, fixture_wm_states[0..fixture_wm_count]);
    Ask.change(1);
    try expect(iconic.minimized);
    // Between its map and its first picture a window can ask as well.
    push(c.xcb_unmap_notify_event_t{ .response_type = c.XCB_UNMAP_NOTIFY, .window = 1 });
    World.fire(false);
    state.destroySurface(2);
    fixture_wm_hints = null;
    fixture_wm_count = 0;
    push(c.xcb_map_request_event_t{ .response_type = c.XCB_MAP_REQUEST, .window = 1 });
    push(c.xcb_map_notify_event_t{ .response_type = c.XCB_MAP_NOTIFY, .window = 1 });
    push(c.xcb_client_message_event_t{ .response_type = c.XCB_CLIENT_MESSAGE, .format = 32, .window = 1, .type = serial_atom, .data = .{ .data32 = .{ 4, 0, 0, 0, 0 } } });
    World.fire(false);
    Ask.change(3);
    state.createSurface(3);
    const early = &state.surfaces[3];
    slots[role_slot + 3].as(c.struct_xwayland_surface_v1_interface).set_serial.?(server.xwayland, early.xrole, 4, 0);
    early.visual.buffer = &buffer;
    state.commit(3);
    try expect(early.map_id != 0 and early.minimized);
    try t.expectEqualSlices(u32, &.{ 1, 3 }, fixture_wm_states[0..fixture_wm_count]);
    state.destroySurface(3);
    state.destroySurface(0);
    // Window and manager allocations remain until the normal cleanup.
    try expect(allocations >= before);
}
