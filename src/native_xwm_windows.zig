// X windows and the surfaces that show them. X events and Wayland commits
// arrive on different sockets, so either side can come first.
const std = @import("std");
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const Manager = @import("native_xwm.zig").Manager;
const Mode = @import("native_xwm_mode.zig");
const scale = @import("xwayland_scale.zig");
const snap = @import("snap_model.zig");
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
    pid: i32 = 0,
    modal: bool = false,
    mapped: bool = false,
    iconic: bool = false,
    /// `_NET_WM_STATE` has the atom for that.
    hidden: bool = false,
    /// The same for the one that demands attention.
    demanding: bool = false,
    /// The urgency hint as it was last seen: only a new one counts, so that
    /// one the user has answered does not come back with some other hint.
    urgent_hint: bool = false,
    override_redirect: bool = false,
    // Names the surface that shows this window.
    serial: u64 = 0,
    surface: ?*Surface = null,
    x: c_int,
    y: c_int,
    border_width: u16 = 0,
    modes: Mode.State = .{},
    hints: Mode.Limits = .{},
    frameless: bool = false,
    /// The client gave a position before it was shown.
    asked: bool = false,
    /// A move or resize of a floating window that is on its way.
    free: ?Free = null,
    title: CString = null,
    app: CString = null,
    instance: CString = null,

    const Free = struct {
        target: Mode.Rect,
        /// The same in the layout.
        box: c.struct_rediwm_snap,
        /// Those that move: the others stay while the client draws the size.
        edges: u32 = 0,
        sequence: u32 = 0,
    };

    fn of(surface: *const Surface) ?*Window {
        return @ptrCast(@alignCast(surface.xwindow));
    }

    fn detach(self: *Window) void {
        self.mapped = false;
        self.iconic = false;
        self.serial = 0;
        self.modes.unmap();
        self.free = null;
        self.asked = false;
        const surface = self.surface orelse return;
        c.window_unparent(surface);
        self.surface = null;
        surface.xwindow = null;
        surface.x_unmanaged = false;
        surface.map_id = 0;
        surface.workspace_id = 0;
        surface.last_active = 0;
        surface.minimized = false;
        surface.attention = false;
        surface.fullscreen = false;
        surface.maximized = false;
        surface.window.ack.state = 0;
        surface.window.ack.tiled_edges = 0;
        surface.tile = 0;
        surface.automatic_box = .{};
        surface.automatic_edges = 0;
        surface.automatic_output = 0;
        surface.strip_return = .{};
        surface.automatic_override = false;
        surface.automatic_floating = false;
        c.rediwm_node_set_enabled(&surface.tree.*.node, false);
        c.desktop_windows_changed(surface.server);
        @import("native_repaint_origin.zig").emit(surface.server, .xwm_windows_detach);
    }

    // ICCCM acknowledgement of a managed MapNotify/UnmapNotify, as in
    // Classic's XWM. Wine, for example, waits for NormalState before it
    // sends a later EWMH fullscreen request. This is not geometry intent.
    fn publishWmState(self: *Window, manager: *Manager, mapped: bool) void {
        if (self.override_redirect) return;
        const atom = manager.atoms.wm_state;
        const property = [_]u32{ if (!mapped) 0 else if (self.iconic) iconic_state else 1, c.XCB_NONE };
        _ = c.xcb_change_property(manager.connection, c.XCB_PROP_MODE_REPLACE, self.id, atom, atom, 32, property.len, &property);
        self.publishState(manager, manager.atoms.hidden, &self.hidden, mapped and self.iconic);
        if (!mapped) self.publishState(manager, manager.atoms.attention, &self.demanding, false);
    }

    /// One of EWMH's states that only the window manager writes, beside those
    /// that are there. `held` is whether it is there.
    fn publishState(self: *Window, manager: *Manager, atom: Atom, held_now: *bool, wanted: bool) void {
        if (atom == 0 or held_now.* == wanted) return;
        const reply = getProperty(manager, self.id, manager.atoms.net_state, c.XCB_ATOM_ATOM) orelse return;
        defer c.free(reply);
        if (!validStateReply(reply)) return;
        const current: [*]const Atom = @ptrCast(@alignCast(c.xcb_get_property_value(reply).?));
        var buffer: [1025]Atom = undefined;
        var count: u32 = 0;
        for (current[0..reply.value_len]) |held| if (held != atom) {
            buffer[count] = held;
            count += 1;
        };
        if (wanted) {
            buffer[count] = atom;
            count += 1;
        }
        _ = c.xcb_change_property(manager.connection, c.XCB_PROP_MODE_REPLACE, self.id, manager.atoms.net_state, c.XCB_ATOM_ATOM, 32, count, &buffer);
        held_now.* = wanted;
    }

    fn drop(self: *Window, manager: *Manager) void {
        self.detach();
        manager.windows.remove(&self.node);
        c.free(self.title);
        c.free(self.app);
        c.free(self.instance);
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
        surface.x_frameless = self.frameless;
        surface.x_pid = self.pid;
        self.publishNames();
        self.publishHints(manager);
        self.place(surface);
        if (!surface.x_unmanaged and self.modes.requested.any()) {
            // Before first content, membership has not established a primary
            // output. Use the mapped X position to select its intended head.
            const node = &surface.tree.*.node;
            for (manager.server.heads[0..manager.server.head_count], 0..) |head, i| {
                const box = head.box;
                if (node.x >= box.x and node.y >= box.y and
                    @as(i64, node.x) < @as(i64, box.x) + box.width and
                    @as(i64, node.y) < @as(i64, box.y) + box.height)
                {
                    surface.visual.primary = @intCast(i);
                    break;
                }
            }
            self.planMode(manager);
        }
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
            return @import("native_repaint_origin.zig").emit(manager.server, .xwm_windows_associate);
        }
    }

    fn publishHints(self: *Window, manager: *Manager) void {
        const surface = self.surface orelse return;
        if (surface.x_unmanaged) return;
        const hints = self.hints.logical(manager.server.x11_scale);
        const limits: c.struct_size_limits = .{
            .min_width = hints.min_width,
            .min_height = hints.min_height,
            .max_width = hints.max_width,
            .max_height = hints.max_height,
        };
        if (std.meta.eql(surface.window.limits, limits)) return;
        surface.window.limits = limits;
        if (surface.map_id != 0) {
            if (surface.tile != 0 or (self.modes.requested.any() and surface.automatic_box.width == 0)) self.planMode(manager);
            c.desktop_windows_changed(manager.server);
            @import("native_repaint_origin.zig").emit(manager.server, .xwm_windows_publish_hints);
        }
    }

    /// XIconifyWindow: the client minimizes its own window.
    fn iconify(self: *Window, manager: *Manager) void {
        if (!self.mapped or self.override_redirect or self.iconic) return;
        if (self.surface) |surface| if (surface.map_id != 0) return c.window_minimize(surface);
        // It has no picture yet, so it starts like that (`xwm_mapped`).
        self.iconic = true;
        self.publishWmState(manager, true);
    }

    fn wmHints(self: *const Window, manager: *Manager) ?[3]u32 {
        const reply = getProperty(manager, self.id, c.XCB_ATOM_WM_HINTS, c.XCB_GET_PROPERTY_TYPE_ANY) orelse return null;
        defer c.free(reply);
        if (reply.bytes_after != 0 or reply.format != 32 or reply.value_len < 3 or
            (reply.type != c.XCB_ATOM_WM_HINTS and reply.type != c.XCB_ATOM_ATOM)) return null;
        const words: [*]const u32 = @ptrCast(@alignCast(c.xcb_get_property_value(reply).?));
        return words[0..3].*;
    }

    // ICCCM StateHint applies only to the initial managed map, not to
    // arbitrary property changes on an already mapped window.
    fn readInitialIconic(self: *Window, manager: *Manager) bool {
        const words = self.wmHints(manager) orelse return false;
        self.urgent_hint = words[0] & urgency_hint != 0;
        return words[0] & (1 << 1) != 0 and words[2] == iconic_state;
    }

    fn readUrgency(self: *Window, manager: *Manager) void {
        const words = self.wmHints(manager);
        const urgent = words != null and words.?[0] & urgency_hint != 0;
        if (urgent == self.urgent_hint) return;
        self.urgent_hint = urgent;
        self.ask(urgent);
    }

    /// The client wants the user to look at its window, or no longer does.
    fn ask(self: *Window, wanted: bool) void {
        if (!self.mapped or self.override_redirect) return;
        const surface = self.surface orelse return;
        if (surface.map_id != 0) c.window_set_attention(surface, wanted);
    }

    fn readHints(self: *Window, manager: *Manager) void {
        const reply = getProperty(manager, self.id, c.XCB_ATOM_WM_NORMAL_HINTS, c.XCB_ATOM_WM_SIZE_HINTS) orelse return;
        defer c.free(reply);
        if (reply.bytes_after != 0) return;
        const hints: Mode.Limits = if (reply.type == c.XCB_NONE and reply.value_len == 0) .{} else blk: {
            if (reply.type != c.XCB_ATOM_WM_SIZE_HINTS or reply.format != 32 or reply.value_len > 1024) return;
            const words: [*]const u32 = @ptrCast(@alignCast(c.xcb_get_property_value(reply).?));
            break :blk Mode.Limits.parse(words[0..reply.value_len]) orelse return;
        };
        self.hints = hints;
        self.publishHints(manager);
    }

    fn readMotif(self: *Window, manager: *Manager) void {
        if (manager.atoms.motif == 0) return;
        const reply = getProperty(manager, self.id, manager.atoms.motif, c.XCB_GET_PROPERTY_TYPE_ANY) orelse return;
        defer c.free(reply);
        const words: [*]const u32 = @ptrCast(@alignCast(c.xcb_get_property_value(reply).?));
        self.frameless = if (reply.format == 32) Mode.motifFrameless(words[0..reply.value_len]) orelse false else false;
        const surface = self.surface orelse return;
        if (surface.x_frameless == self.frameless) return;
        surface.x_frameless = self.frameless;
        @import("native_repaint_origin.zig").emit(manager.server, .xwm_windows_read_property);
    }

    /// Where the picture goes while the client may still have another size:
    /// the edges that do not move stay.
    fn settleFree(self: *Window, manager: *Manager) void {
        const free = self.free orelse return;
        const surface = self.surface orelse return;
        var has: c.struct_rediwm_snap = .{ .width = surface.client_width, .height = surface.client_height };
        c.native_x11_geometry(&has, manager.server.x11_scale, false);
        var x = free.box.x;
        var y = free.box.y;
        if (free.edges & c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT != 0) x += free.box.width - has.width;
        if (free.edges & c.XDG_TOPLEVEL_RESIZE_EDGE_TOP != 0) y += free.box.height - has.height;
        const node = &surface.tree.*.node;
        if (node.x != x or node.y != y) {
            c.rediwm_node_set_position(node, x, y);
            c.desktop_windows_changed(manager.server);
            @import("native_repaint_origin.zig").emit(manager.server, .xwm_windows_handle_2);
        }
        if (free.target.eql(self.modes.observed) and surface.client_width == free.target.width and surface.client_height == free.target.height) self.free = null;
    }

    fn sendFree(self: *Window, manager: *Manager, free: Free) void {
        const known = if (self.free) |held| held.target else self.modes.observed;
        var next = free;
        if (self.free) |held| next.sequence = held.sequence;
        if (!free.target.eql(known)) {
            const target = free.target;
            const values: c.xcb_configure_window_value_list_t = .{ .x = target.x, .y = target.y, .width = @intCast(target.width), .height = @intCast(target.height) };
            next.sequence = c.xcb_configure_window_aux(manager.connection, self.id, geometry_mask, &values).sequence;
            _ = c.xcb_flush(manager.connection);
        } else if (self.free == null) return;
        self.free = next;
        self.settleFree(manager);
    }

    fn applyModal(self: *Window, manager: *Manager, wanted: bool) void {
        self.modal = wanted;
        const surface = self.surface orelse return;
        if (surface.modal == wanted) return;
        surface.modal = wanted;
        @import("native_repaint_origin.zig").emit(manager.server, .xwm_windows_apply_modal);
    }

    fn observeStates(self: *Window, manager: *Manager, atoms: []const Atom, managed_map_request: bool) void {
        if (self.override_redirect and !managed_map_request) return;
        const flags = manager.atoms.modeAtoms().flags(atoms);
        self.hidden = manager.atoms.hidden != 0 and std.mem.indexOfScalar(Atom, atoms, manager.atoms.hidden) != null;
        self.demanding = manager.atoms.attention != 0 and std.mem.indexOfScalar(Atom, atoms, manager.atoms.attention) != null;
        if (self.modes.requested.eql(flags)) return;
        const was = self.modes.requested;
        self.modes.requested = flags;
        if (self.surface) |surface| {
            // Manual snap is replaced by an explicit maximize request, and
            // comes back after it. An automatic split remains owned by the
            // workspace tree.
            if (flags.maximized() and !was.maximized() and surface.tile != 0) surface.maximize_tile = surface.tile;
            if (flags.horizontal or flags.vertical) surface.tile = 0;
            if (was.maximized() and !flags.maximized()) {
                if (surface.tile == 0 and !flags.horizontal and !flags.vertical) surface.tile = surface.maximize_tile;
                surface.maximize_tile = 0;
            }
        }
        self.planMode(manager);
        if (self.surface != null) @import("native_repaint_origin.zig").emit(manager.server, .xwm_windows_observe_states);
    }

    fn planMode(self: *Window, manager: *Manager) void {
        const surface = self.surface orelse return;
        if (surface.x_unmanaged or manager.server.head_count == 0) return;
        if (!self.modes.ownsGeometry() and self.modes.floating == null and surface.tile == 0 and surface.automatic_box.width == 0) return;
        self.free = null;
        const server = manager.server;
        // A frame depends on it.
        surface.fullscreen = self.modes.requested.fullscreen;
        const logical_work = c.window_x11_area(surface);
        if (surface.tile != 0) {
            const host = server.desktop_input;
            const gap = if (host != null and host.*.window_gap != null) host.*.window_gap.?(host.*.context) else 0;
            const tile: snap.Tile = @fromBackingInt(@intCast(surface.tile - 1));
            const box = snap.tileRect(c.struct_rediwm_snap, logical_work, tile, gap);
            self.modes.placement = self.hints.constrain(Mode.Rect.fromLogical(c.window_x11_fit(surface, box), server.logical.x, server.logical.y, server.x11_scale) orelse return);
        } else if (surface.automatic_box.width > 0) {
            self.modes.placement = self.hints.constrain(Mode.Rect.fromLogical(c.window_x11_fit(surface, surface.automatic_box), server.logical.x, server.logical.y, server.x11_scale) orelse return);
        } else self.modes.placement = null;
        if (!self.modes.ownsGeometry() and self.modes.floating == null) return;
        const full = Mode.Rect.fromLogical(c.output_area(surface, true), server.logical.x, server.logical.y, server.x11_scale) orelse return;
        const work = self.hints.constrain(Mode.Rect.fromLogical(c.window_x11_fit(surface, logical_work), server.logical.x, server.logical.y, server.x11_scale) orelse return);
        if (self.modes.plan(full, work)) |target| {
            const values: c.xcb_configure_window_value_list_t = .{ .x = target.x, .y = target.y, .width = @intCast(target.width), .height = @intCast(target.height) };
            const cookie = c.xcb_configure_window_aux(manager.connection, self.id, geometry_mask, &values);
            self.modes.sent(cookie.sequence);
        }
        if (self.modes.target == null) return;
        surface.maximized = self.modes.requested.maximized();
        if (server.docks != null) c.desktop_changed(server);
        _ = self.confirmMode(manager);
        _ = c.xcb_flush(manager.connection);
    }

    fn confirmMode(self: *Window, manager: *Manager) bool {
        const surface = self.surface orelse return false;
        const wanted = self.modes.target orelse return false;
        if (self.modes.awaiting or !wanted.eql(self.modes.observed) or
            surface.visual.buffer == null or surface.visual.buffer.*.image == null or
            surface.client_width != wanted.width or surface.client_height != wanted.height) return false;
        const changed = self.modes.confirm(surface.client_width, surface.client_height);
        var offset: c.struct_rediwm_snap = .{ .x = wanted.x, .y = wanted.y };
        c.native_x11_geometry(&offset, manager.server.x11_scale, false);
        const moved = surface.tree.*.node.x != manager.server.logical.x + offset.x or surface.tree.*.node.y != manager.server.logical.y + offset.y;
        self.x = wanted.x;
        self.y = wanted.y;
        surface.window.ack.state = if (self.modes.committed.fullscreen) c.XDG_TOPLEVEL_STATE_FULLSCREEN else if (self.modes.committed.maximized()) c.XDG_TOPLEVEL_STATE_MAXIMIZED else 0;
        if (moved) self.place(surface);
        c.window_x11_placed(surface);
        if (changed or moved) c.desktop_windows_changed(manager.server);
        return changed or moved;
    }

    fn modeMessage(self: *Window, manager: *Manager, action: Action, candidates: [2]Atom) bool {
        const reply = getProperty(manager, self.id, manager.atoms.net_state, c.XCB_ATOM_ATOM) orelse return false;
        defer c.free(reply);
        if (!validStateReply(reply)) return false;
        const current: [*]const Atom = @ptrCast(@alignCast(c.xcb_get_property_value(reply).?));
        var buffer: [1026]Atom = undefined;
        @memcpy(buffer[0..reply.value_len], current[0..reply.value_len]);
        const count = manager.atoms.modeAtoms().change(&buffer, reply.value_len, action, candidates);
        if (count > 1024) return false;
        const values = buffer[0..count];
        if (!std.mem.eql(Atom, current[0..reply.value_len], values))
            _ = c.xcb_change_property(manager.connection, c.XCB_PROP_MODE_REPLACE, self.id, manager.atoms.net_state, c.XCB_ATOM_ATOM, 32, @intCast(count), values.ptr);
        self.applyModal(manager, std.mem.indexOfScalar(Atom, values, manager.atoms.modal) != null);
        self.observeStates(manager, values, false);
        return true;
    }

    fn sendConfigure(self: *Window, manager: *Manager) void {
        const actual = self.modes.observed;
        if (!actual.valid()) return;
        const event: c.xcb_configure_notify_event_t = .{
            .response_type = c.XCB_CONFIGURE_NOTIFY,
            .event = self.id,
            .window = self.id,
            .x = @intCast(actual.x),
            .y = @intCast(actual.y),
            .width = @intCast(actual.width),
            .height = @intCast(actual.height),
            .border_width = self.border_width,
            .override_redirect = @intFromBool(self.override_redirect),
        };
        // XCB expects a complete protocol event even when this header's
        // struct occupies less than 32 bytes.
        var bytes: [32]u8 = @splat(0);
        @memcpy(bytes[0..@sizeOf(c.xcb_configure_notify_event_t)], std.mem.asBytes(&event));
        _ = c.xcb_send_event(manager.connection, 0, self.id, c.XCB_EVENT_MASK_STRUCTURE_NOTIFY, @ptrCast(&bytes));
    }

    fn configureRequest(self: *Window, manager: *Manager, event: *const c.xcb_configure_request_event_t) bool {
        if (!self.modes.ownsGeometry() or self.override_redirect) return false;
        // A partial maximize still lets the unconstrained axis be changed.
        if (self.modes.floating) |restore| {
            var next = restore;
            const flags = self.modes.requested;
            if (flags.any() and !flags.fullscreen and self.modes.placement == null) {
                if (!flags.horizontal) {
                    if (event.value_mask & c.XCB_CONFIG_WINDOW_X != 0) next.x = event.x;
                    if (event.value_mask & c.XCB_CONFIG_WINDOW_WIDTH != 0) next.width = event.width;
                }
                if (!flags.vertical) {
                    if (event.value_mask & c.XCB_CONFIG_WINDOW_Y != 0) next.y = event.y;
                    if (event.value_mask & c.XCB_CONFIG_WINDOW_HEIGHT != 0) next.height = event.height;
                }
                if (next.valid() and !next.eql(restore)) {
                    self.modes.floating = next;
                    self.planMode(manager);
                }
            }
        }
        // Reject covered geometry without leaving client requestors waiting.
        self.sendConfigure(manager);
        return true;
    }

    // Keep unrelated EWMH state atoms intact when the toolkit changes
    // modality after map. The initial state arrives as a window property.
    fn updateModal(self: *Window, manager: *Manager, action: Action, managed_map_request: bool) void {
        const reply = getProperty(manager, self.id, manager.atoms.net_state, c.XCB_ATOM_ATOM) orelse return;
        defer c.free(reply);
        if (!validStateReply(reply)) return;
        const atoms: [*]Atom = @ptrCast(@alignCast(c.xcb_get_property_value(reply).?));
        self.observeStates(manager, atoms[0..reply.value_len], managed_map_request);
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
        self.applyModal(manager, wanted);
    }

    // Set by the client itself; it only decides who may take a game's focus.
    fn readPid(self: *Window, manager: *Manager) void {
        self.pid = 0;
        if (manager.atoms.pid == 0) return;
        const reply = getProperty(manager, self.id, manager.atoms.pid, c.XCB_ATOM_CARDINAL) orelse return;
        defer c.free(reply);
        if (reply.format != 32 or c.xcb_get_property_value_length(reply) != @sizeOf(u32)) return;
        const value: [*]const u8 = @ptrCast(c.xcb_get_property_value(reply).?);
        self.pid = std.math.cast(i32, std.mem.bytesToValue(u32, value[0..@sizeOf(u32)])) orelse 0;
    }

    // Only read properties on the X dispatch path. Waiting for a reply may
    // queue further events, which that same dispatch loop will drain.
    fn readProperty(self: *Window, manager: *Manager, atom: Atom) void {
        if (atom == manager.atoms.net_state) return self.updateModal(manager, .read, false);
        if (atom == c.XCB_ATOM_WM_NORMAL_HINTS) return self.readHints(manager);
        if (atom == c.XCB_ATOM_WM_HINTS) return self.readUrgency(manager);
        if (atom != 0 and atom == manager.atoms.motif) return self.readMotif(manager);
        if (atom != c.XCB_ATOM_WM_NAME and atom != c.XCB_ATOM_WM_CLASS and atom != c.XCB_ATOM_WM_TRANSIENT_FOR) return;
        const reply = getProperty(manager, self.id, atom, c.XCB_GET_PROPERTY_TYPE_ANY) orelse return;
        defer c.free(reply);
        const length: usize = @intCast(c.xcb_get_property_value_length(reply));
        const value = @as([*]const u8, @ptrCast(c.xcb_get_property_value(reply).?))[0..length];
        if (atom == c.XCB_ATOM_WM_TRANSIENT_FOR) {
            const valid = reply.type == c.XCB_ATOM_WINDOW and reply.format == 32 and length == @sizeOf(Id);
            self.transient_for = if (valid) std.mem.bytesToValue(Id, value[0..@sizeOf(Id)]) else c.XCB_NONE;
            if (self.updateOwner(manager)) @import("native_repaint_origin.zig").emit(manager.server, .xwm_windows_read_property);
            return;
        }
        const text = if (atom == c.XCB_ATOM_WM_CLASS) className(value) else value;
        const field = if (atom == c.XCB_ATOM_WM_NAME) &self.title else &self.app;
        c.free(field.*);
        field.* = if (text.len != 0 and reply.format == 8) c.strndup(text.ptr, text.len) else null;
        if (atom == c.XCB_ATOM_WM_CLASS) {
            c.free(self.instance);
            const first = std.mem.sliceTo(value, 0);
            self.instance = if (first.len != 0 and reply.format == 8) c.strndup(first.ptr, first.len) else null;
        }
        self.publishNames();
    }

    /// The client asks to have its window moved or resized by the button that
    /// the user holds in it. The seat decides whether there is one.
    fn moveResize(self: *Window, manager: *Manager, words: *const [5]u32) void {
        if (!self.mapped or self.override_redirect) return;
        const surface = self.surface orelse return;
        const grab = manager.server.x11_grab orelse return;
        if (surface.map_id == 0) return;
        const root = [2]i32{ @bitCast(words[0]), @bitCast(words[1]) };
        const range = std.math.maxInt(u16);
        var at: c.struct_rediwm_snap = .{ .x = std.math.clamp(root[0], -range, range), .y = std.math.clamp(root[1], -range, range) };
        c.native_x11_geometry(&at, manager.server.x11_scale, false);
        var request: c.struct_x11_grab_request = .{ .button = words[3], .x = manager.server.logical.x + at.x, .y = manager.server.logical.y + at.y };
        switch (Mode.grip(words[2]) orelse return) {
            .cancel => request.cancel = true,
            .edges => |edges| request.edges = edges,
        }
        grab(surface, &request);
    }

    fn changeState(self: *Window, manager: *Manager, message: *const c.xcb_client_message_event_t) void {
        if (message.format != 32) return;
        const words = &message.data.data32;
        const atoms = &manager.atoms;
        if (message.type == atoms.net_state and words[0] <= @backingInt(Action.toggle)) {
            const action: Action = @fromBackingInt(@intCast(words[0]));
            const geometry = atoms.modeAtoms();
            if (atoms.attention != 0 and (words[1] == atoms.attention or words[2] == atoms.attention)) self.ask(switch (action) {
                .remove => false,
                .toggle => if (self.surface) |surface| !surface.attention else false,
                else => true,
            });
            if (!self.override_redirect and (geometry.geometry(words[1]) or geometry.geometry(words[2]))) {
                _ = self.modeMessage(manager, action, .{ words[1], words[2] });
                return;
            }
            if (words[1] == atoms.modal or words[2] == atoms.modal) return self.updateModal(manager, action, false);
        }
        if (atoms.change_state != 0 and message.type == atoms.change_state) {
            // ICCCM has no other request here. A client gets its window back
            // from the user.
            if (words[0] == iconic_state) self.iconify(manager);
            return;
        }
        // Nobody can tell whether the user is behind it: it asks, and gets no focus.
        if (atoms.active != 0 and message.type == atoms.active) return self.ask(true);
        if (atoms.move_resize != 0 and message.type == atoms.move_resize) return self.moveResize(manager, words);
        if (message.type != atoms.serial or self.surface != null) return;
        self.serial = words[0] | @as(u64, words[1]) << 32;
        self.associate(manager);
    }
};

