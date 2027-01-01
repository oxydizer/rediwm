// One parent seat, one child seat: device capabilities, client bindings and
// the seat's lifetime.
const std = @import("std");
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const switcher = @import("native_switcher.zig");
const windows = @import("native_seat_windows.zig");
const focus = @import("native_seat_focus.zig");
const grab = @import("native_seat_grab.zig");
const input = @import("native_seat_input.zig");
const alloc = std.heap.c_allocator;
const Client = wl.Client;
const Resource = wl.Resource;
const Seat = c.struct_seat;
const Server = c.struct_server;
const Surface = c.struct_surface;
const Parent = ?*c.struct_wl_seat;
const seat_version = 9;

comptime {
    _ = @import("native_show_desktop.zig");
}

fn from(data: ?*anyopaque) *Seat {
    return @ptrCast(@alignCast(data.?));
}

// Only the seat-aware compositor has the complete seat layout. The
// stand-alone headless scene deliberately has an opaque seat declaration.
export fn desktop_in_front(server: *Server) bool {
    return !server.capture_suspended and server.locker == null and server.failed == 0;
}

export fn desktop_hardware_active(server: *Server) bool {
    const seat: *Seat = server.seat orelse return false;
    return seat.active and server.locker == null;
}

// An IPC opener is not a physical shortcut. Never steal a held input
// sequence, a popup/layer grab, a switcher or a private/locked desktop.
// Commit the menu and keyboard ownership together in the seat event loop.
pub fn shellMenuSeat(server: *Server) ?*Seat {
    const seat: *Seat = server.seat orelse return null;
    if (!desktop_hardware_active(server) or seat.keymap < 0 or seat.keys.size != 0 or seat.buttons != 0 or
        seat.grab.target != null or seat.transfer != null or seat.panel_grab or seat.desktop_grab or seat.dismiss_grab or
        seat.xdg_menu_target != 0 or seat.xdg_menu_opener_grab or switcher.active(seat) or seat.switcher_pointer_grab or
        c.touch_active(&seat.touch) or c.popup_grab(server) != null or
        (server.layer_count != 0 and c.layer_keyboard(server) != null)) return null;
    return seat;
}

export fn desktop_open_start_menu(server: *Server, launcher: bool) bool {
    const seat = shellMenuSeat(server) orelse return false;
    const host = focus.hostOf(seat) orelse return false;
    const open = host.shell_shortcut orelse return false;
    const opened = open(host.context, if (launcher) c.SHORTCUT_OPEN_LAUNCHER else c.SHORTCUT_OPEN_START);
    focus.sync(seat);
    c.desktop_changed(server);
    return opened;
}

// A nested parent owns its keymap. Only a live direct keyboard can switch
// groups; the lock screen may also choose a configured XKB layout.
export fn desktop_keyboard_group_available(server: *Server) bool {
    const seat: *Seat = server.seat orelse return false;
    return seat.active and seat.capabilities & c.WL_SEAT_CAPABILITY_KEYBOARD != 0 and server.change_keyboard_group != null and server.direct_input_owner != null;
}

export fn desktop_set_keyboard_group(server: *Server, group: u32) bool {
    if (!desktop_keyboard_group_available(server)) return false;
    return server.change_keyboard_group.?(server.direct_input_owner, group);
}

// Runtime preference changes belong only to an active physical desktop.
// Never reconfigure button mappings in the middle of a grab, transfer, or
// press; the caller can retry after the trusted release or next seat resume.
export fn desktop_pointer_settings_available(server: *Server) bool {
    return desktop_hardware_active(server) and server.direct_input_owner != null and server.refresh_pointer_settings != null;
}

export fn desktop_pointer_settings_idle(server: *Server) bool {
    if (!desktop_pointer_settings_available(server)) return false;
    const seat: *Seat = server.seat orelse return false;
    return seat.buttons == 0 and seat.grab.target == null and seat.transfer == null and c.popup_grab(server) == null;
}

export fn desktop_refresh_pointer_settings(server: *Server) bool {
    if (!desktop_pointer_settings_idle(server)) {
        server.settings_waiting = true;
        return false;
    }
    server.refresh_pointer_settings.?(server.direct_input_owner);
    return true;
}

