// X windows and the surfaces that show them. X events and Wayland commits
// arrive on different sockets, so either side can come first.
const std = @import("std");
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const Manager = @import("native_xwm.zig").Manager;
const alloc = std.heap.c_allocator;
const Server = c.struct_server;
const Surface = c.struct_surface;
const Id = c.xcb_window_t;
const Atom = c.xcb_atom_t;
const Event = [*c]c.xcb_generic_event_t;
const CString = [*c]u8;

const Window = struct {
    node: std.DoublyLinkedList.Node = .{},
    id: Id,
    transient_for: Id = 0,
    modal: bool = false,
    mapped: bool = false,
    override_redirect: bool = false,
    // Names the surface that shows this window.
    serial: u64 = 0,
    surface: ?*Surface = null,
    x: c_int,
    y: c_int,
    title: CString = null,
    app: CString = null,

    fn of(surface: *const Surface) ?*Window {
        return @ptrCast(@alignCast(surface.xwindow));
    }

    fn detach(self: *Window) void {
        self.mapped = false;
        self.serial = 0;
        const surface = self.surface orelse return;
        c.window_unparent(surface);
        self.surface = null;
        surface.xwindow = null;
        surface.x_unmanaged = false;
        surface.map_id = 0;
        surface.workspace_id = 0;
        surface.last_active = 0;
        surface.minimized = false;
        c.rediwm_node_set_enabled(&surface.tree.*.node, false);
        c.desktop_windows_changed(surface.server);
        c.repaint(surface.server);
    }

    fn drop(self: *Window, manager: *Manager) void {
        self.detach();
        manager.windows.remove(&self.node);
        c.free(self.title);
        c.free(self.app);
        alloc.destroy(self);
    }

    // The surface frees its strings itself.
    fn publishNames(self: *const Window) void {
        const surface = self.surface orelse return;
        if (surface.x_unmanaged) return;
        c.free(surface.title);
        c.free(surface.app_id);
        surface.title = c.strdup(if (self.title != null) self.title else "X11");
        surface.app_id = c.strdup(if (self.app != null) self.app else "X11");
        c.desktop_windows_changed(surface.server);
    }

    fn place(self: *const Window, surface: *Surface) void {
        const server: *Server = surface.server;
        var offset: c.struct_rediwm_snap = .{ .x = self.x, .y = self.y };
        c.native_x11_geometry(&offset, server.x11_scale, false);
        c.rediwm_node_set_position(&surface.tree.*.node, server.logical.x + offset.x, server.logical.y + offset.y);
    }

    fn attach(self: *Window, manager: *Manager, surface: *Surface) void {
        if (!self.mapped or self.surface != null or surface.xwindow != null) return;
        self.surface = surface;
        surface.xwindow = @ptrCast(self);
        surface.x_unmanaged = self.override_redirect;
        if (surface.x_unmanaged) _ = self.updateOwner(manager);
        surface.modal = self.modal;
        self.publishNames();
        self.place(surface);
        // The first committed image can already be waiting on the Wayland side.
        c.map_content(surface);
    }

    // X properties and committed Wayland images can arrive in either order.
    // Store XIDs while either surface is absent. Only link live mappings.
    fn updateOwner(self: *Window, manager: *Manager) bool {
        const surface = self.surface orelse return false;
        const parent = find(manager, self.transient_for);
        const previous = surface.owner;
        if (!c.window_set_owner(surface, if (parent) |window| window.surface else null)) return false;
        const moved = previous != surface.owner;
        if (surface.x_unmanaged and moved) c.map_content(surface);
        return previous != surface.owner;
    }

    // Resolve the role from each map, including windows that changed
    // override-redirect while unmapped and therefore bypass MapRequest.
    fn associate(self: *Window, manager: *Manager) void {
        if (!self.mapped or self.serial == 0 or self.surface != null) return;
        var surfaces = wl.Surfaces.init(&manager.server.surfaces);
        while (surfaces.next()) |surface| {
            if (surface.xserial != self.serial or surface.base == null) continue;
            self.attach(manager, surface);
            return c.repaint(manager.server);
        }
    }

    // Keep unrelated EWMH state atoms intact when the toolkit changes
    // modality after map. The initial state arrives as a window property.
    fn updateModal(self: *Window, manager: *Manager, action: Action) void {
        const reply = getProperty(manager, self.id, manager.atoms.net_state, c.XCB_ATOM_ATOM) orelse return;
        defer c.free(reply);
        if (reply.bytes_after != 0 or (reply.type != c.XCB_NONE and (reply.type != c.XCB_ATOM_ATOM or reply.format != 32))) return;
        const atoms: [*]Atom = @ptrCast(@alignCast(c.xcb_get_property_value(reply).?));
        var others: u32 = 0;
        for (atoms[0..reply.value_len]) |atom| if (atom != manager.atoms.modal) {
            atoms[others] = atom;
            others += 1;
        };
        const modal = others != reply.value_len;
        const wanted = switch (action) {
            .read => modal,
            .remove => false,
            .add => true,
            .toggle => !modal,
        };
        if (wanted and !modal) {
            _ = c.xcb_change_property(manager.connection, c.XCB_PROP_MODE_APPEND, self.id, manager.atoms.net_state, c.XCB_ATOM_ATOM, 32, 1, &manager.atoms.modal);
        } else if (!wanted and modal) {
            _ = c.xcb_change_property(manager.connection, c.XCB_PROP_MODE_REPLACE, self.id, manager.atoms.net_state, c.XCB_ATOM_ATOM, 32, others, atoms);
        }
        self.modal = wanted;
        const surface = self.surface orelse return;
        if (surface.modal == wanted) return;
        surface.modal = wanted;
        c.repaint(manager.server);
    }

    // Only read properties on the X dispatch path. Waiting for a reply may
    // queue further events, which that same dispatch loop will drain.
    fn readProperty(self: *Window, manager: *Manager, atom: Atom) void {
        if (atom == manager.atoms.net_state) return self.updateModal(manager, .read);
        if (atom != c.XCB_ATOM_WM_NAME and atom != c.XCB_ATOM_WM_CLASS and atom != c.XCB_ATOM_WM_TRANSIENT_FOR) return;
        const reply = getProperty(manager, self.id, atom, c.XCB_GET_PROPERTY_TYPE_ANY) orelse return;
        defer c.free(reply);
        const length: usize = @intCast(c.xcb_get_property_value_length(reply));
        const value = @as([*]const u8, @ptrCast(c.xcb_get_property_value(reply).?))[0..length];
        if (atom == c.XCB_ATOM_WM_TRANSIENT_FOR) {
            const valid = reply.type == c.XCB_ATOM_WINDOW and reply.format == 32 and length == @sizeOf(Id);
            self.transient_for = if (valid) std.mem.bytesToValue(Id, value[0..@sizeOf(Id)]) else c.XCB_NONE;
            if (self.updateOwner(manager)) c.repaint(manager.server);
            return;
        }
        const text = if (atom == c.XCB_ATOM_WM_CLASS) className(value) else value;
        const field = if (atom == c.XCB_ATOM_WM_NAME) &self.title else &self.app;
        c.free(field.*);
        field.* = if (text.len != 0 and reply.format == 8) c.strndup(text.ptr, text.len) else null;
        self.publishNames();
    }

    fn changeState(self: *Window, manager: *Manager, message: *const c.xcb_client_message_event_t) void {
        if (message.format != 32) return;
        const words = &message.data.data32;
        const atoms = &manager.atoms;
        if (message.type == atoms.net_state and words[0] <= @backingInt(Action.toggle) and (words[1] == atoms.modal or words[2] == atoms.modal))
            return self.updateModal(manager, @fromBackingInt(@intCast(words[0])));
        if (message.type != atoms.serial or self.surface != null) return;
        self.serial = words[0] | @as(u64, words[1]) << 32;
        self.associate(manager);
    }
};

