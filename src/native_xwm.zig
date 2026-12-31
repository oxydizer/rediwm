// Private rootless Xwayland connection. The supervisor owns the X listener
// and process lifetime. Only its Wayland socket may bind xwayland_shell_v1.
const std = @import("std");
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const windows = @import("native_xwm_windows.zig");
const alloc = std.heap.c_allocator;
const Server = c.struct_server;
const Host = c.struct_desktop_host;
const Surface = c.struct_surface;
const Source = ?*c.struct_wl_event_source;
const Atom = c.xcb_atom_t;
const Connection = ?*c.xcb_connection_t;

const startup_timeout_ms = 10_000;

pub const Atoms = struct {
    serial: Atom = 0,
    protocols: Atom = 0,
    delete_window: Atom = 0,
    net_state: Atom = 0,
    wm_state: Atom = 0,
    modal: Atom = 0,
    fullscreen: Atom = 0,
    horizontal: Atom = 0,
    vertical: Atom = 0,
    pid: Atom = 0,
    change_state: Atom = 0,
    motif: Atom = 0,
    move_resize: Atom = 0,
    hidden: Atom = 0,
    attention: Atom = 0,
    active: Atom = 0,

    pub fn modeAtoms(self: Atoms) @import("native_xwm_mode.zig").Atoms {
        return .{ .fullscreen = self.fullscreen, .horizontal = self.horizontal, .vertical = self.vertical, .modal = self.modal };
    }
};

