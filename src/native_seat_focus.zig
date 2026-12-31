// Pointer and keyboard focus follow the displayed scene. Shell panels, the
// desktop, popup grabs, modal owners and the session lock may redirect them.
const std = @import("std");
const c = @import("native_scene");
const isWindow = @import("native_surface_role.zig").isWindow;
const PolkitKeys = @import("native_polkit_keys.zig");
const pending = @import("native_pending_focus.zig");
const switcher = @import("native_switcher.zig");
const windows = @import("native_seat_windows.zig");
const workspace = @import("native_workspace.zig");
const wl = @import("native_resource.zig");
const trace = @import("native_relative_trace.zig");
const border_trace = @import("native_border_input_trace.zig");
const Seat = c.struct_seat;
const Server = c.struct_server;
const Surface = c.struct_surface;
const Resource = wl.Resource;
const Host = c.struct_desktop_host;
const Devices = wl.Resources;

pub fn hostOf(seat: *const Seat) ?*const Host {
    return seat.server.*.desktop_input;
}

pub fn nextSerial(seat: *const Seat) u32 {
    return c.wl_display_next_serial(seat.server.*.display);
}

pub fn mapped(candidate: ?*const Surface) bool {
    const surface = candidate orelse return false;
    return surface.root != null and surface.base != null and workspace.visible(surface.root) and (!surface.root.*.ime_role or surface.root.*.ime_visible);
}

pub fn sendFrame(resource: Resource) void {
    _ = wl.sendPointerFrame(resource);
}

// The outermost popup of the current grab chain.
pub fn grabRoot(seat: *Seat) ?*Surface {
    var popup: *Surface = c.popup_grab(seat.server) orelse return null;
    while (popup.popup.parent) |parent| {
        if (!parent.*.popup.grabbed) break;
        popup = parent;
    }
    return popup;
}

pub fn pointerEnter(seat: *Seat, resource: Resource, event: u32) void {
    if (trace.interested(seat)) trace.note(.focus, "event=enter serial={d} surface={d} x256={d} y256={d}", .{
        event, trace.surfaceId(seat.hover), seat.sx, seat.sy,
    });
    c.wl_pointer_send_enter(resource, event, seat.hover.*.base, seat.sx, seat.sy);
    sendFrame(resource);
}

pub fn hover(seat: *Seat, requested: ?*Surface) void {
    const target: ?*Surface = if (PolkitKeys.current(seat) != null) null else requested;
    if (seat.hover == @as([*c]Surface, target)) return;
    // The actual XDG move/resize, DnD and window-menu handlers consume
    // the press serial before intentionally retiring pointer hover. They
    // are not owner loss; the private button lease checks their origin.
    const takeover = target == null and (seat.grab.target != null or seat.transfer != null or seat.xdg_menu_opener_grab);
    if (!takeover) if (seat.server.*.cancel_test_buttons) |cancel| cancel(seat.server.*.direct_input_owner, false);
    if (seat.hover == @as([*c]Surface, target)) return;
    // Finish an authorized test finger sequence on its old hover, never on
    // the new client. The callback is null outside the private fixture.
    if (seat.server.*.cancel_test_scroll) |cancel| cancel(seat.server.*.direct_input_owner, false);
    c.gestures_leave(seat, target);
    const trace_before = border_trace.focusBefore(seat, target, false);
    var left: u32 = 0;
    var entered: u32 = 0;
    defer border_trace.focusAfter(seat, trace_before, false, left, entered);
    seat.selection_enter_serial = 0;
    const leave = nextSerial(seat);
    const enter = nextSerial(seat);
    var leaving = Devices.init(&seat.pointers);
    while (leaving.next()) |resource| {
        if (!wl.owns(resource, seat.hover)) continue;
        if (trace.interested(seat)) trace.note(.focus, "event=leave serial={d} surface={d}", .{ leave, trace.surfaceId(seat.hover) });
        c.wl_pointer_send_leave(resource, leave, seat.hover.*.base);
        if (trace_before != null) left +|= 1;
        sendFrame(resource);
    }
    c.seat_reset_scroll(seat);
    seat.hover = target;
    c.cursor_focus(&seat.cursor, target, enter);
    var entering = Devices.init(&seat.pointers);
    while (entering.next()) |resource| {
        if (wl.owns(resource, target)) {
            pointerEnter(seat, resource, enter);
            if (trace_before != null) entered +|= 1;
            c.remember_selection_enter(seat, resource, enter);
        }
    }
}

