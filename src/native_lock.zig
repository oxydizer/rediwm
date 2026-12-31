// A dead client leaves the guard in place. Only a matching presentation
// can confirm coverage, and local recovery prevents further client takeover.
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const Server = c.struct_server;
const Surface = c.struct_surface;
const R = wl.Resource;
const Client = wl.Client;

// Borrow lock-scene exclusion only. Never announce a session lock, confirm
// lock coverage, accept a lock client or invoke PAM for this modal owner.
fn polkit(server: *Server) bool {
    return server.locker != null and server.locker.*.origin == c.LOCK_POLKIT;
}

fn cancelPolkit(server: *Server) void {
    if (polkit(server)) server.desktop_input.*.polkit_cancel.?(server.desktop_input.*.context);
}

export fn desktop_polkit_begin(raw: *anyopaque) bool {
    const server: *Server = @ptrCast(@alignCast(raw));
    const seat = server.seat orelse return false;
    if (server.locker != null or server.capture_suspended or server.failed != 0 or
        server.publish == null or server.head_count == 0 or server.desktop_input == null or
        server.direct_input_owner == null or !seat.active or
        server.desktop_input.*.polkit_cancel == null or server.desktop_input.*.polkit_key == null) return false;
    server.guard_view = null;
    engage(server, c.LOCK_POLKIT);
    // Releases of pre-prompt keys will be swallowed by the guard. Retire
    // shortcut bookkeeping without altering Input.held or physical XKB.
    seat.gesture_keys = @splat(0);
    return true;
}

export fn desktop_polkit_end(raw: *anyopaque) void {
    const server: *Server = @ptrCast(@alignCast(raw));
    if (!polkit(server)) return;
    server.guard_view = null;
    release(server);
}

export fn lock_ticket(server: *Server) u64 {
    const guard = server.locker;
    return if (guard != null and guard.*.origin != c.LOCK_POLKIT and !guard.*.covered) guard.*.epoch else 0;
}
export fn lock_presented(server: *Server, epoch: u64) void {
    if (epoch == 0 or epoch != lock_ticket(server)) return;
    const guard: *c.struct_lock = server.locker;
    guard.covered = true;
    if (guard.client != null) c.ext_session_lock_v1_send_locked(guard.client);
    const host = server.desktop_input;
    if (host != null) if (host.*.lock_covered) |notify| notify(host.*.context);
}