pub const Manager = struct {
    server: *Server,
    gone: c.struct_wl_listener = .{},
    // First the display number, then the X connection.
    source: Source = null,
    deadline: Source = null,
    ready: c_int = -1,
    number: [32]u8 = undefined,
    number_len: usize = 0,
    // Until the X connection takes it over.
    socket: c_int = -1,

    connection: Connection = null,
    root: c.xcb_window_t = 0,
    atoms: Atoms = .{},
    selections: ?*c.struct_xselections = null,
    windows: std.DoublyLinkedList = .{},
    last_serial: u64 = 0,
    // Set by the first X surface.
    scale_locked: bool = false,

    pub fn of(server: *const Server) ?*Manager {
        return @ptrCast(@alignCast(server.xwm));
    }

    fn loop(self: *const Manager) ?*c.struct_wl_event_loop {
        return c.wl_display_get_event_loop(self.server.display);
    }

    fn host(self: *const Manager) *const Host {
        return self.server.desktop_input;
    }

    fn removeSource(source: *Source) void {
        if (source.*) |live| _ = c.wl_event_source_remove(live);
        source.* = null;
    }

    fn disconnect(self: *Manager) void {
        if (self.server.xwayland) |client| c.wl_client_destroy(client);
    }

    // Density can settle after the first parent configure. Once a client
    // creates an X surface its coordinates must remain stable until restart.
    fn refreshScale(self: *Manager) void {
        if (self.scale_locked) return;
        const server = self.server;
        var highest: u32 = c.SCALE_UNIT;
        for (server.heads[0..server.head_count]) |*head| highest = @max(highest, head.mode.scale);
        var settings: c.struct_x11_settings = .{ .scale = 1 };
        self.host().x11_settings.?(self.host().context, highest, &settings);
        server.x11_scale = settings.scale;
        if (self.connection == null or settings.length == 0) return;
        _ = c.xcb_change_property(self.connection, c.XCB_PROP_MODE_REPLACE, self.root, c.XCB_ATOM_RESOURCE_MANAGER, c.XCB_ATOM_STRING, 8, @intCast(settings.length), &settings.resources);
        _ = c.xcb_flush(self.connection);
    }

    fn internAtoms(self: *Manager) error{Failed}!void {
        self.atoms = .{
            .serial = xwm_atom(self.connection, "WL_SURFACE_SERIAL"),
            .protocols = xwm_atom(self.connection, "WM_PROTOCOLS"),
            .delete_window = xwm_atom(self.connection, "WM_DELETE_WINDOW"),
            .net_state = xwm_atom(self.connection, "_NET_WM_STATE"),
            .modal = xwm_atom(self.connection, "_NET_WM_STATE_MODAL"),
            .wm_state = xwm_atom(self.connection, "WM_STATE"),
        };
        for ([_]Atom{ self.atoms.serial, self.atoms.protocols, self.atoms.delete_window, self.atoms.net_state, self.atoms.modal, self.atoms.wm_state }) |atom| if (atom == 0) return error.Failed;
    }

    fn publishModes(self: *Manager, owner: c.xcb_window_t) void {
        self.atoms.pid = xwm_atom(self.connection, "_NET_WM_PID");
        self.atoms.motif = xwm_atom(self.connection, "_MOTIF_WM_HINTS");
        self.atoms.move_resize = xwm_atom(self.connection, "_NET_WM_MOVERESIZE");
        self.atoms.hidden = xwm_atom(self.connection, "_NET_WM_STATE_HIDDEN");
        self.atoms.attention = xwm_atom(self.connection, "_NET_WM_STATE_DEMANDS_ATTENTION");
        self.atoms.active = xwm_atom(self.connection, "_NET_ACTIVE_WINDOW");
        self.atoms.change_state = xwm_atom(self.connection, "WM_CHANGE_STATE");
        self.atoms.fullscreen = xwm_atom(self.connection, "_NET_WM_STATE_FULLSCREEN");
        self.atoms.horizontal = xwm_atom(self.connection, "_NET_WM_STATE_MAXIMIZED_HORZ");
        self.atoms.vertical = xwm_atom(self.connection, "_NET_WM_STATE_MAXIMIZED_VERT");
        const supported = xwm_atom(self.connection, "_NET_SUPPORTED");
        const wm_check = xwm_atom(self.connection, "_NET_SUPPORTING_WM_CHECK");
        const name = xwm_atom(self.connection, "_NET_WM_NAME");
        const utf8 = xwm_atom(self.connection, "UTF8_STRING");
        if (self.atoms.fullscreen == 0 or self.atoms.horizontal == 0 or self.atoms.vertical == 0 or supported == 0 or wm_check == 0 or name == 0 or utf8 == 0) return;
        // Only what is implemented, not the rest of EWMH.
        const list = [_]Atom{ wm_check, name, self.atoms.move_resize, self.atoms.net_state, self.atoms.modal, self.atoms.fullscreen, self.atoms.horizontal, self.atoms.vertical, self.atoms.hidden, self.atoms.attention, self.atoms.active };
        _ = c.xcb_change_property(self.connection, c.XCB_PROP_MODE_REPLACE, self.root, supported, c.XCB_ATOM_ATOM, 32, list.len, &list);
        _ = c.xcb_change_property(self.connection, c.XCB_PROP_MODE_REPLACE, self.root, wm_check, c.XCB_ATOM_WINDOW, 32, 1, &owner);
        _ = c.xcb_change_property(self.connection, c.XCB_PROP_MODE_REPLACE, owner, wm_check, c.XCB_ATOM_WINDOW, 32, 1, &owner);
        _ = c.xcb_change_property(self.connection, c.XCB_PROP_MODE_REPLACE, owner, name, utf8, 8, "RediWM".len, "RediWM");
    }

    // Become the window manager of a server that reported its display.
    fn connect(self: *Manager, number: [:0]const u8) error{Failed}!void {
        const server = self.server;
        const connection = c.xcb_connect_to_fd(self.socket, null);
        self.connection = connection;
        self.socket = -1;
        if (c.xcb_connection_has_error(connection) != 0) return error.Failed;
        self.root = c.xcb_setup_roots_iterator(c.xcb_get_setup(connection)).data.*.root;
        self.refreshScale();
        const events: u32 = c.XCB_EVENT_MASK_SUBSTRUCTURE_NOTIFY | c.XCB_EVENT_MASK_SUBSTRUCTURE_REDIRECT;
        _ = c.xcb_change_window_attributes(connection, self.root, c.XCB_CW_EVENT_MASK, &events);
        _ = c.xcb_composite_redirect_subwindows(connection, self.root, c.XCB_COMPOSITE_REDIRECT_MANUAL);
        try self.internAtoms();
        // Xwayland defers accepting ordinary clients until a WM owns WM_S0.
        const owner = c.xcb_generate_id(connection);
        _ = c.xcb_create_window(connection, c.XCB_COPY_FROM_PARENT, owner, self.root, 0, 0, 1, 1, 0, c.XCB_WINDOW_CLASS_INPUT_ONLY, c.XCB_COPY_FROM_PARENT, 0, null);
        self.selections = c.xselections_start(server, connection, self.root, owner);
        for ([_][*:0]const u8{ "WM_S0", "_NET_WM_CM_S0" }) |role| {
            _ = c.xcb_set_selection_owner(connection, owner, xwm_atom(connection, role), c.XCB_CURRENT_TIME);
        }
        self.publishModes(owner);
        self.source = c.wl_event_loop_add_fd(self.loop(), c.xcb_get_file_descriptor(connection), c.WL_EVENT_READABLE, dispatch, self);
        if (self.source == null) return error.Failed;
        if (server.awaiting_x11) {
            if (!self.host().x11_display.?(self.host().context, number)) return error.Failed;
            removeSource(&self.deadline);
            server.awaiting_x11 = false;
            c.ready(server);
        }
        // XCB can buffer X events when the Wayland side flushes a focus or
        // selection change. Drain that queue before sleeping on the fd again.
        // wl_event_source_check permanently registers the source; never
        // repeat it for focus, snap, or fullscreen requests.
        c.wl_event_source_check(self.source);
        _ = self.drain(0);
    }

    fn drain(self: *Manager, mask: u32) c_int {
        const connection = self.connection;
        while (true) {
            const raw = c.xcb_poll_for_event(connection);
            if (raw == null) break;
            defer c.free(raw);
            c.xselections_event(self.selections, raw);
            windows.handle(self, raw);
        }
        _ = c.xcb_flush(connection);
        if (c.xcb_connection_has_error(connection) != 0 or mask & (c.WL_EVENT_ERROR | c.WL_EVENT_HANGUP) != 0) {
            removeSource(&self.source);
            self.disconnect();
        }
        return 0;
    }
};