// The numbers are those of a _NET_WM_STATE message.
const Action = enum(u2) { remove, add, toggle, read };

// WM_CLASS holds the instance and then the class. Prefer the class.
fn className(value: []const u8) []const u8 {
    const end = std.mem.findScalar(u8, value, 0) orelse return value;
    return if (end + 1 < value.len) value[end + 1 ..] else value;
}

fn getProperty(manager: *Manager, id: Id, atom: Atom, kind: Atom) ?*c.xcb_get_property_reply_t {
    const cookie = c.xcb_get_property(manager.connection, 0, id, atom, kind, 0, 1024);
    return c.xcb_get_property_reply(manager.connection, cookie, null);
}

const Iterator = struct {
    node: ?*std.DoublyLinkedList.Node,

    fn next(self: *Iterator) ?*Window {
        const node = self.node orelse return null;
        self.node = node.next;
        return @fieldParentPtr("node", node);
    }
};
fn all(manager: *const Manager) Iterator {
    return .{ .node = manager.windows.first };
}

fn find(manager: *const Manager, id: Id) ?*Window {
    var it = all(manager);
    while (it.next()) |window| if (window.id == id) return window;
    return null;
}

pub fn dropAll(manager: *Manager) void {
    var it = all(manager);
    while (it.next()) |window| window.drop(manager);
}