// The same moment as for pointers, and no key may be down: a new keymap or
// state would lose its release.
export fn desktop_refresh_keyboard(server: *Server) bool {
    if (!desktop_hardware_active(server) or server.direct_input_owner == null or server.refresh_keyboard == null) return false;
    const seat: *Seat = server.seat orelse return false;
    if (seat.keys.size != 0 or seat.grab.target != null) {
        server.settings_waiting = true;
        return false;
    }
    return server.refresh_keyboard.?(server.direct_input_owner);
}

export fn desktop_input_devices(server: *Server, out: [*c]c.struct_desktop_input_device, capacity: usize) usize {
    if (server.direct_input_owner == null) return 0;
    return if (server.input_devices) |list| list(server.direct_input_owner, out, capacity) else 0;
}

// The backend names what is connected; the layout has where it is shown.
export fn desktop_outputs(server: *Server, out: [*c]c.struct_desktop_output_info, capacity: usize) usize {
    const backend = server.backend;
    const count = if (backend != null and backend.*.outputs != null) backend.*.outputs.?(server, out, capacity) else blk: {
        const heads = @min(server.head_count, capacity);
        for (server.heads[0..heads], out[0..heads], 0..) |*head, *info, index| {
            info.* = std.mem.zeroes(c.struct_desktop_output_info);
            info.name = head.mode.name;
            info.enabled = true;
            info.head = @intCast(index);
        }
        break :blk heads;
    };
    for (out[0..count]) |*info| {
        if (!info.enabled or info.head >= server.head_count) continue;
        const head = &server.heads[info.head];
        info.x = head.box.x;
        info.y = head.box.y;
        info.logical_width = head.box.width;
        info.logical_height = head.box.height;
        info.width = head.mode.width;
        info.height = head.mode.height;
        info.refresh_mhz = head.mode.refresh_mhz;
        info.scale = head.mode.scale;
        info.transform = head.mode.transform;
    }
    return count;
}

export fn desktop_outputs_apply(server: *Server) c.enum_desktop_outputs_result {
    return applyOutputs(server, false);
}

export fn desktop_outputs_restore(server: *Server) c.enum_desktop_outputs_result {
    return applyOutputs(server, true);
}

fn applyOutputs(server: *Server, restoring: bool) c.enum_desktop_outputs_result {
    const backend = server.backend;
    if (backend == null) return c.OUTPUTS_UNAVAILABLE;
    const apply = backend.*.apply_outputs orelse return c.OUTPUTS_UNAVAILABLE;
    return @intCast(apply(server, restoring));
}

export fn desktop_refresh_gamma(server: *Server) void {
    if (server.backend != null) if (server.backend.*.refresh_gamma) |refresh| refresh(server);
}

export fn desktop_gamma_state(server: *Server, name: [*c]const u8, out: *c.struct_desktop_gamma) bool {
    const read = (server.backend orelse return false).*.gamma_state orelse return false;
    return read(server, name, out);
}

export fn desktop_repaint(server: *Server) void {
    server.full_repaint = true;
    @import("native_repaint_origin.zig").emit(server, .auto_layout_desktop_layout_workspace_toggle);
}

export fn seat_begin_drag(seat: *Seat) void {
    seat.press_serial = 0;
    focus.hover(seat, null);
    c.pointer_sync(seat);
}

export fn seat_desktop_ready(seat: *Seat) void {
    const host = focus.hostOf(seat) orelse return;
    host.keymap.?(host.context, seat.keymap, if (seat.format == c.WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1) seat.size else 0);
    host.repeat.?(host.context, seat.rate, seat.delay);
    focus.desktopModifiers(seat);
}

fn allowPopup(surface: [*c]Surface, binding: Resource, serial: u32) callconv(.c) bool {
    const seat: *Seat = surface.*.server.*.seat;
    return wl.owner(Seat, binding) == seat and seat.focus == surface.*.popup.parent and
        !switcher.active(seat) and !seat.switcher_pointer_grab and seat.xdg_menu_target == 0 and !seat.xdg_menu_opener_grab and seat.grab.target == null and c.seat_take_serial(seat, c.wl_resource_get_client(binding), serial, c.INPUT_ACTION);
}