fn managerOf(data: ?*anyopaque) *Manager {
    return @ptrCast(@alignCast(data.?));
}

fn dispatch(_: c_int, mask: u32, data: ?*anyopaque) callconv(.c) c_int {
    return managerOf(data).drain(mask);
}

fn startupTimeout(data: ?*anyopaque) callconv(.c) c_int {
    c.desktop_session_failed(managerOf(data).server);
    return 0;
}

// Xwayland writes its display number once it accepts connections, and the end
// of that line on its own, so either may arrive alone. This takes what is there
// and never waits: more, or an interruption, is another event. `deadline` ends
// the startup when nothing completes the line.
fn start(fd: c_int, _: u32, data: ?*anyopaque) callconv(.c) c_int {
    const self = managerOf(data);
    const complete = while (self.number_len < self.number.len) {
        const count = std.c.read(fd, self.number[self.number_len..].ptr, self.number.len - self.number_len);
        if (count < 0) switch (std.c.errno(count)) {
            .INTR, .AGAIN => return 0,
            else => break false,
        };
        if (count == 0) break false;
        self.number_len += @intCast(count);
        // Without a display to publish, any word of it will do.
        if (!self.server.awaiting_x11 or std.mem.findScalar(u8, self.number[0..self.number_len], '\n') != null) break true;
    } else false;
    Manager.removeSource(&self.source);
    _ = std.c.close(self.ready);
    self.ready = -1;
    const text = if (complete) displayNumber(self.server, self.number[0..self.number_len]) else null;
    self.connect(text orelse {
        self.disconnect();
        return 0;
    }) catch self.disconnect();
    return 0;
}

// Only a published display needs a number, and it reaches a file and the
// environment of every application.
fn displayNumber(server: *const Server, line: []u8) ?[:0]const u8 {
    if (server.xwayland == null) return null;
    if (!server.awaiting_x11) return "";
    const length = line.len - 1;
    if (length == 0 or line[length] != '\n') return null;
    for (line[0..length]) |digit| if (!std.ascii.isDigit(digit)) return null;
    line[length] = 0;
    return line[0..length :0];
}

pub export fn xwm_atom(connection: Connection, name: [*:0]const u8) Atom {
    const cookie = c.xcb_intern_atom(connection, 0, @intCast(std.mem.len(name)), name);
    const reply: ?*c.xcb_intern_atom_reply_t = c.xcb_intern_atom_reply(connection, cookie, null);
    defer c.free(reply);
    return if (reply) |found| found.atom else c.XCB_NONE;
}

export fn xwm_refresh_scale(server: *Server) void {
    if (Manager.of(server)) |self| self.refreshScale();
}

fn setSerial(_: wl.Client, role: wl.Resource, lo: u32, hi: u32) callconv(.c) void {
    const surface = wl.owner(Surface, role) orelse return;
    const self = Manager.of(surface.server).?;
    const serial = lo | @as(u64, hi) << 32;
    if (surface.xserial != 0 or surface.pending_xserial != 0)
        return c.wl_resource_post_error(role, c.XWAYLAND_SURFACE_V1_ERROR_ALREADY_ASSOCIATED, "duplicate association");
    if (serial <= self.last_serial)
        return c.wl_resource_post_error(role, c.XWAYLAND_SURFACE_V1_ERROR_INVALID_SERIAL, "invalid association serial");
    surface.pending_xserial = serial;
    self.last_serial = serial;
}