pub fn sendModifiers(seat: *Seat, resource: Resource, event: u32) void {
    c.wl_keyboard_send_modifiers(resource, event, seat.depressed, seat.latched, seat.locked, seat.group);
}

pub fn keyboardEnter(seat: *Seat, resource: Resource, event: u32) void {
    c.wl_keyboard_send_enter(resource, event, seat.focus.*.base, &seat.keys);
    sendModifiers(seat, resource, event);
}

pub fn desktopModifiers(seat: *Seat) void {
    const host = hostOf(seat) orelse return;
    host.modifiers.?(host.context, seat.depressed, seat.latched, seat.locked, seat.group);
}

fn desktopFocus(seat: *Seat, target: ?*Surface) void {
    const host = hostOf(seat);
    const desktop = host != null and seat.server.*.locker == null and seat.active and target == null and PolkitKeys.current(seat) == null;
    if (seat.desktop_focus == desktop) return;
    seat.start_tap = 0;
    seat.desktop_focus = desktop;
    if (desktop) return desktopModifiers(seat);
    if (host) |shell| {
        shell.blur.?(shell.context);
        c.desktop_changed(seat.server);
    }
}

pub fn focus(seat: *Seat, requested: ?*Surface) void {
    const target: ?*Surface = if (PolkitKeys.current(seat) != null) null else requested;
    if (seat.focus != @as([*c]Surface, target)) if (seat.server.*.cancel_test_buttons) |cancel|
        cancel(seat.server.*.direct_input_owner, false);
    if (seat.focus != @as([*c]Surface, target)) if (seat.server.*.cancel_test_keys) |cancel|
        cancel(seat.server.*.direct_input_owner, false);
    desktopFocus(seat, target);
    if (seat.focus != @as([*c]Surface, target)) {
        const trace_before = border_trace.focusBefore(seat, target, true);
        var left: u32 = 0;
        var entered: u32 = 0;
        defer border_trace.focusAfter(seat, trace_before, true, left, entered);
        seat.start_tap = 0;
        if (!switcher.handoff(seat, target)) _ = switcher.cancel(seat);
        const leave = nextSerial(seat);
        const enter = nextSerial(seat);
        var leaving = Devices.init(&seat.keyboards);
        while (leaving.next()) |resource| {
            if (wl.owns(resource, seat.focus)) {
                c.wl_keyboard_send_leave(resource, leave, seat.focus.*.base);
                if (trace_before != null) left +|= 1;
            }
        }
        seat.focus = target;
        @import("native_state_note.zig").windows(seat.server);
        windows.clearMenuSerial(seat);
        windows.dismissXdgMenu(seat);
        c.seat_reset_serials(seat);
        c.window_focus(seat.server, target);
        var entering = Devices.init(&seat.keyboards);
        while (entering.next()) |resource| {
            if (wl.owns(resource, target)) {
                keyboardEnter(seat, resource, enter);
                if (trace_before != null) entered +|= 1;
            }
        }
        const selecting = target != null and seat.server.*.locker == null;
        c.clipboard_focus(seat, if (selecting) c.wl_resource_get_client(target.?.base) else null);
    }
    c.shortcuts_sync(seat);
    c.pointer_sync(seat);
    c.text_sync(seat);
}

fn surfaceBelow(seat: *Seat) ?*Surface {
    return c.surface_at(seat.server, seat.x, seat.y, &seat.sx, &seat.sy);
}