/// Of WM_STATE, WM_HINTS and WM_CHANGE_STATE.
const iconic_state = 3;
/// Of WM_HINTS.
const urgency_hint: u32 = 1 << 8;

// The numbers are those of a _NET_WM_STATE message.
const Action = Mode.Action;
const geometry_mask: u16 = c.XCB_CONFIG_WINDOW_X | c.XCB_CONFIG_WINDOW_Y | c.XCB_CONFIG_WINDOW_WIDTH | c.XCB_CONFIG_WINDOW_HEIGHT;

fn validStateReply(reply: *const c.xcb_get_property_reply_t) bool {
    return reply.bytes_after == 0 and reply.value_len <= 1024 and
        ((reply.type == c.XCB_NONE and reply.value_len == 0) or
            (reply.type == c.XCB_ATOM_ATOM and reply.format == 32));
}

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
    window.* = .{ .id = event.window, .x = event.x, .y = event.y, .border_width = event.border_width, .override_redirect = event.override_redirect != 0, .modes = .{
        .observed = .{ .x = event.x, .y = event.y, .width = event.width, .height = event.height },
    } };
    manager.windows.prepend(&window.node);
    const mask: u32 = c.XCB_EVENT_MASK_PROPERTY_CHANGE;
    _ = c.xcb_change_window_attributes(manager.connection, window.id, c.XCB_CW_EVENT_MASK, &mask);
}

