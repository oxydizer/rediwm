// Pointer and keyboard focus follow the displayed scene. Shell panels, the
// desktop, popup grabs, modal owners and the session lock may redirect them.
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const Seat = c.struct_seat;
const Server = c.struct_server;
const Surface = c.struct_surface;
const Resource = wl.Resource;
const Host = c.struct_desktop_host;
pub const Devices = wl.Iterator(c.struct_wl_resource, "link");

pub fn hostOf(seat: *const Seat) ?*const Host {
    return seat.server.*.desktop_input;
}

pub fn nextSerial(seat: *const Seat) u32 {
    return c.wl_display_next_serial(seat.server.*.display);
}

pub fn mapped(candidate: ?*const Surface) bool {
    const surface = candidate orelse return false;
    return surface.root != null and surface.base != null;
}

pub fn owns(device: Resource, candidate: ?*const Surface) bool {
    const target = candidate orelse return false;
    return target.base != null and c.wl_resource_get_client(device) == c.wl_resource_get_client(target.base);
}

pub fn sendFrame(resource: Resource) void {
    if (c.wl_resource_get_version(resource) >= c.WL_POINTER_FRAME_SINCE_VERSION) c.wl_pointer_send_frame(resource);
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
    c.wl_pointer_send_enter(resource, event, seat.hover.*.base, seat.sx, seat.sy);
    sendFrame(resource);
}

pub fn hover(seat: *Seat, target: ?*Surface) void {
    if (seat.hover == @as([*c]Surface, target)) return;
    const leave = nextSerial(seat);
    const enter = nextSerial(seat);
    var leaving = Devices.init(&seat.pointers);
    while (leaving.next()) |resource| {
        if (!owns(resource, seat.hover)) continue;
        c.wl_pointer_send_leave(resource, leave, seat.hover.*.base);
        sendFrame(resource);
    }
    c.seat_reset_scroll(seat);
    seat.hover = target;
    c.cursor_focus(&seat.cursor, target, enter);
    var entering = Devices.init(&seat.pointers);
    while (entering.next()) |resource| {
        if (owns(resource, target)) pointerEnter(seat, resource, enter);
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
    const desktop = host != null and seat.server.*.locker == null and seat.active and target == null;
    if (seat.desktop_focus == desktop) return;
    seat.desktop_focus = desktop;
    if (desktop) return desktopModifiers(seat);
    if (host) |shell| {
        shell.blur.?(shell.context);
        c.desktop_changed(seat.server);
    }
}

pub fn focus(seat: *Seat, target: ?*Surface) void {
    desktopFocus(seat, target);
    if (seat.focus != @as([*c]Surface, target)) {
        const leave = nextSerial(seat);
        const enter = nextSerial(seat);
        var leaving = Devices.init(&seat.keyboards);
        while (leaving.next()) |resource| {
            if (owns(resource, seat.focus)) c.wl_keyboard_send_leave(resource, leave, seat.focus.*.base);
        }
        seat.focus = target;
        c.seat_reset_serials(seat);
        c.window_focus(seat.server, target);
        var entering = Devices.init(&seat.keyboards);
        while (entering.next()) |resource| {
            if (owns(resource, target)) keyboardEnter(seat, resource, enter);
        }
        const selecting = target != null and seat.server.*.locker == null;
        c.clipboard_focus(seat, if (selecting) c.wl_resource_get_client(target.?.base) else null);
    }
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
    return !surface.x_unmanaged and c.layer_accepts_focus(surface);
}

fn syncPointer(seat: *Seat, popup: ?*Surface) void {
    const px = c.wl_fixed_to_double(seat.x);
    const py = c.wl_fixed_to_double(seat.y);
    seat.panel_hover = c.desktop_panel_motion(seat.server, px, py, seat.inside and (seat.buttons == 0 or seat.panel_grab));
    if (seat.buttons == 0) {
        var target = if (seat.panel_hover or !seat.inside) null else surfaceBelow(seat);
        if (popup) |grabbed| if (target) |surface| {
            if (surface.root != grabbed.popup.parent.*.root) target = null;
        };
        hover(seat, target);
    } else if (!holdsPointer(seat)) hover(seat, null);
    c.desktop_motion(seat.server, px, py, seat.inside and popup == null and seat.hover == null and
        !seat.panel_hover and (seat.buttons == 0 or seat.desktop_grab));
}

// A window that asked for activation wins, then the topmost window.
fn chooseSelection(seat: *Seat) void {
    const server: *Server = seat.server;
    if (server.pending_focus != 0) {
        var surfaces = wl.Surfaces.init(&server.surfaces);
        while (surfaces.next()) |surface| {
            if (surface.map_id != server.pending_focus or !mapped(surface)) continue;
            seat.selected = surface;
            server.desktop_selected = false;
            break;
        }
        server.pending_focus = 0;
    }
    if (seat.selected == null and !server.desktop_selected) {
        var link: *c.struct_wl_list = server.stack.prev;
        while (link != &server.stack) : (link = link.prev) {
            const view: *c.struct_scene_view = @fieldParentPtr("link", link);
            const surface: *Surface = view.surface orelse continue;
            if (!c.is_window(surface) or !mapped(surface)) continue;
            seat.selected = surface;
            break;
        }
    }
    if (seat.selected != null) seat.selected = c.window_modal(seat.selected);
}

pub fn sync(seat: *Seat) void {
    const server: *Server = seat.server;
    c.touch_sync(&seat.touch);
    if (server.locker != null) return syncLock(seat);
    c.drag_sync(seat);
    // A disappearing grab owner must not redirect its releases to a sibling.
    if (seat.grab.target != null and !mapped(seat.grab.target)) seat.grab.target = null;
    const popup: ?*Surface = c.popup_grab(server);
    syncPointer(seat, popup);
    // Selection survives parent keyboard leave, but never child unmap.
    if (!mapped(seat.selected) or !selectable(seat.selected)) seat.selected = null;
    if (!seat.active or seat.keymap < 0) return;
    chooseSelection(seat);
    const exclusive: ?*Surface = if (server.layer_count != 0) c.layer_keyboard(server) else null;
    var target: ?*Surface = exclusive orelse seat.selected;
    if (mapped(popup) and (exclusive == null or popup.?.root == @as([*c]Surface, exclusive))) target = popup;
    if (hostOf(seat)) |host| if (host.menu_open.?(host.context)) {
        target = null;
    };
    focus(seat, target);
}

export fn seat_touch_focus(seat: *Seat, touched: ?*Surface) bool {
    const server: *Server = seat.server;
    if (server.locker != null) {
        const target = touched orelse return false;
        if (target.root.*.lock_head == null) return false;
        seat.selected = target.root;
        syncLock(seat);
        return true;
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