// Presses keep their target while it can still map the pointer.
fn holdsPointer(seat: *Seat) bool {
    return mapped(seat.hover) and c.surface_local(seat.hover, seat.x, seat.y, true, &seat.sx, &seat.sy);
}

fn syncLock(seat: *Seat) void {
    if (seat.buttons == 0) {
        const target = if (seat.inside) surfaceBelow(seat) else null;
        hover(seat, if (target != null and target.?.root.*.lock_head != null) target else null);
    } else if (!mapped(seat.hover) or seat.hover.*.root.*.lock_head == null or !holdsPointer(seat)) {
        hover(seat, null);
    }
    if (!mapped(seat.selected) or seat.selected.*.lock_head == null) seat.selected = null;
    if (seat.selected == null) {
        var surfaces = wl.Surfaces.init(&seat.server.*.surfaces);
        while (surfaces.next()) |surface| if (surface.lock_head != null and mapped(surface)) {
            seat.selected = surface;
            break;
        };
    }
    focus(seat, if (seat.active and seat.keymap >= 0) seat.selected else null);
}

// The X server handles keyboard grabs for its menus. Pointer delivery
// to an override-redirect window must not replace the managed selection.
pub fn selectable(surface: *Surface) bool {
    return !surface.x_unmanaged and !surface.ime_role and c.layer_accepts_focus(surface);
}

fn syncPointer(seat: *Seat, popup: ?*Surface) bool {
    if (switcher.active(seat) or seat.switcher_pointer_grab) {
        seat.panel_hover = false;
        _ = c.desktop_panel_motion(seat.server, 0, 0, false);
        hover(seat, null);
        c.desktop_motion(seat.server, 0, 0, false);
        return false;
    }
    const px = c.wl_fixed_to_double(seat.x);
    const py = c.wl_fixed_to_double(seat.y);
    if (seat.xdg_menu_target != 0 or seat.xdg_menu_opener_grab) {
        seat.panel_hover = c.desktop_panel_motion(seat.server, px, py, seat.inside and (seat.buttons == 0 or seat.panel_grab));
        hover(seat, null);
        c.desktop_motion(seat.server, 0, 0, false);
        return false;
    }
    // A game locked its pointer at the current surface. Scene refreshes
    // must not hit-test another window under that stationary anchor or send
    // a new absolute enter. Real modal, shell and keyboard focus changes
    // still release the lock through the ordinary constraint sync.
    if (popup == null and mapped(seat.hover) and c.pointer_holds_focus(seat)) {
        seat.panel_hover = false;
        _ = c.desktop_panel_motion(seat.server, 0, 0, false);
        c.desktop_motion(seat.server, 0, 0, false);
        return true;
    }
    // During a compositor-owned grab, do not send a fresh pointer enter to
    // the client under the anchor. A private benchmark grab has no button
    // serial, but must retain the same focus/cursor policy as a physical grab.
    const free = seat.buttons == 0 and seat.grab.target == null;
    const candidate = if (seat.text.shell_token != 0 and free and seat.inside) surfaceBelow(seat) else null;
    const ime_hit = if (candidate) |surface| surface.root != null and surface.root.*.ime_role and surface.root.*.ime_visible else false;
    seat.panel_hover = c.desktop_panel_motion(seat.server, px, py, !ime_hit and seat.inside and (free or seat.panel_grab));
    var covered_reach = false;
    if (free) {
        if (ime_hit) seat.panel_hover = false;
        var target = if (seat.panel_hover or !seat.inside) null else if (ime_hit) candidate else surfaceBelow(seat);
        if (popup) |grabbed| if (target) |surface| {
            if (surface.root != grabbed.popup.parent.*.root) target = null;
        };
        // A top floating frame's invisible resize reach is a real chrome
        // pointer target, even over a lower client. Retire that client's
        // cursor authority before advertising the resize cue. Do not
        // change keyboard focus until the deliberate left press.
        if (!ime_hit and target != null) if (@import("native_seat_input.zig").bandCandidate(seat)) |band_hit| {
            if (band_hit.outer_reach) {
                covered_reach = true;
                target = null;
            }
        };
        hover(seat, target);
    } else if (!holdsPointer(seat)) hover(seat, null);
    c.desktop_motion(seat.server, px, py, seat.inside and popup == null and seat.hover == null and
        !covered_reach and !seat.panel_hover and (free or seat.desktop_grab));
    return false;
}