fn mapRequested(manager: *Manager, window: *Window) void {
    // Override-redirect windows bypass MapRequest. The XID may have held
    // that role on a previous map. Read the premap state with this managed
    // map proof, but leave the stored role to the actual MapNotify.
    window.iconic = window.readInitialIconic(manager);
    window.updateModal(manager, .read, true);
    for ([_]Atom{ c.XCB_ATOM_WM_TRANSIENT_FOR, c.XCB_ATOM_WM_NAME, c.XCB_ATOM_WM_CLASS }) |atom| window.readProperty(manager, atom);
    window.readPid(manager);
    window.readHints(manager);
    window.readMotif(manager);
    // A border lies outside the size that a window is given: with one, as xterm
    // asks for, it reaches over its tile and never has the size that is waited
    // for. Clients cannot set another one from here on (`geometry_mask`).
    if (window.border_width != 0) {
        const none: u32 = 0;
        _ = c.xcb_configure_window(manager.connection, window.id, c.XCB_CONFIG_WINDOW_BORDER_WIDTH, &none);
    }
    _ = c.xcb_map_window(manager.connection, window.id);
}

fn configureRequested(manager: *Manager, event: *const c.xcb_configure_request_event_t) void {
    if (find(manager, event.window)) |window| {
        if (window.configureRequest(manager, event)) return;
        const position = c.XCB_CONFIG_WINDOW_X | c.XCB_CONFIG_WINDOW_Y;
        if (!window.mapped and event.value_mask & position != 0 and (event.x != 0 or event.y != 0)) window.asked = true;
    }
    const values: c.xcb_configure_window_value_list_t = .{ .x = event.x, .y = event.y, .width = event.width, .height = event.height };
    _ = c.xcb_configure_window_aux(manager.connection, event.window, event.value_mask & geometry_mask, &values);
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
            if (raw.*.response_type & 0x80 != 0) return;
            const event: *const c.xcb_map_request_event_t = @ptrCast(raw);
            if (find(manager, event.window)) |window| mapRequested(manager, window);
        },
        c.XCB_MAP_NOTIFY => {
            // SendEvent cannot establish a real X server map.
            if (raw.*.response_type & 0x80 != 0) return;
            const event: *const c.xcb_map_notify_event_t = @ptrCast(raw);
            const window = find(manager, event.window) orelse return;
            window.mapped = true;
            window.override_redirect = event.override_redirect != 0;
            if (window.override_redirect) window.readProperty(manager, c.XCB_ATOM_WM_TRANSIENT_FOR) else window.publishWmState(manager, true);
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
            defer @import("native_state_note.zig").windows(manager.server);
            const rect: Mode.Rect = .{ .x = event.x, .y = event.y, .width = event.width, .height = event.height };
            if (window.modes.ownsGeometry()) {
                // Ignore SendEvent from clients; it proves no X server state.
                if (raw.*.response_type & 0x80 != 0) return;
                const confirmed = window.modes.observe(rect, raw.*.full_sequence);
                if (rect.valid()) window.border_width = event.border_width;
                if (window.modes.target == null and rect.valid()) window.planMode(manager);
                if (confirmed and window.confirmMode(manager)) @import("native_repaint_origin.zig").emit(manager.server, .xwm_windows_handle);
                return;
            }
            _ = window.modes.observe(rect, 0);
            window.x = event.x;
            window.y = event.y;
            window.border_width = event.border_width;
            if (window.free) |free| {
                // One of an earlier step, or this one. Otherwise the client
                // has gone elsewhere since.
                if (@as(i32, @bitCast(raw.*.full_sequence -% free.sequence)) < 0) return;
                if (free.target.eql(rect)) return window.settleFree(manager);
                window.free = null;
            }
            const surface = window.surface orelse return;
            window.place(surface);
            @import("native_repaint_origin.zig").emit(manager.server, .xwm_windows_handle_2);
        },
        c.XCB_CLIENT_MESSAGE => {
            const event: *const c.xcb_client_message_event_t = @ptrCast(raw);
            if (find(manager, event.window)) |window| window.changeState(manager, event);
        },
        c.XCB_UNMAP_NOTIFY => {
            // XWithdrawWindow sends a synthetic notification as well as
            // the actual unmap. A mapped window's acknowledgement belongs
            // only to the real event; it is already withdrawn otherwise.
            if (raw.*.response_type & 0x80 != 0) return;
            const event: *const c.xcb_unmap_notify_event_t = @ptrCast(raw);
            if (find(manager, event.window)) |window| {
                if (window.mapped) window.publishWmState(manager, false);
                window.detach();
            }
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
    window.modes.unmap();
    surface.xwindow = null;
    surface.x_unmanaged = false;
}