fn dropPointer(seat: *Seat) void {
    const pointer = seat.pointer orelse return;
    input.seat_leave(seat, pointer, 0, null);
    c.cursor_pointer(&seat.cursor, null);
    if (c.wl_pointer_get_version(pointer) >= c.WL_POINTER_RELEASE_SINCE_VERSION)
        c.wl_pointer_release(pointer)
    else
        c.wl_pointer_destroy(pointer);
    seat.pointer = null;
}

fn dropKeyboard(seat: *Seat) void {
    const keyboard = seat.keyboard orelse return;
    input.keyboardOut(seat, keyboard, 0, null);
    if (c.wl_keyboard_get_version(keyboard) >= c.WL_KEYBOARD_RELEASE_SINCE_VERSION)
        c.wl_keyboard_release(keyboard)
    else
        c.wl_keyboard_destroy(keyboard);
    seat.keyboard = null;
    if (seat.keymap >= 0) _ = std.c.close(seat.keymap);
    seat.keymap = -1;
    seat.rate = 0;
    seat.delay = 0;
}

fn parentCapabilities(data: ?*anyopaque, parent: Parent, flags: u32) callconv(.c) void {
    const seat = from(data);
    if (flags & c.WL_SEAT_CAPABILITY_POINTER == 0) {
        dropPointer(seat);
    } else if (seat.pointer == null) {
        seat.pointer = c.wl_seat_get_pointer(parent);
        c.cursor_pointer(&seat.cursor, seat.pointer);
        if (seat.pointer) |pointer| _ = c.wl_pointer_add_listener(pointer, &c.seat_pointer_events, seat);
    }
    if (flags & c.WL_SEAT_CAPABILITY_KEYBOARD == 0) {
        dropKeyboard(seat);
    } else if (seat.keyboard == null) {
        seat.keyboard = c.wl_seat_get_keyboard(parent);
        if (seat.keyboard) |keyboard| _ = c.wl_keyboard_add_listener(keyboard, &input.seat_keyboard_events, seat);
    }
    c.touch_capability(&seat.touch, parent, flags & c.WL_SEAT_CAPABILITY_TOUCH != 0);
    // Touch also drives an emulated pointer.
    var available: u32 = 0;
    if (seat.touch.parent != null) available |= c.WL_SEAT_CAPABILITY_TOUCH | c.WL_SEAT_CAPABILITY_POINTER;
    if (seat.pointer != null) available |= c.WL_SEAT_CAPABILITY_POINTER;
    if (seat.keyboard != null) available |= c.WL_SEAT_CAPABILITY_KEYBOARD;
    seat_capabilities(seat, available);
}

export fn seat_capabilities(seat: *Seat, flags: u32) void {
    c.pointer_sync(seat);
    seat.capabilities = flags;
    seat.observed |= flags;
    var bindings = wl.Resources.init(&seat.bindings);
    while (bindings.next()) |resource| c.wl_seat_send_capabilities(resource, flags);
}

fn parentName(_: ?*anyopaque, _: Parent, _: [*c]const u8) callconv(.c) void {}

const parent_events: c.struct_wl_seat_listener = .{ .capabilities = parentCapabilities, .name = parentName };

export fn seat_bind_parent(seat: *Seat, registry: ?*c.struct_wl_registry, name: u32, version: u32) void {
    if (seat.parent != null) return;
    seat.name = name;
    seat.parent = @ptrCast(c.wl_registry_bind(registry, name, &c.wl_seat_interface, @min(version, seat_version)));
    if (seat.parent) |parent| _ = c.wl_seat_add_listener(parent, &parent_events, seat);
}

export fn seat_remove_parent(seat: *Seat, name: u32) void {
    const parent = seat.parent orelse return;
    if (seat.name != name) return;
    parentCapabilities(seat, parent, 0);
    c.wl_seat_destroy(parent);
    seat.parent = null;
}

fn unbind(resource: Resource) callconv(.c) void {
    c.wl_list_remove(c.wl_resource_get_link(resource));
}