// External lock retirement may have no absolute input report to refresh
// pointer focus. Do not send a synthetic motion or change keyboard selection.
export fn seat_pointer_lock_released(seat: *Seat) void {
    const server: *Server = seat.server;
    if (server.publish == null or server.locker != null) return;
    const previous = seat.hover;
    _ = syncPointer(seat, c.popup_grab(server));
    syncResizeCursor(seat);
    // If another target was picked, reconsider its constraint. On the same
    // surface do not immediately re-arm a persistent parent lock.
    if (seat.hover != previous) c.pointer_sync(seat);
}

// Moving, resizing or dragging. The focus moves on once it is over: the
// release of the last button always looks at the selection again.
fn holding(seat: *const Seat) bool {
    return seat.grab.target != null or seat.transfer != null;
}

// A window that asked for activation wins, then the topmost window.
fn chooseSelection(seat: *Seat) void {
    const server: *Server = seat.server;
    if (server.pending_focus != 0 and !(pending.yields(server) and holding(seat))) {
        var surfaces = wl.Surfaces.init(&server.surfaces);
        while (surfaces.next()) |surface| {
            if (surface.map_id != server.pending_focus or !mapped(surface)) continue;
            seat.selected = surface;
            server.desktop_selected = false;
            break;
        }
        pending.clear(server);
    }
    if (seat.selected == null and !server.desktop_selected) {
        var link: *c.struct_wl_list = server.stack.prev;
        while (link != &server.stack) : (link = link.prev) {
            const view: *c.struct_scene_view = @fieldParentPtr("link", link);
            const surface: *Surface = view.surface orelse continue;
            if (!isWindow(surface) or !mapped(surface)) continue;
            seat.selected = surface;
            break;
        }
    }
    if (seat.selected != null) seat.selected = c.window_modal(seat.selected);
}

// Re-evaluate on scene/focus changes as well as physical motion. Do not
// hold a resize cue after target retirement, lock or a client hand-off.
pub fn syncResizeCursor(seat: *Seat) void {
    if (comptime !@hasDecl(@import("root"), "Host") and !@hasDecl(@import("root"), "seat_band_fixture")) return;
    const grab = @import("native_seat_grab.zig");
    const input = @import("native_seat_input.zig");
    var edges: u32 = 0;
    // A segment that does something points; the others offer the hand if a drag
    // moves the window. A press
    // changes nothing until it travels.
    if (seat.grab.rim_button != 0) return;
    if (seat.panel_grab) if (hostOf(seat)) |host| if (host.panel_dragging) |dragging| {
        if (dragging(host.context)) return c.cursor_compositor_shape(&seat.cursor, c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_GRABBING);
    };
    if (seat.active and seat.inside and seat.server.*.locker == null and seat.band_buttons and seat.grab.target != null and seat.grab.interactive) {
        if (seat.grab.paired) return c.cursor_compositor_shape(&seat.cursor, c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_GRABBING);
        edges = seat.grab.edges;
    } else if (input.bandTarget(seat)) |target| {
        if (mapped(target.surface) and c.window_modal(target.surface) == target.surface) {
            if (target.seam) return c.cursor_compositor_shape(&seat.cursor, c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_GRAB);
            if (grab.acceptsBandResize(target)) edges = target.resize_edges;
            if (comptime @hasDecl(@import("root"), "Host")) if (target.title == null and target.resize_edges == 0) {
                // A tile's rim does neither then: a hand there would look like
                // the handle of the seam beside it.
                const shape: u32 = if (grab.band.slotAvailable(target.surface, target.slot))
                    c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_POINTER
                else if (grab.band.rimMoves(target.surface)) c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_GRAB else c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_DEFAULT;
                return c.cursor_compositor_shape(&seat.cursor, shape);
            };
        }
    }
    const value: u32 = switch (edges) {
        c.XDG_TOPLEVEL_RESIZE_EDGE_TOP => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_N_RESIZE,
        c.XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_S_RESIZE,
        c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_W_RESIZE,
        c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_E_RESIZE,
        c.XDG_TOPLEVEL_RESIZE_EDGE_TOP_LEFT => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_NW_RESIZE,
        c.XDG_TOPLEVEL_RESIZE_EDGE_TOP_RIGHT => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_NE_RESIZE,
        c.XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM_LEFT => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_SW_RESIZE,
        c.XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM_RIGHT => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_SE_RESIZE,
        else => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_DEFAULT,
    };
    c.cursor_compositor_shape(&seat.cursor, value);
}