export fn xwm_mapped(surface: *Surface) void {
    const manager = Manager.of(surface.server).?;
    const window = Window.of(surface).?;
    if (!window.override_redirect and window.iconic) surface.minimized = true;
    // What the client wrote there itself, before it was shown.
    if (!window.override_redirect) window.publishState(manager, manager.atoms.attention, &window.demanding, false);
    _ = window.updateOwner(manager);
    var it = all(manager);
    while (it.next()) |child| {
        if (child.transient_for == window.id) _ = child.updateOwner(manager);
    }
}

// `window_refresh` tells every state; only a new one goes to the client. Show
// Desktop is none: its windows are not minimized.
export fn xwm_set_minimized(surface: *Surface, minimized: bool) void {
    const window = Window.of(surface) orelse return;
    if (!window.mapped or window.override_redirect or window.iconic == minimized) return;
    const manager = Manager.of(surface.server) orelse return;
    window.iconic = minimized;
    window.publishWmState(manager, true);
    _ = c.xcb_flush(manager.connection);
}

export fn xwm_set_attention(surface: *Surface, wanted: bool) void {
    const window = Window.of(surface) orelse return;
    if (!window.mapped or window.override_redirect) return;
    const manager = Manager.of(surface.server) orelse return;
    window.publishState(manager, manager.atoms.attention, &window.demanding, wanted);
    _ = c.xcb_flush(manager.connection);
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
    if (manager.atoms.active != 0) _ = c.xcb_change_property(connection, c.XCB_PROP_MODE_REPLACE, manager.root, manager.atoms.active, c.XCB_ATOM_WINDOW, 32, 1, &id);
    _ = c.xcb_flush(connection);
}