fn configure(surface: *Surface) void {
    const Entry = c.struct_window_configure;
    const slot = c.wl_array_add(&surface.serials, @sizeOf(Entry)) orelse return c.wl_resource_post_no_memory(surface.lock_surface);
    const entry: *Entry = @ptrCast(@alignCast(slot));
    entry.* = .{ .serial = c.wl_display_next_serial(surface.server.*.display), .box = surface.lock_head.*.box };
    c.ext_session_lock_surface_v1_send_configure(surface.lock_surface, entry.serial, @intCast(entry.box.width), @intCast(entry.box.height));
}
export fn lock_resize(server: *Server) void {
    if (server.locker == null) return;
    var it = wl.Surfaces.init(&server.surfaces);
    while (it.next()) |surface| if (surface.lock_head != null) configure(surface);
}
fn ack(_: Client, r: R, serial: u32) callconv(.c) void {
    const surface = wl.owner(Surface, r) orelse return;
    if (!c.window_take_configure(surface, serial)) c.wl_resource_post_error(r, c.EXT_SESSION_LOCK_SURFACE_V1_ERROR_INVALID_SERIAL, "invalid configure");
}
export fn lock_validate(surface: *Surface, update: *const c.struct_update) bool {
    const role = surface.lock_surface;
    if (role == null) return true;
    if (surface.phase != c.ACKED) {
        c.wl_resource_post_error(role, c.EXT_SESSION_LOCK_SURFACE_V1_ERROR_COMMIT_BEFORE_FIRST_ACK, "configure not acknowledged");
        return false;
    }
    if (update.image == null) {
        c.wl_resource_post_error(role, c.EXT_SESSION_LOCK_SURFACE_V1_ERROR_NULL_BUFFER, "lock surface needs a buffer");
        return false;
    }
    const box = if (update.window.ack.serial != 0) update.window.ack.box else surface.lock_size;
    if (box.width != update.width or box.height != update.height) {
        c.wl_resource_post_error(role, c.EXT_SESSION_LOCK_SURFACE_V1_ERROR_DIMENSIONS_MISMATCH, "incorrect lock surface size");
        return false;
    }
    surface.lock_size = box;
    return true;
}
export fn lock_forget(surface: *Surface) void {
    if (surface.lock_surface == null) return;
    c.wl_resource_set_user_data(surface.lock_surface, null);
    surface.lock_surface = null;
    surface.lock_head = null;
    c.rediwm_node_set_enabled(&surface.tree.*.node, false);
}
export fn lock_output_gone(head: *c.struct_output_head) void {
    cancelPolkit(head.server);
    var it = wl.Surfaces.init(&head.server.*.surfaces);
    while (it.next()) |surface| if (surface.lock_head == head) lock_forget(surface);
}
fn surfaceGone(r: R) callconv(.c) void {
    const surface = wl.owner(Surface, r) orelse return;
    lock_forget(surface);
    @import("native_repaint_origin.zig").emit(surface.server, .lock_surface_gone);
}
const surfaces = c.struct_ext_session_lock_surface_v1_interface{ .destroy = wl.destroy_request, .ack_configure = ack };
fn getSurface(client: Client, r: R, id: u32, base: R, output: R) callconv(.c) void {
    const server = wl.owner(Server, r);
    const head = wl.owner(c.struct_output_head, output);
    if (server == null or head == null) {
        _ = wl.create_resource(client, id, &c.ext_session_lock_surface_v1_interface, &surfaces, null, null);
        return;
    }
    const surface = wl.owner(Surface, base).?;
    if (surface.role != null or surface.constructed or surface.was_child or surface.lock_role or surface.cursor_role or surface.drag_role)
        return c.wl_resource_post_error(r, c.EXT_SESSION_LOCK_V1_ERROR_ROLE, "surface already has a role");
    if (surface.committed or surface.attached)
        return c.wl_resource_post_error(r, c.EXT_SESSION_LOCK_V1_ERROR_ALREADY_CONSTRUCTED, "surface already used");
    var it = wl.Surfaces.init(&server.?.surfaces);
    while (it.next()) |other| if (other.lock_head == head.?) return c.wl_resource_post_error(r, c.EXT_SESSION_LOCK_V1_ERROR_DUPLICATE_OUTPUT, "duplicate lock surface");
    surface.lock_surface = wl.create_resource(client, id, &c.ext_session_lock_surface_v1_interface, &surfaces, surface, surfaceGone);
    if (surface.lock_surface == null) return;
    surface.lock_role = true;
    surface.lock_head = head.?;
    configure(surface);
}
fn detach(server: *Server) void {
    var it = wl.Surfaces.init(&server.surfaces);
    while (it.next()) |surface| lock_forget(surface);
    server.locker.*.client = null;
}
fn abandoned(r: R) callconv(.c) void {
    const server = wl.owner(Server, r) orelse return;
    if (server.locker == null or server.locker.*.client != r) return;
    detach(server);
    if (server.publish == null) return;
    server.reset_input.?(server.seat);
    @import("native_repaint_origin.zig").emit(server, .lock_abandoned);
}
fn destroyLock(_: Client, r: R) callconv(.c) void {
    if (wl.owner(Server, r)) |server| {
        if (server.locker.*.covered) return c.wl_resource_post_error(r, c.EXT_SESSION_LOCK_V1_ERROR_INVALID_DESTROY, "unlock required");
    }
    c.wl_resource_destroy(r);
}
fn release(server: *Server) void {
    server.reset_input.?(server.seat);
    @import("native_pending_focus.zig").grant(server, server.locker.*.restore_id);
    server.locker = null;
    if (server.clipboard_access_changed) |notify| notify(server.seat);
    const host = server.desktop_input;
    if (server.guard.origin != c.LOCK_POLKIT) host.*.announce_lock.?(host.*.context, false);
    c.desktop_windows_changed(server);
    @import("native_repaint_origin.zig").emit(server, .lock_release);
}
export fn desktop_guard_authenticated(server: *Server) void {
    const guard = server.locker;
    if (guard != null and guard.*.origin == c.LOCK_BUILTIN and guard.*.client == null) release(server);
}
fn unlock(_: Client, r: R) callconv(.c) void {
    const server = wl.owner(Server, r);
    if (server == null or server.?.locker == null or server.?.locker.*.client != r or !server.?.locker.*.covered)
        return c.wl_resource_post_error(r, c.EXT_SESSION_LOCK_V1_ERROR_INVALID_UNLOCK, "lock not confirmed");
    detach(server.?);
    c.wl_resource_destroy(r);
    release(server.?);
}
fn engage(server: *Server, origin: c.enum_lock_origin) void {
    // Announce protection before changing capture, input or scene state.
    const host = server.desktop_input;
    if (origin != c.LOCK_POLKIT) host.*.announce_lock.?(host.*.context, true);
    server.locker = &server.guard;
    if (comptime @hasDecl(@import("root"), "Host"))
        @import("native_auto_layout.zig").cancelInvisibleSlides(server);
    if (server.clipboard_access_changed) |notify| notify(server.seat);
    c.desktop_stop_capture(server);
    server.lock_epoch +%= 1;
    server.guard = .{ .origin = origin, .restore_id = server.focused_window, .epoch = server.lock_epoch };
    server.reset_input.?(server.seat);
    c.desktop_windows_changed(server);
}
export fn lock_key(server: *Server, code: u32, pressed: bool) bool {
    const guard = server.locker;
    if (guard == null or guard.*.client != null) return false;
    if (guard.*.origin == c.LOCK_POLKIT) return true; // only direct Input.key supplies prompt keys
    const host = server.desktop_input;
    if (!pressed or host == null or host.*.guard_key == null) return true;
    if (guard.*.origin == c.LOCK_CLIENT) {
        guard.*.origin = c.LOCK_BUILTIN;
        @import("native_repaint_origin.zig").emit(server, .lock_lock_key);
    } else if (server.guard_view != null) host.*.guard_key.?(host.*.context, code);
    return true;
}
export fn lock_local(server: *Server) void {
    cancelPolkit(server);
    if (server.locker != null or server.desktop_input == null or server.desktop_input.*.guard_key == null) return;
    engage(server, c.LOCK_BUILTIN);
    @import("native_repaint_origin.zig").emit(server, .lock_lock_local);
}
export fn desktop_lock_pending(server: *Server) bool {
    lock_local(server);
    if (server.head_count == 0) lock_presented(server, lock_ticket(server));
    return lock_ticket(server) != 0;
}
export fn desktop_request_cover(server: *Server) void {
    @import("native_repaint_origin.zig").emit(server, .lock_desktop_request_cover);
}
const locks = c.struct_ext_session_lock_v1_interface{ .destroy = destroyLock, .get_lock_surface = getSurface, .unlock_and_destroy = unlock };
fn requestLock(client: Client, manager: R, id: u32) callconv(.c) void {
    const server = wl.owner(Server, manager).?;
    cancelPolkit(server);
    const guard = server.locker;
    const accept = guard == null or (guard.*.origin == c.LOCK_CLIENT and guard.*.client == null);
    const r = wl.create_resource(client, id, &c.ext_session_lock_v1_interface, &locks, if (accept) server else null, abandoned);
    if (r == null) return;
    if (!accept) return c.ext_session_lock_v1_send_finished(r);
    if (guard == null) engage(server, c.LOCK_CLIENT);
    server.locker.*.client = r;
    server.locker.*.covered = false;
    server.lock_epoch +%= 1;
    server.locker.*.epoch = server.lock_epoch;
    @import("native_repaint_origin.zig").emit(server, .lock_request_lock);
    if (server.head_count == 0) lock_presented(server, lock_ticket(server));
}
const managers = c.struct_ext_session_lock_manager_v1_interface{ .destroy = wl.destroy_request, .lock = requestLock };
fn bind(client: Client, data: ?*anyopaque, _: u32, id: u32) callconv(.c) void {
    _ = wl.create_resource(client, id, &c.ext_session_lock_manager_v1_interface, &managers, data, null);
}
export fn lock_init(server: *Server) bool {
    if (server.desktop_input.*.startup_locked) engage(server, c.LOCK_BUILTIN);
    if (!server.presentation_available) return true;
    return c.wl_global_create(server.display, &c.ext_session_lock_manager_v1_interface, 1, server, bind) != null;
}