pub fn sync(seat: *Seat) void {
    if (PolkitKeys.current(seat) != null) return;
    defer syncResizeCursor(seat);
    const server: *Server = seat.server;
    c.touch_sync(&seat.touch);
    if (server.locker != null) {
        _ = switcher.cancel(seat);
        windows.dismissXdgMenu(seat);
        return syncLock(seat);
    }
    _ = switcher.sync(seat);
    const xdg_menu = windows.syncXdgMenu(seat);
    c.drag_sync(seat);
    // A disappearing grab owner must not redirect its releases to a sibling.
    if (seat.grab.peer != null) {
        _ = @import("native_seat_grab.zig").validatePair(seat);
    } else if (seat.grab.target != null and !mapped(seat.grab.target)) seat.grab.target = null;
    const popup: ?*Surface = c.popup_grab(server);
    const held_lock = syncPointer(seat, popup);
    // Selection survives parent keyboard leave, but never child unmap.
    if (!mapped(seat.selected) or !selectable(seat.selected)) seat.selected = null;
    if (!seat.active or seat.keymap < 0) return;
    chooseSelection(seat);
    trackSelection(seat);
    const exclusive: ?*Surface = if (server.layer_count != 0) c.layer_keyboard(server) else null;
    var target: ?*Surface = exclusive orelse seat.selected;
    if (mapped(popup) and (exclusive == null or popup.?.root == @as([*c]Surface, exclusive))) target = popup;
    if (hostOf(seat)) |host| if (host.menu_open.?(host.context) and !xdg_menu) {
        target = null;
    };
    focus(seat, target);
    // Selection may have changed in this pass. If it released the retained
    // lock, pick the real pointer target now, not on the next input report.
    if (held_lock and !c.pointer_holds_focus(seat)) {
        _ = syncPointer(seat, popup);
        c.pointer_sync(seat);
    }
}

export fn seat_touch_focus(seat: *Seat, touched: ?*Surface) bool {
    if (PolkitKeys.current(seat) != null) return false;
    const server: *Server = seat.server;
    if (server.locker != null) {
        const target = touched orelse return false;
        if (target.root.*.lock_head == null) return false;
        seat.selected = target.root;
        syncLock(seat);
        return true;
    }
    if (switcher.active(seat) or seat.switcher_pointer_grab) {
        switcher.dismiss(seat);
        return false;
    }
    if (seat.xdg_menu_target != 0 or seat.xdg_menu_opener_grab) {
        windows.dismissXdgMenu(seat);
        return false;
    }
    if (hostOf(seat)) |host| if (host.menu_open.?(host.context)) return false;
    if (grabRoot(seat)) |popup| {
        if (touched == null or popup.root != touched.?.root) {
            c.popup_dismiss(popup);
            return false;
        }
    }
    const target = touched orelse return false;
    if (!selectable(target.root)) return true;
    server.desktop_selected = false;
    seat.selected = target.root;
    sync(seat);
    return true;
}

fn trackSelection(seat: *Seat) void {
    const id = if (seat.selected) |selected| selected.*.map_id else 0;
    if (seat.selection_id != id) {
        seat.selection_id = id;
        seat.selection_generation +%= 1;
    }
}