export fn xwm_commit_mode(surface: *Surface) void {
    const window = Window.of(surface) orelse return;
    const manager = Manager.of(surface.server).?;
    if (window.modes.target != null) _ = window.confirmMode(manager);
    window.settleFree(manager);
}

export fn xwm_geometry_settled(surface: *Surface) bool {
    const window = Window.of(surface) orelse return false;
    const mode = &window.modes;
    if (!window.mapped or window.free != null or mode.awaiting or !mode.observed.valid() or
        surface.client_width != mode.observed.width or surface.client_height != mode.observed.height or
        !mode.committed.eql(mode.requested) or (mode.placement != null and mode.target == null)) return false;
    if (mode.target) |target| {
        if (!target.eql(mode.observed)) return false;
    }
    return true;
}

export fn xwm_reconfigure(surface: *Surface) void {
    const window = Window.of(surface) orelse return;
    window.planMode(Manager.of(surface.server).?);
}

fn rectOf(surface: *const Surface, box: c.struct_rediwm_snap) ?Mode.Rect {
    const server: *const Server = surface.server;
    return Mode.Rect.fromLogical(box, server.logical.x, server.logical.y, server.x11_scale);
}

export fn xwm_move(surface: *Surface, x: i32, y: i32) void {
    const window = Window.of(surface) orelse return;
    const manager = Manager.of(surface.server) orelse return;
    const modes = &window.modes;
    const to = rectOf(surface, .{ .x = x, .y = y, .width = 1, .height = 1 }) orelse return;
    if (modes.ownsGeometry()) {
        // On its way back to where it floats: it goes here instead.
        if (modes.requested.any() or modes.placement != null) return;
        var floating = modes.floating orelse return;
        floating.x = to.x;
        floating.y = to.y;
        modes.floating = floating;
        return window.planMode(manager);
    }
    var box: c.struct_rediwm_snap = .{ .width = surface.client_width, .height = surface.client_height };
    c.native_x11_geometry(&box, surface.server.*.x11_scale, false);
    if (window.free) |free| box = free.box;
    box.x = x;
    box.y = y;
    var target = if (window.free) |free| free.target else modes.observed;
    target.x = to.x;
    target.y = to.y;
    if (target.valid()) window.sendFree(manager, .{ .target = target, .box = box });
}