fn created(manager: *Manager, event: *const c.xcb_create_notify_event_t) void {
    const window = alloc.create(Window) catch return;
    window.* = .{ .id = event.window, .x = event.x, .y = event.y };
    manager.windows.prepend(&window.node);
    const mask: u32 = c.XCB_EVENT_MASK_PROPERTY_CHANGE;
    _ = c.xcb_change_window_attributes(manager.connection, window.id, c.XCB_CW_EVENT_MASK, &mask);
}

fn mapRequested(manager: *Manager, window: *Window) void {
    for ([_]Atom{ manager.atoms.net_state, c.XCB_ATOM_WM_TRANSIENT_FOR, c.XCB_ATOM_WM_NAME, c.XCB_ATOM_WM_CLASS }) |atom| window.readProperty(manager, atom);
    _ = c.xcb_map_window(manager.connection, window.id);
}

fn configureRequested(manager: *Manager, event: *const c.xcb_configure_request_event_t) void {
    const values: c.xcb_configure_window_value_list_t = .{ .x = event.x, .y = event.y, .width = event.width, .height = event.height };
    const geometry: u16 = c.XCB_CONFIG_WINDOW_X | c.XCB_CONFIG_WINDOW_Y | c.XCB_CONFIG_WINDOW_WIDTH | c.XCB_CONFIG_WINDOW_HEIGHT;
    _ = c.xcb_configure_window_aux(manager.connection, event.window, event.value_mask & geometry, &values);
}

fn destroyed(manager: *Manager, window: *Window) void {
    var it = all(manager);
    while (it.next()) |child| if (child.transient_for == window.id) {
        child.transient_for = c.XCB_NONE;
    };
    window.drop(manager);
}