fn emojiAllowed(seat: *Seat) bool {
    const server: *Server = seat.server;
    return server.locker == null and seat.active and seat.keymap >= 0 and seat.shortcuts_active == null and
        seat.transfer == null and seat.grab.target == null and c.popup_grab(server) == null and
        (server.layer_count == 0 or c.layer_keyboard(server) == null);
}

pub fn emojiTarget(seat: *Seat) ?c.struct_emoji_target {
    if (!emojiAllowed(seat) or seat.buttons != 0) return null;
    trackSelection(seat);
    const selection = seat.selected;
    if (seat.focus != selection) return null;
    if (selection) |selected| {
        if (!mapped(selected) or !isWindow(selected) or selected.*.map_id == 0) return null;
        return .{ .map_id = selected.*.map_id, .generation = seat.selection_generation, .terminal = selected.*.app_id != null and std.mem.eql(u8, std.mem.span(selected.*.app_id), "rediwm-terminal"), .desktop = false };
    }
    return .{ .map_id = 0, .generation = seat.selection_generation, .terminal = false, .desktop = seat.server.*.desktop_selected };
}

pub fn emojiMatches(seat: *Seat, target: *const c.struct_emoji_target) bool {
    if (!emojiAllowed(seat)) return false;
    trackSelection(seat);
    if (target.generation != seat.selection_generation or target.map_id != seat.selection_id) return false;
    if (seat.server.*.pending_focus != 0 and seat.server.*.pending_focus != target.map_id) return false;
    if (target.map_id == 0) return seat.selected == null and target.desktop == seat.server.*.desktop_selected;
    const selected = seat.selected orelse return false;
    return mapped(selected) and selected.*.map_id == target.map_id and isWindow(selected);
}

export fn desktop_emoji_valid(server_raw: ?*anyopaque, target_raw: [*c]const c.struct_emoji_target) bool {
    const server: *Server = @ptrCast(@alignCast(server_raw orelse return false));
    const seat: *Seat = server.seat orelse return false;
    const target: *const c.struct_emoji_target = target_raw orelse return false;
    return emojiMatches(seat, target);
}

export fn desktop_emoji_paste(server_raw: ?*anyopaque, target_raw: [*c]const c.struct_emoji_target, code: u32, modifiers: u32, group: u32) bool {
    const server: *Server = @ptrCast(@alignCast(server_raw orelse return false));
    const seat: *Seat = server.seat orelse return false;
    const target: *const c.struct_emoji_target = target_raw orelse return false;
    if (target.map_id == 0 or modifiers == 0 or code > 767 or seat.keys.size != 0 or seat.buttons != 0 or !emojiMatches(seat, target)) return false;
    // The host has already dismissed its modal picker and published the
    // owned clipboard source. Restore focus normally before sending keys.
    sync(seat);
    if (!emojiMatches(seat, target) or seat.focus == null or seat.focus != seat.selected or seat.focus.*.map_id != target.map_id) return false;
    const modifier_serial = nextSerial(seat);
    const down_serial = nextSerial(seat);
    const up_serial = nextSerial(seat);
    const restore_serial = nextSerial(seat);
    const now = c.frame_time_ms();
    var sent = false;
    var keyboards = Devices.init(&seat.keyboards);
    while (keyboards.next()) |resource| {
        if (!wl.owns(resource, seat.focus)) continue;
        // Send only to the original focused client's keyboard resources.
        // Do not modify physical held keys or mint a privileged input serial.
        c.wl_keyboard_send_modifiers(resource, modifier_serial, modifiers, 0, seat.locked, group);
        c.wl_keyboard_send_key(resource, down_serial, now, code, c.WL_KEYBOARD_KEY_STATE_PRESSED);
        c.wl_keyboard_send_key(resource, up_serial, now, code, c.WL_KEYBOARD_KEY_STATE_RELEASED);
        sendModifiers(seat, resource, restore_serial);
        sent = true;
    }
    return sent;
}