export fn xwm_resize(surface: *Surface, box: c.struct_rediwm_snap, edges: u32) void {
    const window = Window.of(surface) orelse return;
    const manager = Manager.of(surface.server) orelse return;
    if (window.modes.ownsGeometry()) return;
    var target = rectOf(surface, box) orelse return;
    // In whole steps of the client; the edges that do not move stay.
    const size = window.hints.stepped(target);
    var fitted = box;
    if (size.width != target.width or size.height != target.height) {
        const factor = surface.server.*.x11_scale;
        fitted.width = scale.worldLength(size.width, factor);
        fitted.height = scale.worldLength(size.height, factor);
        if (edges & c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT != 0) fitted.x += box.width - fitted.width;
        if (edges & c.XDG_TOPLEVEL_RESIZE_EDGE_TOP != 0) fitted.y += box.height - fitted.height;
        target = rectOf(surface, fitted) orelse return;
        target.width = size.width;
        target.height = size.height;
    }
    window.sendFree(manager, .{ .target = target, .box = fitted, .edges = edges });
}

export fn xwm_floating(surface: *Surface, result: *c.struct_rediwm_snap) bool {
    const window = Window.of(surface) orelse return false;
    const floating = window.modes.floating orelse return false;
    const server: *const Server = surface.server;
    var box: c.struct_rediwm_snap = .{ .x = floating.x, .y = floating.y, .width = floating.width, .height = floating.height };
    c.native_x11_geometry(&box, server.x11_scale, false);
    box.x += server.logical.x;
    box.y += server.logical.y;
    result.* = box;
    return true;
}