fn bindResource(client: Client, id: u32, version: c_int, interface: *const c.struct_wl_interface, requests: *const anyopaque, seat: *Seat, list: *c.struct_wl_list) Resource {
    const resource = wl.create_version(client, id, @intCast(version), interface, requests, seat, unbind);
    if (resource != null) c.wl_list_insert(list, c.wl_resource_get_link(resource));
    return resource;
}

// A client may ask for any device the seat has ever announced.
fn observed(seat: *const Seat, binding: Resource, capability: u32, message: [*:0]const u8) bool {
    if (seat.observed & capability != 0) return true;
    c.wl_resource_post_error(binding, c.WL_SEAT_ERROR_MISSING_CAPABILITY, message);
    return false;
}

const pointer_requests: c.struct_wl_pointer_interface = .{ .set_cursor = c.cursor_set, .release = wl.destroy_request };

fn getPointer(client: Client, binding: Resource, id: u32) callconv(.c) void {
    const seat = wl.owner(Seat, binding).?;
    if (!observed(seat, binding, c.WL_SEAT_CAPABILITY_POINTER, "no pointer device")) return;
    const resource = bindResource(client, id, c.wl_resource_get_version(binding), &c.wl_pointer_interface, &pointer_requests, seat, &seat.pointers);
    if (resource != null and wl.owns(resource, seat.hover)) focus.pointerEnter(seat, resource, seat.cursor.child_serial);
}

const keyboard_requests: c.struct_wl_keyboard_interface = .{ .release = wl.destroy_request };

fn getKeyboard(client: Client, binding: Resource, id: u32) callconv(.c) void {
    const seat = wl.owner(Seat, binding).?;
    if (!observed(seat, binding, c.WL_SEAT_CAPABILITY_KEYBOARD, "no keyboard device")) return;
    const version = c.wl_resource_get_version(binding);
    const resource = bindResource(client, id, version, &c.wl_keyboard_interface, &keyboard_requests, seat, &seat.keyboards);
    if (resource == null) return;
    if (version >= c.WL_KEYBOARD_REPEAT_INFO_SINCE_VERSION) c.wl_keyboard_send_repeat_info(resource, seat.rate, seat.delay);
    if (seat.keymap >= 0) c.wl_keyboard_send_keymap(resource, seat.format, seat.keymap, seat.size);
    if (wl.owns(resource, seat.focus)) focus.keyboardEnter(seat, resource, focus.nextSerial(seat));
}

fn getTouch(client: Client, binding: Resource, id: u32) callconv(.c) void {
    const seat = wl.owner(Seat, binding).?;
    if (observed(seat, binding, c.WL_SEAT_CAPABILITY_TOUCH, "no touch device")) c.touch_bind(&seat.touch, client, binding, id);
}

const seat_requests: c.struct_wl_seat_interface = .{
    .get_pointer = getPointer,
    .get_keyboard = getKeyboard,
    .get_touch = getTouch,
    .release = wl.destroy_request,
};

fn bind(client: Client, data: ?*anyopaque, version: u32, id: u32) callconv(.c) void {
    const seat = from(data);
    const binding = bindResource(client, id, @intCast(version), &c.wl_seat_interface, &seat_requests, seat, &seat.bindings);
    if (binding == null) return;
    if (version >= c.WL_SEAT_NAME_SINCE_VERSION) c.wl_seat_send_name(binding, "native");
    c.wl_seat_send_capabilities(binding, seat.capabilities);
}

fn polkitSeatReady(raw: [*c]Seat) callconv(.c) bool {
    const seat: *Seat = raw;
    return seat.active and seat.capabilities & c.WL_SEAT_CAPABILITY_KEYBOARD != 0;
}