fn roleGone(resource: wl.Resource) callconv(.c) void {
    if (wl.owner(Surface, resource)) |surface| surface.xrole = null;
}

const surface_requests: c.struct_xwayland_surface_v1_interface = .{ .destroy = wl.destroy_request, .set_serial = setSerial };

fn getSurface(client: wl.Client, shell: wl.Resource, id: u32, base: wl.Resource) callconv(.c) void {
    const surface = wl.owner(Surface, base).?;
    if (surface.constructed or surface.role != null or surface.was_child or surface.lock_role or surface.cursor_role or surface.drag_role)
        return c.wl_resource_post_error(shell, c.XWAYLAND_SHELL_V1_ERROR_ROLE, "surface already has role");
    Manager.of(surface.server).?.scale_locked = true;
    surface.constructed = true;
    surface.xwayland = true;
    surface.xrole = wl.create_resource(client, id, &c.xwayland_surface_v1_interface, &surface_requests, surface, roleGone);
}

const shell_requests: c.struct_xwayland_shell_v1_interface = .{ .destroy = wl.destroy_request, .get_xwayland_surface = getSurface };

fn bindShell(client: wl.Client, data: ?*anyopaque, _: u32, id: u32) callconv(.c) void {
    const server: *Server = @ptrCast(@alignCast(data.?));
    if (client != server.xwayland) return c.wl_client_post_implementation_error(client, "private Xwayland shell");
    _ = wl.create_resource(client, id, &c.xwayland_shell_v1_interface, &shell_requests, server, null);
}

fn disconnected(listener: [*c]c.struct_wl_listener, _: ?*anyopaque) callconv(.c) void {
    const self: *Manager = @fieldParentPtr("gone", @as(*c.struct_wl_listener, listener));
    const server = self.server;
    server.xwayland = null;
    const host: ?*const Host = server.desktop_input;
    if (server.publish != null and host != null) {
        if (host.?.x11_display) |display| {
            if (server.awaiting_x11 or !display(host.?.context, null)) c.desktop_session_failed(server);
        }
    }
    c.xselections_finish(self.selections);
    self.selections = null;
    c.wl_list_remove(&listener.*.link);
}

export fn xwm_init(server: *Server) bool {
    const host: *const Host = server.desktop_input;
    const self = alloc.create(Manager) catch return false;
    self.* = .{ .server = server };
    // From here on, xwm_finish releases everything.
    server.xwm = @ptrCast(self);
    self.refreshScale();
    var sockets = [3]c_int{ host.xwayland_fd, host.wm_fd, host.ready_fd };
    if (host.start_x11) |launch| {
        self.deadline = c.wl_event_loop_add_timer(self.loop(), startupTimeout, self);
        if (self.deadline == null or c.wl_event_source_timer_update(self.deadline, startup_timeout_ms) < 0 or
            !launch(host.context, &sockets)) return false;
        server.awaiting_x11 = true;
    }
    self.socket = sockets[1];
    self.ready = sockets[2];
    server.xwayland = c.wl_client_create(server.display, sockets[0]);
    if (server.xwayland == null) return false;
    self.gone.notify = disconnected;
    c.wl_client_add_destroy_listener(server.xwayland, &self.gone);
    server.xwayland_shell = c.wl_global_create(server.display, &c.xwayland_shell_v1_interface, 1, server, bindShell);
    // Ours alone, also when it was handed to us. The other end stays as it is.
    const flags = std.c.fcntl(self.ready, c.F_GETFL);
    if (flags < 0 or std.c.fcntl(self.ready, c.F_SETFL, flags | c.O_NONBLOCK) < 0) return false;
    self.source = c.wl_event_loop_add_fd(self.loop(), self.ready, c.WL_EVENT_READABLE, start, self);
    return server.xwayland_shell != null and self.source != null;
}

export fn xwm_finish(server: *Server) void {
    const self = Manager.of(server).?;
    Manager.removeSource(&self.source);
    Manager.removeSource(&self.deadline);
    if (self.ready >= 0) _ = std.c.close(self.ready);
    if (self.socket >= 0) _ = std.c.close(self.socket);
    if (self.connection) |connection| c.xcb_disconnect(connection);
    windows.dropAll(self);
    alloc.destroy(self);
    server.xwm = null;
}