pub fn handle(manager: *Manager, raw: Event) void {
    switch (raw.*.response_type & 0x7f) {
        c.XCB_CREATE_NOTIFY => created(manager, @ptrCast(raw)),
        c.XCB_MAP_REQUEST => {
            const event: *const c.xcb_map_request_event_t = @ptrCast(raw);
            if (find(manager, event.window)) |window| mapRequested(manager, window);
        },
        c.XCB_MAP_NOTIFY => {
            const event: *const c.xcb_map_notify_event_t = @ptrCast(raw);
            const window = find(manager, event.window) orelse return;
            window.mapped = true;
            window.override_redirect = event.override_redirect != 0;
            if (window.override_redirect) window.readProperty(manager, c.XCB_ATOM_WM_TRANSIENT_FOR);
            window.associate(manager);
        },
        c.XCB_PROPERTY_NOTIFY => {
            const event: *const c.xcb_property_notify_event_t = @ptrCast(raw);
            if (find(manager, event.window)) |window| window.readProperty(manager, event.atom);
        },
        c.XCB_CONFIGURE_REQUEST => configureRequested(manager, @ptrCast(raw)),
        c.XCB_CONFIGURE_NOTIFY => {
            const event: *const c.xcb_configure_notify_event_t = @ptrCast(raw);
            const window = find(manager, event.window) orelse return;
            window.x = event.x;
            window.y = event.y;
            const surface = window.surface orelse return;
            window.place(surface);
            c.repaint(manager.server);
        },
        c.XCB_CLIENT_MESSAGE => {
            const event: *const c.xcb_client_message_event_t = @ptrCast(raw);
            if (find(manager, event.window)) |window| window.changeState(manager, event);
        },
        c.XCB_UNMAP_NOTIFY => {
            const event: *const c.xcb_unmap_notify_event_t = @ptrCast(raw);
            if (find(manager, event.window)) |window| window.detach();
        },
        c.XCB_DESTROY_NOTIFY => {
            const event: *const c.xcb_destroy_notify_event_t = @ptrCast(raw);
            if (find(manager, event.window)) |window| destroyed(manager, window);
        },
        else => {},
    }
}

// A surface is going away. Its window can get another one.
export fn xwm_forget(surface: *Surface) void {
    if (surface.xrole != null) c.wl_resource_set_user_data(surface.xrole, null);
    const window = Window.of(surface) orelse return;
    window.surface = null;
    window.serial = 0;
    surface.xwindow = null;
    surface.x_unmanaged = false;
}

export fn xwm_mapped(surface: *Surface) void {
    const manager = Manager.of(surface.server).?;
    const window = Window.of(surface).?;
    _ = window.updateOwner(manager);
    var it = all(manager);
    while (it.next()) |child| {
        if (child.transient_for == window.id) _ = child.updateOwner(manager);
    }
}

export fn xwm_associate(surface: *Surface) void {
    const manager = Manager.of(surface.server).?;
    var it = all(manager);
    while (it.next()) |window| if (window.serial == surface.xserial) return window.attach(manager, surface);
}

export fn xwm_focus(server: *Server, target: ?*Surface) void {
    const manager = Manager.of(server).?;
    const connection = manager.connection orelse return;
    var id: Id = c.XCB_NONE;
    if (if (target) |surface| Window.of(surface) else null) |window| {
        id = window.id;
        // Mirror scene order in X so focusing an owner cannot cover a
        // transient that the compositor still shows above that owner.
        const above: u32 = c.XCB_STACK_MODE_ABOVE;
        var nodes = wl.Iterator(c.struct_rediwm_node, "link").init(&server.scene.*.tree.children);
        while (nodes.next()) |node| {
            if (node.type != c.REDIWM_NODE_TREE or !node.enabled) continue;
            const member: *const Surface = @ptrCast(@alignCast(node.data orelse continue));
            const shown = Window.of(member) orelse continue;
            _ = c.xcb_configure_window(connection, shown.id, c.XCB_CONFIG_WINDOW_STACK_MODE, &above);
        }
    }
    _ = c.xcb_set_input_focus(connection, c.XCB_INPUT_FOCUS_POINTER_ROOT, id, c.XCB_CURRENT_TIME);
    _ = c.xcb_flush(connection);
}

export fn xwm_close(surface: *Surface) void {
    const manager = Manager.of(surface.server).?;
    const message: c.xcb_client_message_event_t = .{
        .response_type = c.XCB_CLIENT_MESSAGE,
        .format = 32,
        .window = Window.of(surface).?.id,
        .type = manager.atoms.protocols,
        .data = .{ .data32 = .{ manager.atoms.delete_window, c.XCB_CURRENT_TIME, 0, 0, 0 } },
    };
    _ = c.xcb_send_event(manager.connection, 0, message.window, 0, @ptrCast(&message));
    _ = c.xcb_flush(manager.connection);
}