// The session lock starts from a clean seat; nothing held may reach it.
fn resetInput(raw: [*c]Seat) callconv(.c) void {
    const seat: *Seat = raw;
    if (comptime @hasDecl(@import("root"), "Host")) @import("native_pair_presentation.zig").clear(seat.server, true);
    if (seat.server.*.cancel_test_buttons) |cancel| cancel(seat.server.*.direct_input_owner, true);
    if (seat.server.*.cancel_test_keys) |cancel| cancel(seat.server.*.direct_input_owner, true);
    if (seat.server.*.cancel_test_scroll) |cancel| cancel(seat.server.*.direct_input_owner, true);
    if (seat.server.*.cancel_kinetic_scroll) |cancel| cancel(seat.server.*.direct_input_owner);
    if (seat.server.*.forget_outside_keys) |forget| forget(seat);
    seat.start_tap = 0;
    // A private modal owns the remaining releases, not the gesture tracker.
    if (seat.server.*.locker != null and seat.server.*.locker.*.origin == c.LOCK_POLKIT)
        seat.gesture_keys = @splat(0);
    switcher.reset(seat);
    windows.resetMenu(seat);
    seat.touch.emulating = false;
    c.seat_touch_events.cancel.?(&seat.touch, null);
    if (seat.server.*.forget_virtual_buttons) |forget| forget(seat);
    // A cancelled rim grab still owns its outstanding physical releases.
    if (!seat.band_buttons) seat.buttons = 0;
    seat.presses +%= 1;
    seat.press_serial = 0;
    inline for (.{ "panel_hover", "panel_grab", "desktop_grab", "dismiss_grab", "consumed_escape" }) |flag| @field(seat, flag) = false;
    seat.keys.size = 0;
    seat.activation = .{};
    seat.selected = null;
    @import("native_pending_focus.zig").clear(seat.server);
    focus.hover(seat, null);
    focus.focus(seat, null);
    c.drag_cancel(seat);
    grab.end(seat, true);
    if (focus.grabRoot(seat)) |popup| c.popup_dismiss(popup);
    c.desktop_motion(seat.server, 0, 0, false);
}

export fn seat_init(server: *Server) bool {
    const seat = alloc.create(Seat) catch return false;
    seat.* = .{ .server = server, .keymap = -1 };
    seat.cursor.server = server;
    seat.touch.server = server;
    c.wl_list_init(&seat.touch.devices);
    c.wl_list_init(&seat.protocols.receivers);
    c.wl_list_init(&seat.gestures);
    c.wl_list_init(&seat.text.inputs);
    c.wl_array_init(&seat.keys);
    c.wl_list_init(&seat.bindings);
    c.wl_list_init(&seat.pointers);
    c.wl_list_init(&seat.keyboards);
    server.seat = seat;
    server.reset_input = resetInput;
    server.polkit_seat_ready = polkitSeatReady;
    server.sync_focus = input.sceneChanged;
    server.dock_allowed = windows.dockAllowed;
    server.show_window = windows.showWindow;
    server.ask_workspace = windows.askWorkspace;
    server.show_workspace = windows.showWorkspace;
    server.begin_grab = grab.begin;
    server.x11_grab = grab.x11;
    server.snap_preview_target = grab.previewTarget;
    server.forget_grab = grab.forget;
    server.benchmark_grab = grab.benchmark;
    server.allow_popup = allowPopup;
    server.show_window_menu = windows.showMenu;
    server.switcher_valid = switcher.valid;
    return c.idle_init(seat) and c.shortcuts_init(seat) and c.virtual_pointer_init(seat) and c.activation_init(seat) and c.clipboard_init(seat, server.display) and
        c.wl_global_create(server.display, &c.wl_seat_interface, seat_version, seat, bind) != null;
}

export fn seat_finish(finished: ?*Seat) void {
    const seat = finished orelse return;
    // Child resources have already been destroyed.
    seat.server.*.clipboard_access_changed = null;
    seat.server.*.benchmark_grab = null;
    seat.server.*.show_window_menu = null;
    seat.server.*.switcher_valid = null;
    switcher.reset(seat);
    windows.resetMenu(seat);
    seat.server.*.snap_preview_target = null;
    seat.server.*.forget_grab = null;
    if (comptime @hasDecl(@import("root"), "Host")) {
        if (seat.grab.magnet_timer) |timer| _ = c.wl_event_source_remove(timer);
    }
    seat.grab = .{};
    seat.hover = null;
    seat.focus = null;
    seat.selected = null;
    seat_remove_parent(seat, seat.name);
    if (seat.keymap >= 0) _ = std.c.close(seat.keymap);
    c.pointer_finish(seat);
    c.text_finish(seat);
    c.cursor_finish(&seat.cursor);
    c.wl_array_release(&seat.keys);
    alloc.destroy(seat);
}