export fn xwm_set_floating(surface: *Surface, box: c.struct_rediwm_snap) void {
    const window = Window.of(surface) orelse return;
    window.modes.floating = rectOf(surface, box) orelse return;
}

export fn xwm_position_asked(surface: *const Surface) bool {
    return if (Window.of(surface)) |window| window.asked else false;
}

export fn xwm_instance(surface: *const Surface) [*c]const u8 {
    return if (Window.of(surface)) |window| window.instance else null;
}

export fn xwm_layout_blocked(surface: *Surface) bool {
    const window = Window.of(surface) orelse return false;
    return window.modes.requested.any();
}

export fn xwm_apply_snap(surface: *Surface, tile: u32, maximize: bool) bool {
    const window = Window.of(surface) orelse return false;
    if (surface.x_unmanaged or window.modes.requested.fullscreen or tile > 6 or (maximize and tile != 0)) return false;
    const manager = Manager.of(surface.server) orelse return false;
    const atoms = manager.atoms;
    if (atoms.horizontal == 0 or atoms.vertical == 0) return false;
    const old_tile = surface.tile;
    const old_box = surface.automatic_box;
    const old_edges = surface.automatic_edges;
    const old_output = surface.automatic_output;
    const old_override = surface.automatic_override;
    const old_floating = surface.automatic_floating;
    const old_back = surface.maximize_tile;
    surface.maximize_tile = if (maximize) old_tile else 0;
    surface.tile = tile;
    surface.automatic_box = .{};
    surface.automatic_edges = 0;
    surface.automatic_output = 0;
    surface.automatic_override = manager.server.automatic_layout;
    surface.automatic_floating = surface.automatic_override;
    if (!window.modeMessage(manager, if (maximize) .add else .remove, .{ atoms.horizontal, atoms.vertical })) {
        surface.tile = old_tile;
        surface.automatic_box = old_box;
        surface.automatic_edges = old_edges;
        surface.automatic_output = old_output;
        surface.automatic_override = old_override;
        surface.automatic_floating = old_floating;
        surface.maximize_tile = old_back;
        return false;
    }
    window.planMode(manager);
    _ = c.xcb_flush(manager.connection);
    @import("native_repaint_origin.zig").emit(manager.server, .xwm_windows_xwm_apply_snap);
    return true;
}

export fn xwm_toggle_mode(surface: *Surface, fullscreen: bool) bool {
    const window = Window.of(surface) orelse return false;
    if (surface.x_unmanaged) return false;
    const manager = Manager.of(surface.server) orelse return false;
    const atoms = manager.atoms;
    if (fullscreen) {
        if (atoms.fullscreen == 0) return false;
        if (!window.modeMessage(manager, if (window.modes.requested.fullscreen) .remove else .add, .{ atoms.fullscreen, 0 })) return false;
    } else {
        if (atoms.horizontal == 0 or atoms.vertical == 0) return false;
        if (!window.modeMessage(manager, if (window.modes.requested.maximized()) .remove else .add, .{ atoms.horizontal, atoms.vertical })) return false;
    }
    _ = c.xcb_flush(manager.connection);
    return true;
}

/// Kills the X client that owns the window, without trusting _NET_WM_PID.
export fn xwm_force_close(surface: *Surface) void {
    const manager = Manager.of(surface.server).?;
    _ = c.xcb_kill_client(manager.connection, Window.of(surface).?.id);
    _ = c.xcb_flush(manager.connection);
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
