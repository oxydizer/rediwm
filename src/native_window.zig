// Each acknowledged configure travels with its commit, including across
// acquire fences. Focus changes must preserve outstanding placement.
const std = @import("std");
const c = @import("native_scene");
const band = @import("native_band.zig");
const snap = @import("snap_model.zig");
const seam = @import("move_seam.zig");
const seam_wire = @import("native_move_seam.zig");
const wl = @import("native_resource.zig");
const rules = @import("native_window_rules.zig");
const layouts = @import("native_auto_layout.zig");
const isWindow = @import("native_surface_role.zig").isWindow;
const R = wl.Resource;
const Client = wl.Client;
const Surface = c.struct_surface;
const Server = c.struct_server;
const Box = c.struct_rediwm_snap;
const Entry = c.struct_window_configure;
const xwayland = @hasDecl(c, "xwm_focus");

/// A window of the X window manager, which keeps its geometry: the client
/// takes every place without an acknowledgment. Inline: without X11 it is known
/// to be false where it is asked.
pub inline fn isX11(s: *const Surface) bool {
    return xwayland and s.xwindow != null and !s.x_unmanaged;
}

export fn window_x11_area(s: *Surface) Box {
    return manualArea(s);
}

export fn window_x11_fit(s: *Surface, box: Box) Box {
    const rim = band.snapshot(s);
    s.pending_window.requested_depth = band.depth(rim);
    s.pending_window.requested_header = rim.header;
    return band.inset(s, box);
}

export fn window_x11_placed(s: *Surface) void {
    s.window.ack.tiled_edges = if (s.maximized or s.fullscreen) 0 else if (s.tile != 0) tiledEdges(@fromBackingInt(@intCast(s.tile - 1))) else s.automatic_edges;
    if (!s.drag_restore.pending or !floats(s)) return;
    s.drag_restore.pending = false;
    s.restore = .{};
    // The pointer has moved on meanwhile.
    dragPosition(s, restoreDragBox(s, window_bounds(s)));
}

fn floats(s: *const Surface) bool {
    return !s.maximized and !s.fullscreen and s.tile == 0 and s.automatic_box.width == 0;
}

fn queue(s: *Surface) []Entry {
    if (s.serials.size == 0) return &.{};
    const data: [*]Entry = @ptrCast(@alignCast(s.serials.data.?));
    return data[0 .. s.serials.size / @sizeOf(Entry)];
}
fn configure(s: *Surface, box: Box, edges: u32, state: u32, tiled_edges: u32, restore_drag: u32, rim: band.Rim) void {
    const slot = c.wl_array_add(&s.serials, @sizeOf(Entry)) orelse return c.wl_resource_post_no_memory(s.role);
    const entry: *Entry = @ptrCast(@alignCast(slot));
    s.pending_window.requested_depth = band.depth(rim);
    s.pending_window.requested_header = rim.header;
    entry.* = .{ .rim = rim, .serial = c.wl_display_next_serial(s.server.*.display), .edges = edges, .state = state, .tiled_edges = tiled_edges, .restore_drag = restore_drag, .box = box };
    if (s.popup.resource != null) {
        s.popup.configured = box;
        c.xdg_popup_send_configure(s.popup.resource, box.x, box.y, box.width, box.height);
    } else {
        entry.decoration = @import("native_decoration.zig").announce(s);
        var flags: [6]u32 = undefined;
        var count: usize = 0;
        if (state != 0) {
            flags[count] = state;
            count += 1;
        }
        if (c.wl_resource_get_version(s.top) >= c.XDG_TOPLEVEL_STATE_TILED_LEFT_SINCE_VERSION) {
            for ([_]u32{ c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT, c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT, c.XDG_TOPLEVEL_RESIZE_EDGE_TOP, c.XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM }, [_]u32{ c.XDG_TOPLEVEL_STATE_TILED_LEFT, c.XDG_TOPLEVEL_STATE_TILED_RIGHT, c.XDG_TOPLEVEL_STATE_TILED_TOP, c.XDG_TOPLEVEL_STATE_TILED_BOTTOM }) |edge, flag| {
                if (tiled_edges & edge != 0) {
                    flags[count] = flag;
                    count += 1;
                }
            }
        }
        if (s.map_id != 0 and s.map_id == s.server.*.focused_window) {
            flags[count] = c.XDG_TOPLEVEL_STATE_ACTIVATED;
            count += 1;
        }
        var states = c.struct_wl_array{ .size = count * @sizeOf(u32), .data = &flags };
        c.xdg_toplevel_send_configure(s.top, box.width, box.height, &states);
        // Its mode may be new to them.
        if (s.server.*.docks != null) c.desktop_changed(s.server);
    }
    c.xdg_surface_send_configure(s.role, entry.serial);
    s.debug_configure_serial = entry.serial;
    if (s.phase == c.INITIAL) s.phase = c.CONFIGURED;
}
fn activationConfigure(s: *Surface) void {
    const entries = queue(s);
    const req = if (entries.len != 0) entries[entries.len - 1] else s.pending_window.ack;
    if (req.serial != 0) return configure(s, req.box, req.edges, req.state, req.tiled_edges, req.restore_drag, req.rim);
    if (s.maximized or s.fullscreen or s.tile != 0 or s.automatic_box.width != 0) return window_configure(s);
    configure(s, .{}, 0, 0, 0, 0, .{});
}
/// The frame or its negotiated mode changed, not the placement: a fixed
/// window is fitted to its area again, a floating one keeps its size.
pub export fn window_reconfigure(s: *Surface) void {
    if (isX11(s)) return window_configure(s);
    if (s.maximized or s.fullscreen or s.tile != 0 or s.automatic_box.width != 0) return window_configure(s);
    activationConfigure(s);
}
export fn window_focus(server: *Server, target: ?*Surface) void {
    const previous = server.focused_window;
    const next = if (target) |s| s.root.*.map_id else 0;
    if (next == previous) return;
    server.focused_window = next;
    if (xwayland and server.xwm != null) c.xwm_focus(server, if (target) |s| s.root else null);
    if (target) |s| {
        c.window_owner(s.root).*.last_active = next;
        if (isWindow(s.root)) {
            server.focus_sequence +|= 1;
            s.root.*.focus_order = server.focus_sequence;
        }
    }
    var it = wl.Surfaces.init(&server.surfaces);
    while (it.next()) |s| {
        if (s.base == null or s.top == null or s.map_id == 0) continue;
        if (s.map_id == next or s.map_id == previous) activationConfigure(s);
    }
    c.desktop_windows_changed(server);
}
export fn window_take_configure(s: *Surface, serial: u32) bool {
    const entries = queue(s);
    for (entries, 0..) |entry, i| {
        if (entry.serial != serial) continue;
        s.pending_window.ack = entry;
        const remaining = entries[i + 1 ..];
        @memmove(entries[0..remaining.len], remaining);
        s.serials.size = remaining.len * @sizeOf(Entry);
        s.phase = c.ACKED;
        return true;
    }
    return false;
}
fn surface(r: R) *Surface {
    return wl.owner(Surface, r).?;
}
export fn window_ack(_: Client, r: R, serial: u32) void {
    if (!window_take_configure(surface(r), serial)) c.wl_resource_post_error(r, c.XDG_SURFACE_ERROR_INVALID_SERIAL, "unexpected configure serial");
}
export fn window_geometry(_: Client, r: R, x: i32, y: i32, w: i32, h: i32) void {
    if (w <= 0 or h <= 0) return c.wl_resource_post_error(r, c.XDG_SURFACE_ERROR_INVALID_SIZE, "empty window geometry");
    const s = surface(r);
    const box = Box{ .x = x, .y = y, .width = w, .height = h };
    if (!std.meta.eql(s.pending_window.geometry, box)) s.geometry_dirty = true;
    s.pending_window.geometry = box;
}
export fn window_bounds(s: *Surface) Box {
    var box = s.window.geometry;
    if (box.width == 0) c.rediwm_buffer_size(s.visual.buffer, &box.width, &box.height);
    box.x = c.rediwm_node_coordinate(@as(i64, s.tree.*.node.x) + box.x);
    box.y = c.rediwm_node_coordinate(@as(i64, s.tree.*.node.y) + box.y);
    return box;
}
fn shift(s: *Surface, dx: i64, dy: i64) void {
    const node = &s.tree.*.node;
    c.rediwm_node_set_position(node, c.rediwm_node_coordinate(node.x + dx), c.rediwm_node_coordinate(node.y + dy));
}
export fn window_apply(s: *Surface, update: *c.struct_update) void {
    const previous = s.window.geometry;
    if (update.window.ack.serial == 0) {
        update.window.ack.rim = s.window.ack.rim;
        update.window.ack.decoration = s.window.ack.decoration;
        update.window.ack.state = s.window.ack.state;
        update.window.ack.tiled_edges = s.window.ack.tiled_edges;
    }
    s.window = update.window;
    if (update.image == null) return;
    const ack = update.window.ack;
    if (ack.serial != 0) {
        s.debug_applied_ack_serial = ack.serial;
        @import("native_surface_role.zig").windowSound(s, .commit);
    }
    const dx = @as(i64, s.window.geometry.x) - previous.x;
    const dy = @as(i64, s.window.geometry.y) - previous.y;
    if (dx != 0 or dy != 0) {
        // Popup nodes use the buffer origin. Clients use the visible geometry.
        var it = wl.Iterator(c.struct_popup, "link").init(&s.server.*.popups);
        while (it.next()) |popup| if (popup.parent == s) shift(surface(popup.resource), dx, dy);
        if (ack.box.width == 0 and (s.map_id != 0 or s.popup.parent != null)) shift(s, -dx, -dy);
    }
    if (ack.restore_drag == 0 and s.drag_restore.pending and ack.serial != 0 and ack.state == 0 and ack.tiled_edges == 0) {
        // A previously acquired floating commit can retire before the new
        // tagged configure. Do not consume the drag's restore geometry.
        if (ack.box.width != 0 and (dx != 0 or dy != 0)) shift(s, -dx, -dy);
        return;
    }
    if (ack.restore_drag != 0) {
        if (ack.restore_drag == s.drag_restore.generation and !s.drag_restore.pending and s.drag_restore.held and
            s.server.*.locker == null and s.owner == null and !s.maximized and !s.fullscreen and s.tile == 0 and s.automatic_box.width == 0)
        {
            // Activation replies cloned while the restore was pending can
            // commit a different actual size. Hold the current pointer.
            dragPosition(s, restoreDragBox(s, window_bounds(s)));
            return;
        }
        // Old or duplicate floating replies can change the committed buffer
        // size, but must not overwrite the current window position.
        if (ack.restore_drag != s.drag_restore.generation or !s.drag_restore.pending or
            s.maximized or s.fullscreen or s.tile != 0 or s.automatic_box.width != 0 or s.owner != null)
        {
            if (ack.restore_drag == s.drag_restore.generation and s.drag_restore.pending) interruptRestoreDrag(s);
            if (dx != 0 or dy != 0) shift(s, -dx, -dy);
            return;
        }
        s.drag_restore.pending = false;
        s.restore = .{};
        const box = restoreDragBox(s, window_bounds(s));
        dragPosition(s, box);
        return;
    }
    if (ack.box.width == 0) return;
    if (ack.state == 0 and ack.edges == 0 and ack.tiled_edges == 0 and !s.maximized and !s.fullscreen and s.tile == 0 and s.automatic_box.width == 0) s.restore = .{};
    const actual = window_bounds(s);
    var x = @as(i64, ack.box.x) - s.window.geometry.x;
    var y = @as(i64, ack.box.y) - s.window.geometry.y;
    if (s.popup.parent != null) {
        x += s.popup.parent.*.window.geometry.x;
        y += s.popup.parent.*.window.geometry.y;
    }
    if (ack.edges & c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT != 0) x += @as(i64, ack.box.width) - actual.width;
    if (ack.edges & c.XDG_TOPLEVEL_RESIZE_EDGE_TOP != 0) y += @as(i64, ack.box.height) - actual.height;
    c.rediwm_node_set_position(&s.tree.*.node, c.rediwm_node_coordinate(x), c.rediwm_node_coordinate(y));
}
export fn window_resize(s: *Surface, box: Box, edges: u32, active: bool) void {
    if (isX11(s)) return c.xwm_resize(s, box, edges);
    configure(s, box, edges, if (active) c.XDG_TOPLEVEL_STATE_RESIZING else 0, 0, 0, .{});
}
fn destroy(_: Client, r: R) callconv(.c) void {
    if (surface(r).decoration) |decoration|
        return c.wl_resource_post_error(decoration, c.ZXDG_TOPLEVEL_DECORATION_V1_ERROR_ORPHANED, "destroy the decoration first");
    c.wl_resource_destroy(r);
}
fn minimum(_: Client, r: R, w: i32, h: i32) callconv(.c) void {
    if (w < 0 or h < 0) return c.wl_resource_post_error(r, c.XDG_TOPLEVEL_ERROR_INVALID_SIZE, "negative minimum size");
    const limits = &surface(r).pending_window.limits;
    limits.min_width = w;
    limits.min_height = h;
}
fn maximum(_: Client, r: R, w: i32, h: i32) callconv(.c) void {
    if (w < 0 or h < 0) return c.wl_resource_post_error(r, c.XDG_TOPLEVEL_ERROR_INVALID_SIZE, "negative maximum size");
    const limits = &surface(r).pending_window.limits;
    limits.max_width = w;
    limits.max_height = h;
}
fn move(_: Client, r: R, seat: R, serial: u32) callconv(.c) void {
    const s = surface(r);
    if (s.server.*.begin_grab) |begin| begin(s, seat, serial, 0);
}
fn resize(_: Client, r: R, seat: R, serial: u32, edges: u32) callconv(.c) void {
    switch (edges) {
        c.XDG_TOPLEVEL_RESIZE_EDGE_NONE => return,
        c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT, c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT, c.XDG_TOPLEVEL_RESIZE_EDGE_TOP, c.XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM, c.XDG_TOPLEVEL_RESIZE_EDGE_TOP_LEFT, c.XDG_TOPLEVEL_RESIZE_EDGE_TOP_RIGHT, c.XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM_LEFT, c.XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM_RIGHT => {},
        else => return c.wl_resource_post_error(r, c.XDG_TOPLEVEL_ERROR_INVALID_RESIZE_EDGE, "invalid resize edge"),
    }
    const s = surface(r);
    if (s.server.*.begin_grab) |begin| begin(s, seat, serial, edges);
}
// The scene root is absent on a disabled (minimized or off-workspace)
// window, even though its mapped client and close protocol are still live.
// Unmapping or destroying either role retires its map ID and backing image.
fn closeEligible(s: *const Surface) bool {
    if (s.server == null or s.server.*.locker != null or s.map_id == 0 or s.base == null or
        s.visual.buffer == null or s.visual.buffer.*.image == null) return false;
    if (s.top != null) return true;
    return xwayland and s.xwindow != null and !s.x_unmanaged and s.server.*.xwm != null;
}

export fn window_close(target: ?*Surface) void {
    const s = target orelse return;
    if (!closeEligible(s)) return;
    if (s.tab_group != null and s.server.*.tab_host.*.close.?(s)) return;
    window_send_close(s);
}

/// Asks this window alone, also in a tab group.
pub export fn window_send_close(s: *Surface) void {
    if (!closeEligible(s)) return;
    if (s.top != null) c.xdg_toplevel_send_close(s.top);
    if (xwayland and s.xwindow != null) c.xwm_close(s);
}

/// Classic's `forceClose`: past the client's close handler, for an application
/// that does not answer. Only the window's own client is ended.
export fn window_force_close(target: ?*Surface) void {
    const s = target orelse return;
    if (!closeEligible(s)) return;
    if (xwayland and s.xwindow != null) return c.xwm_force_close(s);
    const client = c.wl_resource_get_client(s.top);
    var pid: c.pid_t = 0;
    c.wl_client_get_credentials(client, &pid, null, null);
    if (pid > 1 and pid != std.c.getpid()) std.posix.kill(pid, std.posix.SIG.KILL) catch {};
    c.wl_client_destroy(client);
}

// Match Classic close_window: an explicit mapping receives the polite
// protocol close, including a parent with a modal child. Without an ID,
// use the real keyboard focus root, never a retained seat selection.
pub fn closeTarget(server: *Server, id: ?u64) !*Surface {
    if (server.locker != null) return error.SessionLocked;
    if (id) |requested| {
        if (requested != 0) {
            var surfaces = wl.Surfaces.init(&server.surfaces);
            while (surfaces.next()) |s| {
                if (s.map_id == requested and closeEligible(s)) return s;
            }
        }
        return error.UnknownWindow;
    }
    const seat: *c.struct_seat = server.seat orelse return error.NoFocusedWindow;
    const focus: *Surface = seat.focus orelse return error.NoFocusedWindow;
    // Do not dereference an old focus pointer between unmap and focus
    // bookkeeping. Both the focus leaf and its root must still be live.
    var surfaces = wl.Surfaces.init(&server.surfaces);
    const root = while (surfaces.next()) |s| {
        if (s == focus) break s.root;
    } else null;
    if (root == null) return error.NoFocusedWindow;
    surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |s| {
        if (s == root and closeEligible(s) and c.window_visible(s)) return s;
    }
    return error.NoFocusedWindow;
}

test "native read IPC close target uses mapped IDs and actual focus" {
    const t = std.testing;
    var server: Server = .{};
    var seat: c.struct_seat = .{};
    server.seat = &seat;
    c.wl_list_init(&server.surfaces);
    var resource: c.struct_wl_resource = undefined;
    const image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 1, 1, null, 0) orelse return error.OutOfMemory;
    defer _ = c.pixman_image_unref(image);
    var parent_buffer: c.struct_rediwm_buffer = .{ .image = image };
    var dialog_buffer: c.struct_rediwm_buffer = .{ .image = image };
    var parent: Surface = .{ .server = &server, .base = &resource, .top = &resource, .map_id = 1, .workspace_id = 1 };
    var dialog: Surface = .{ .server = &server, .base = &resource, .top = &resource, .map_id = 2, .owner = &parent, .modal = true };
    parent.visual.buffer = &parent_buffer;
    dialog.visual.buffer = &dialog_buffer;
    parent.root = &parent;
    dialog.root = &dialog;
    c.wl_list_insert(&server.surfaces, &parent.link);
    c.wl_list_insert(&server.surfaces, &dialog.link);
    seat.selected = &parent;
    try t.expectError(error.NoFocusedWindow, closeTarget(&server, null));
    try t.expectError(error.UnknownWindow, closeTarget(&server, 0));
    try t.expectError(error.UnknownWindow, closeTarget(&server, 99));

    // A focused child (or its popup/subsurface) is not the group owner.
    var leaf: Surface = .{ .root = &dialog };
    seat.focus = &leaf;
    try t.expectError(error.NoFocusedWindow, closeTarget(&server, null));
    c.wl_list_insert(&server.surfaces, &leaf.link);
    try t.expectEqual(&dialog, try closeTarget(&server, null));
    try t.expectEqual(&parent, try closeTarget(&server, 1));
    try t.expectEqual(&dialog, try closeTarget(&server, 2));

    // Disabled scene nodes still have a live close endpoint. Inactive or
    // minimized windows cannot supply the implicit keyboard focus target.
    server.workspace_enabled = true;
    server.workspace_id = 2;
    parent.root = null;
    dialog.root = null;
    try t.expectEqual(&parent, try closeTarget(&server, 1));
    try t.expectError(error.NoFocusedWindow, closeTarget(&server, null));
    server.workspace_id = 1;
    parent.minimized = true;
    try t.expectEqual(&parent, try closeTarget(&server, 1));
    try t.expectError(error.NoFocusedWindow, closeTarget(&server, null));
    parent.minimized = false;

    // A role loss, missing image or retired ID must not select a stale
    // endpoint. These are not polite-close acknowledgments.
    dialog.top = null;
    try t.expectError(error.UnknownWindow, closeTarget(&server, 2));
    dialog.top = &resource;
    dialog_buffer.image = null;
    try t.expectError(error.UnknownWindow, closeTarget(&server, 2));
    dialog_buffer.image = image;
    dialog.map_id = 0;
    try t.expectError(error.UnknownWindow, closeTarget(&server, 2));

    server.locker = &server.guard;
    try t.expectError(error.SessionLocked, closeTarget(&server, 1));
    try t.expectError(error.SessionLocked, closeTarget(&server, null));
    // This must not try to post to the deliberately non-live resource.
    window_close(&parent);
}

// IPC geometry is compositor-owned intent, not a synthetic configure ACK.
// The caller is the same private KMS fixture used by focus and close.
fn ipcTarget(server: *Server, id: u64) !*Surface {
    if (server.locker != null) return error.SessionLocked;
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |s| {
        if (id != 0 and s.map_id == id and closeEligible(s) and s.tree != null) return s;
    }
    return error.UnknownWindow;
}

fn ipcMutable(s: *Surface) !void {
    if (!isWindow(s) or s.fullscreen or s.maximized or s.tile != 0 or (isX11(s) and s.automatic_box.width != 0)) return error.Unsupported;
    const server: *Server = s.server;
    if (server.seat != null and (server.seat.*.grab.target == s or server.seat.*.grab.peer == s)) return error.Busy;
    if (s.drag_restore.pending or s.drag_restore.held or c.tree_geometry_pending(s)) return error.Busy;
}

// A size configure contains server-only placement metadata; the wire
// carries only its dimensions and states. Reanchor that metadata without
// manufacturing an acknowledgment or altering the advertised client size.
fn ipcAnchor(entry: *Entry, x: i32, y: i32) void {
    if (entry.serial == 0 or entry.box.width == 0) return;
    entry.box.x = x;
    entry.box.y = y;
}

fn ipcFree(entry: Entry) bool {
    return entry.serial == 0 or (entry.state == 0 and entry.edges == 0 and entry.tiled_edges == 0 and entry.restore_drag == 0);
}

fn ipcMoveReady(s: *Surface) !void {
    try ipcMutable(s);
    for (queue(s)) |entry| if (!ipcFree(entry)) return error.Busy;
    if (!ipcFree(s.pending_window.ack)) return error.Busy;
}

fn ipcPosition(s: *Surface, x: i32, y: i32) void {
    for (queue(s)) |*entry| ipcAnchor(entry, x, y);
    ipcAnchor(&s.pending_window.ack, x, y);
    if (s.restore.width != 0) {
        s.restore.x = x;
        s.restore.y = y;
    }
    c.rediwm_node_set_position(&s.tree.*.node, c.rediwm_node_coordinate(@as(i64, x) - s.window.geometry.x), c.rediwm_node_coordinate(@as(i64, y) - s.window.geometry.y));
    if (isX11(s)) c.xwm_move(s, x, y);
}

fn ipcOffset(box: Box, source: Box, target: Box) Box {
    var result = box;
    const max_x = @as(i64, target.x) + @max(0, @as(i64, target.width) - @max(1, box.width));
    const max_y = @as(i64, target.y) + @max(0, @as(i64, target.height) - @max(1, box.height));
    result.x = c.rediwm_node_coordinate(std.math.clamp(@as(i64, target.x) + box.x - source.x, @as(i64, target.x), max_x));
    result.y = c.rediwm_node_coordinate(std.math.clamp(@as(i64, target.y) + box.y - source.y, @as(i64, target.y), max_y));
    return result;
}

fn ipcReachable(box: Box, area: Box) bool {
    const strip = @min(box.height, 24);
    const x = @min(@as(i64, box.x) + box.width, @as(i64, area.x) + area.width) - @max(@as(i64, box.x), area.x);
    const y = @min(@as(i64, box.y) + strip, @as(i64, area.y) + area.height) - @max(@as(i64, box.y), area.y);
    return x >= @min(32, box.width) and y >= @min(12, strip);
}

fn ipcLeaveAutomatic(s: *Surface) bool {
    const automatic = s.automatic_box.width != 0;
    if (s.server.*.automatic_layout and s.owner == null) {
        s.automatic_override = true;
        s.automatic_floating = true;
    }
    s.automatic_box = .{};
    s.automatic_edges = 0;
    s.automatic_output = 0;
    s.strip_return = .{};
    return automatic;
}

pub fn ipcMove(server: *Server, id: u64, x: i32, y: i32, output: ?[]const u8) !void {
    const s = try ipcTarget(server, id);
    try ipcMoveReady(s);
    if (server.head_count == 0) return error.OutputUnavailable;
    const geometry = @import("native_output_geometry.zig");
    const source_head = &server.heads[if (s.visual.primary < server.head_count) s.visual.primary else 0];
    const source = geometry.usableArea(server, source_head);
    if (source.width <= 0 or source.height <= 0) return error.OutputUnavailable;
    const old = window_bounds(s);
    var next = old;
    if (s.automatic_box.width != 0 and validRestoreSize(s.restore)) {
        next.width = s.restore.width;
        next.height = s.restore.height;
    }
    if (output) |name| {
        const head = for (server.heads[0..server.head_count]) |*candidate| {
            if (std.mem.eql(u8, name, std.mem.sliceTo(&candidate.mode.name, 0))) break candidate;
        } else return error.UnknownOutput;
        const target = geometry.usableArea(server, head);
        if (target.width <= 0 or target.height <= 0) return error.OutputUnavailable;
        next = ipcOffset(next, source, target);
        // Preflight every attached child before moving anything. Fixed
        // child modes retain their own placement, as in Classic.
        var children = wl.Surfaces.init(&server.surfaces);
        while (children.next()) |child| {
            if (child.owner != s or !closeEligible(child) or child.tree == null or child.fullscreen or child.maximized) continue;
            try ipcMoveReady(child);
        }
    } else {
        next.x = x;
        next.y = y;
        const reachable = for (server.heads[0..server.head_count]) |*head| {
            if (ipcReachable(next, geometry.usableArea(server, head))) break true;
        } else false;
        if (!reachable) next = ipcOffset(next, source, source);
    }
    if (s.automatic_box.width == 0 and next.x == old.x and next.y == old.y and (!server.automatic_layout or s.automatic_floating)) return;
    if (s.automatic_box.width != 0) {
        const before = s.serials.size;
        window_resize(s, next, 0, false);
        if (s.serials.size == before) return error.OutOfMemory;
    }
    _ = ipcLeaveAutomatic(s);
    ipcPosition(s, next.x, next.y);
    if (output != null) {
        const dx = @as(i64, next.x) - old.x;
        const dy = @as(i64, next.y) - old.y;
        var children = wl.Surfaces.init(&server.surfaces);
        while (children.next()) |child| {
            if (child.owner != s or !closeEligible(child) or child.tree == null or child.fullscreen or child.maximized) continue;
            const box = window_bounds(child);
            ipcPosition(child, c.rediwm_node_coordinate(@as(i64, box.x) + dx), c.rediwm_node_coordinate(@as(i64, box.y) + dy));
        }
    }
    c.desktop_windows_changed(server);
    @import("native_repaint_origin.zig").emit(server, .seat_grab_move_to);
}

pub fn ipcResize(server: *Server, id: u64, width: i32, height: i32) !void {
    const s = try ipcTarget(server, id);
    if (width <= 0 or height <= 0) return error.InvalidCoordinates;
    try ipcMutable(s);
    var box = window_bounds(s);
    const limits = s.window.limits;
    const max_w: i32 = if (limits.max_width <= 0) c.MAX_SIDE else @min(c.MAX_SIDE, limits.max_width);
    const max_h: i32 = if (limits.max_height <= 0) c.MAX_SIDE else @min(c.MAX_SIDE, limits.max_height);
    box.width = std.math.clamp(width, std.math.clamp(limits.min_width, 1, max_w), max_w);
    box.height = std.math.clamp(height, std.math.clamp(limits.min_height, 1, max_h), max_h);
    const before = s.serials.size;
    window_resize(s, box, 0, false);
    if (!isX11(s) and s.serials.size == before) return error.OutOfMemory;
    _ = ipcLeaveAutomatic(s);
    // Applied bounds remain unchanged until the actual client commit.
}

test "IPC window geometry preserves dimensions and clamps translated positions" {
    const t = std.testing;
    const source: Box = .{ .x = -1000, .y = 40, .width = 1000, .height = 700 };
    const target: Box = .{ .x = 0, .y = -100, .width = 600, .height = 500 };
    const box: Box = .{ .x = -900, .y = 80, .width = 320, .height = 240 };
    try t.expectEqual(Box{ .x = 100, .y = -60, .width = 320, .height = 240 }, ipcOffset(box, source, target));
    try t.expectEqual(Box{ .x = 280, .y = 160, .width = 320, .height = 240 }, ipcOffset(.{ .x = 2147483647, .y = 2147483647, .width = 320, .height = 240 }, source, target));
    try t.expect(ipcReachable(box, source));
    try t.expect(!ipcReachable(box, target));
    var entry: Entry = .{ .serial = 7, .box = box };
    try t.expect(ipcFree(entry));
    ipcAnchor(&entry, 20, 30);
    try t.expectEqual(@as(u32, 7), entry.serial);
    try t.expectEqual(Box{ .x = 20, .y = 30, .width = 320, .height = 240 }, entry.box);
    entry.state = c.XDG_TOPLEVEL_STATE_MAXIMIZED;
    try t.expect(!ipcFree(entry));
}

test "IPC move reanchors outstanding resized configure without applying or consuming ACK" {
    const t = std.testing;
    var server: Server = .{};
    c.wl_list_init(&server.surfaces);
    c.wl_list_init(&server.popups);
    var tree: c.struct_rediwm_tree = .{};
    var s: Surface = .{ .server = &server, .tree = &tree, .map_id = 77 };
    s.window.geometry = .{ .x = 2, .y = 3, .width = 100, .height = 80 };
    defer c.wl_array_release(&s.serials);
    const p = c.wl_array_add(&s.serials, @sizeOf(Entry)) orelse return error.OutOfMemory;
    const requested: *Entry = @ptrCast(@alignCast(p));
    requested.* = .{ .serial = 12, .box = .{ .width = 320, .height = 240 } };
    ipcPosition(&s, 120, 140);
    try t.expectEqual(@as(i32, 118), tree.node.x);
    try t.expectEqual(@as(i32, 137), tree.node.y);
    try t.expectEqual(@as(i32, 100), window_bounds(&s).width);
    try t.expectEqual(@as(usize, 1), queue(&s).len);
    try t.expectEqual(@as(u32, 0), s.pending_window.ack.serial);
    try t.expect(window_take_configure(&s, 12));
    try t.expectEqual(@as(i32, 100), window_bounds(&s).width);
    // The same server-side transaction that retires an acquired client
    // commit consumes the rebased metadata, not the obsolete old origin.
    var update: c.struct_update = .{ .window = s.pending_window, .image = @ptrCast(&tree) };
    update.window.geometry = .{ .x = 2, .y = 3, .width = 320, .height = 240 };
    window_apply(&s, &update);
    try t.expectEqual(Box{ .x = 120, .y = 140, .width = 320, .height = 240 }, window_bounds(&s));
    try t.expectEqual(@as(u32, 12), s.debug_applied_ack_serial);
}

fn setText(client: Client, s: *Surface, slot: *[*c]u8, text: [*c]const u8, repair_title: bool) void {
    const copy = c.strdup(text);
    if (copy == null) return c.wl_client_post_no_memory(client);
    if (repair_title) @import("native_title_text.zig").repair(std.mem.span(copy));
    c.free(slot.*);
    slot.* = copy;
    if (s.map_id != 0) {
        c.desktop_windows_changed(s.server);
        if (rules.update(s)) {
            rules.reconcile(s.server);
            @import("native_repaint_origin.zig").emit(s.server, .window_rules_changed);
        }
    }
}
fn title(client: Client, r: R, text: [*c]const u8) callconv(.c) void {
    const s = surface(r);
    if (s.title != null and c.strcmp(s.title, text) == 0) return;
    setText(client, s, &s.title, text, true);
}
fn appId(client: Client, r: R, text: [*c]const u8) callconv(.c) void {
    const s = surface(r);
    setText(client, s, &s.app_id, text, false);
}
export fn window_fullscreen(s: *const Surface) bool {
    return s.window.ack.state == c.XDG_TOPLEVEL_STATE_FULLSCREEN;
}
export fn window_minimize(target: *Surface) void {
    var s = target;
    while (s.modal and s.owner != null) s = s.owner;
    if (s.server.*.desktop_input == null or s.root == null or s.minimized) return;
    if (s.drag_restore.held) window_drag_restore_end(s, true);
    c.popup_close_children(s);
    @import("native_surface_role.zig").windowSound(s, .minimize);
    s.minimized = true;
    s.strip_return = .{};
    layouts.cancelWindowSlide(s);
    c.window_refresh(s.server);
    @import("native_repaint_origin.zig").emit(s.server, .window_window_minimize);
}
fn minimize(_: Client, r: R) callconv(.c) void {
    window_minimize(surface(r));
}
fn advertise(s: *Surface) void {
    const version = c.wl_resource_get_version(s.top);
    if (version >= c.XDG_TOPLEVEL_WM_CAPABILITIES_SINCE_VERSION) {
        var actions = [_]u32{ c.XDG_TOPLEVEL_WM_CAPABILITIES_MAXIMIZE, c.XDG_TOPLEVEL_WM_CAPABILITIES_FULLSCREEN, c.XDG_TOPLEVEL_WM_CAPABILITIES_MINIMIZE, c.XDG_TOPLEVEL_WM_CAPABILITIES_WINDOW_MENU };
        const host = s.server.*.desktop_input;
        const count: usize = if (host == null) 2 else if (s.server.*.show_window_menu != null and host.*.show_window_menu != null and host.*.xdg_window_menu != null and host.*.dismiss_xdg_window_menu != null) 4 else 3;
        var supported = c.struct_wl_array{ .data = &actions, .size = count * @sizeOf(u32) };
        c.xdg_toplevel_send_wm_capabilities(s.top, &supported);
    }
    if (version >= c.XDG_TOPLEVEL_CONFIGURE_BOUNDS_SINCE_VERSION) {
        const area = c.output_area(if (s.owner != null) s.owner else s, false);
        c.xdg_toplevel_send_configure_bounds(s.top, area.width, area.height);
    }
}
export fn window_configure(s: *Surface) void {
    if (xwayland and s.xwindow != null) return c.xwm_reconfigure(s);
    if (s.popup.parent != null) return configure(s, c.popup_placement(s), 0, 0, 0, 0, .{});
    if (s.phase == c.INITIAL) advertise(s);
    // Preserve an accepted edge-drop anchor through a transient disconnect
    // of every output. There is no live replacement geometry yet.
    if (s.manual_snap_output != 0 and s.server.*.head_count == 0 and !s.fullscreen and (s.maximized or s.tile != 0)) return;
    const state: u32 = if (s.fullscreen) c.XDG_TOPLEVEL_STATE_FULLSCREEN else if (s.maximized) c.XDG_TOPLEVEL_STATE_MAXIMIZED else 0;
    const tile: ?snap.Tile = if (state == 0 and s.tile != 0) @fromBackingInt(@intCast(s.tile - 1)) else null;
    const box = if (state != 0) (if (s.fullscreen) c.output_area(s, true) else manualArea(s)) else if (tile) |t|
        manualTileBox(s, t)
    else if (s.automatic_box.width != 0)
        s.automatic_box
    else
        s.restore;
    if (tile != null and (box.width <= 0 or box.height <= 0)) return;
    if (s.visual.outputs == 0) c.scale_membership(s, 0);
    const restore_drag = if (s.drag_restore.pending and state == 0 and tile == null and s.automatic_box.width == 0) s.drag_restore.generation else 0;
    const client = if (s.maximized or tile != null or s.automatic_box.width != 0) band.inset(s, box) else box;
    configure(s, client, if (tile != null and s.manual_half.output_id != 0) innerEdge(tile.?) else 0, state, if (tile) |t| tiledEdges(t) else if (state == 0) s.automatic_edges else 0, restore_drag, if (!s.fullscreen and (s.maximized or tile != null or s.automatic_box.width != 0)) band.snapshot(s) else .{});
}
fn windowGap(s: *Surface) u32 {
    const host = s.server.*.desktop_input;
    if (host != null) if (host.*.window_gap) |gap| return gap(host.*.context);
    return 0;
}

const headArea = @import("native_output_geometry.zig").usableArea;

fn nestedSingleton(server: *const Server) bool {
    return server.backend != null and server.backend.*.single_nested_output and server.head_count == 1;
}

// The nested surface has no DRM connector. Its sole logical output has a
// stable lifetime in this backend, without assigning a fake mode identity
// or perturbing ordinary wl_output membership. Physical zero IDs still
// fail closed. Backend mode never changes into a physical session.
fn snapOutputIdentity(server: *const Server, head: *const c.struct_output_head) u32 {
    if (head.mode.identity != 0) return head.mode.identity;
    return if (nestedSingleton(server) and head.index == 0) std.math.maxInt(u32) else 0;
}

fn pinnedHead(s: *Surface) ?*c.struct_output_head {
    if (s.manual_snap_output == 0) return null;
    for (s.server.*.heads[0..s.server.*.head_count]) |*head| {
        if (snapOutputIdentity(s.server, head) == s.manual_snap_output) return head;
    }
    return null;
}

fn manualArea(s: *Surface) Box {
    if (pinnedHead(s)) |head| return headArea(s.server, head);
    // A disconnected target may fall back only after an accepted drop.
    // With no live output, keep the connector anchor for reconnection.
    if (s.server.*.head_count != 0) s.manual_snap_output = 0;
    return c.output_area(s, false);
}

fn innerEdge(tile: snap.Tile) u32 {
    return switch (tile) {
        .left => c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT,
        .right => c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT,
        else => 0,
    };
}

fn halfGeometry(s: *Surface) ?c.struct_half_placement {
    if (s.tile < 1 or s.tile > 2 or s.maximized or s.fullscreen or s.automatic_box.width != 0 or s.server.*.head_count == 0) return null;
    const head = pinnedHead(s) orelse if (s.manual_snap_output != 0) return null else &s.server.*.heads[if (s.visual.primary < s.server.*.head_count) s.visual.primary else 0];
    const output = snapOutputIdentity(s.server, head);
    if (output == 0) return null;
    const tile: snap.Tile = @fromBackingInt(@intCast(s.tile - 1));
    const area = headArea(s.server, head);
    const gap = windowGap(s);
    const base = snap.tileRect(Box, area, tile, gap);
    if (!validRestoreSize(base)) return null;
    const old = s.manual_half;
    const rim = band.snapshot(s);
    return .{
        .area = area,
        .base = base,
        .box = if (old.output_id == output and old.tile == s.tile and old.workspace == s.workspace_id and old.gap == gap and std.meta.eql(old.area, area)) old.box else base,
        .gap = gap,
        .rim_depth = band.depth(rim),
        .header = rim.header,
        .output_id = output,
        .tile = s.tile,
        .workspace = s.workspace_id,
    };
}

fn manualTileBox(s: *Surface, tile: snap.Tile) Box {
    if (halfGeometry(s)) |half| {
        if (s.manual_half.output_id != 0) {
            var prior = s.manual_half;
            prior.rim_depth = half.rim_depth;
            prior.header = half.header;
            s.manual_half = if (std.meta.eql(prior, half)) half else .{};
        }
        return half.box;
    }
    s.manual_half = .{};
    return snap.tileRect(Box, manualArea(s), tile, windowGap(s));
}

fn halfEligible(s: *Surface) bool {
    return s.top != null and s.role != null and s.base != null and s.root == s and s.map_id != 0 and s.owner == null and !s.xwayland and
        s.phase != c.INITIAL and !s.drag_restore.pending and !s.drag_restore.held;
}

fn halfClient(box: Box, depth: i32, header: i32) ?Box {
    if (depth < 0 or header < 0 or @as(i64, box.width) <= 2 * @as(i64, depth) or @as(i64, box.height) <= 2 * @as(i64, depth) + header) return null;
    return .{ .x = c.rediwm_node_coordinate(@as(i64, box.x) + depth), .y = c.rediwm_node_coordinate(@as(i64, box.y) + depth + header), .width = box.width - 2 * depth, .height = box.height - 2 * depth - header };
}

fn halfRim(rim: band.Rim, half: c.struct_half_placement) bool {
    return band.depth(rim) == half.rim_depth and rim.header == half.header;
}

fn matchingHalf(entry: Entry, half: c.struct_half_placement) bool {
    const client = halfClient(half.box, half.rim_depth, half.header) orelse return false;
    return entry.state == 0 and entry.tiled_edges == tiledEdges(@fromBackingInt(@intCast(half.tile - 1))) and
        (entry.edges == 0 or entry.edges == innerEdge(@fromBackingInt(@intCast(half.tile - 1)))) and entry.restore_drag == 0 and halfRim(entry.rim, half) and std.meta.eql(entry.box, client);
}

// Initial grab requires actually settled client geometry and no competing
// configure intent. During a grab, desired geometry may lead client pixels.
export fn window_half_target(s: *Surface, result: *c.struct_half_placement, settled: bool) bool {
    if (!halfEligible(s)) return false;
    const half = halfGeometry(s) orelse return false;
    const client = halfClient(half.box, half.rim_depth, half.header) orelse return false;
    if (settled) {
        // Ordinary buffer commits have no configure serial and retain only
        // the applied mode flags. Match placement against actual geometry.
        const ack = s.window.ack;
        if (s.server.*.locker != null or s.blocked or !c.window_visible(s) or ack.state != 0 or
            ack.tiled_edges != tiledEdges(@fromBackingInt(@intCast(half.tile - 1))) or
            !halfRim(ack.rim, half) or (ack.serial != 0 and !matchingHalf(ack, half)) or !std.meta.eql(window_bounds(s), client)) return false;
        if (half.rim_depth != 0) {
            const frame = band.appliedFrame(s) orelse return false;
            if (frame.depth != half.rim_depth or frame.header != half.header or !std.meta.eql(frame.box, half.box)) return false;
        }
        if (s.pending_window.ack.serial != 0 and !matchingHalf(s.pending_window.ack, half)) return false;
        for (queue(s)) |entry| if (!matchingHalf(entry, half)) return false;
    }
    result.* = half;
    return true;
}

// The seat validates both complete intents before publishing either. This
// second check fences cancellation against an independently changed layout.
export fn window_half_resize(s: *Surface, expected: *const c.struct_half_placement, box: Box, active: bool) bool {
    if (!halfEligible(s)) return false;
    const half = halfGeometry(s) orelse return false;
    if (!std.meta.eql(half, expected.*) or !validRestoreSize(box) or half.box.y != box.y or half.box.height != box.height) return false;
    const tile: snap.Tile = @fromBackingInt(@intCast(half.tile - 1));
    if (tile == .left and box.x != half.box.x) return false;
    if (tile == .right and @as(i64, box.x) + box.width != @as(i64, half.box.x) + half.box.width) return false;
    const client = halfClient(box, half.rim_depth, half.header) orelse return false;
    const rim = band.snapshot(s);
    if (!halfRim(rim, half)) return false;
    s.manual_snap_output = half.output_id;
    s.manual_half = half;
    s.manual_half.box = box;
    configure(s, client, innerEdge(tile), if (active) c.XDG_TOPLEVEL_STATE_RESIZING else 0, tiledEdges(tile), 0, rim);
    return true;
}

fn containsOutput(server: *const Server, x: f64, y: f64) bool {
    return c.output_contains(server, x, y);
}

fn freePlacement(entry: Entry) bool {
    return entry.state == 0 and entry.tiled_edges == 0 and entry.edges == 0 and (entry.box.width == 0 or entry.restore_drag != 0);
}

fn edgeEligible(s: *Surface) bool {
    const server = s.server;
    const host = server.*.desktop_input;
    const enabled = if (host == null) nestedSingleton(server) else if (host.*.snap_to_edges) |snap_enabled|
        snap_enabled(host.*.context)
    else
        false;
    if (server.*.locker != null or (server.*.automatic_layout and !layouts.snapsIntoStrip(s)) or !enabled or !isWindow(s) or s.owner != null or s.root != s or
        s.base == null or s.map_id == 0 or (!isX11(s) and s.phase == c.INITIAL) or s.minimized or s.maximized or s.fullscreen or s.tile != 0 or
        s.automatic_box.width != 0 or s.drag_restore.pending or s.restore.width != 0 or s.blocked or !c.window_visible(s)) return false;
    // Applied resize edges describe the completed anchor, not a live grab.
    if (s.window.ack.state != 0 or s.window.ack.tiled_edges != 0) return false;
    if (s.pending_window.ack.serial != 0 and !freePlacement(s.pending_window.ack)) return false;
    for (queue(s)) |entry| if (!freePlacement(entry)) return false;
    return true;
}

// This function has no scene or window state side effects. Both hover and
// release use the same live head, usable area, config and constraints.
export fn window_edge_target(s: *Surface, x: f64, y: f64, result: *c.struct_edge_snap) bool {
    return edgeTarget(s, x, y, null, result);
}
fn edgeTarget(s: *Surface, x: f64, y: f64, held: ?seam.Holding, result: *c.struct_edge_snap) bool {
    result.* = .{};
    if (!edgeEligible(s)) return false;
    const server = s.server;
    for (server.*.heads[0..server.*.head_count], 0..) |*head, index| {
        if (!c.rediwm_snap_contains(head.box, x, y)) continue;
        const output_id = snapOutputIdentity(server, head);
        if (output_id == 0) return false;
        const area = headArea(server, head);
        const open = snap.openEdgesAt(head.box, x, y, server, containsOutput);
        const target = if (held) |lease| blk: {
            if (lease.output.id != output_id) return false;
            break :blk lease.target;
        } else snap.targetAt(x, y, head.box, area, open) orelse return false;
        if (server.*.automatic_layout) {
            // Beside or into a column of the strip, not a part of the screen.
            const tile = if (target == .tile) target.tile else return false;
            const landing = layouts.stripSnapBox(s, index, tile) orelse return false;
            result.* = .{ .output_id = output_id, .kind = @intCast(c.EDGE_SNAP_STRIP + @as(c_int, @backingInt(tile))), .box = landing };
            return true;
        }
        const outer = snap.targetRect(Box, area, target, windowGap(s));
        const box = band.inset(s, outer);
        if (!validRestoreSize(box)) return false;
        const limits = s.window.limits;
        if (box.width < limits.min_width or box.height < limits.min_height or
            (limits.max_width != 0 and box.width > limits.max_width) or
            (limits.max_height != 0 and box.height > limits.max_height)) return false;
        result.* = .{ .output_id = output_id, .box = outer, .kind = switch (target) {
            .maximize => 1,
            .tile => |tile| @as(u32, @backingInt(tile)) + 2,
        } };
        return true;
    }
    return false;
}

fn seamOutput(server: *const Server, x: f64, y: f64) ?seam.Output {
    for (server.*.heads[0..server.*.head_count]) |*head| {
        if (!c.rediwm_snap_contains(head.box, x, y)) continue;
        const id = snapOutputIdentity(server, head);
        if (id == 0) return null;
        return .{ .id = id, .revision = server.capture_layout_revision, .box = seam_wire.boxToModel(head.box), .usable = seam_wire.boxToModel(headArea(server, head)) };
    }
    return null;
}

// Called only for an interactive window move. No pointer warp, accumulator,
// timer, or input event is created. An impossible snap never holds the move.
export fn window_move_seam(s: *Surface, raw: *c.struct_move_seam_state, x: f64, y: f64, effective_x: *f64, effective_y: *f64) void {
    effective_x.* = x;
    effective_y.* = y;
    const point: seam.Point = .{ .x = x, .y = y };
    if (s.server.*.head_count < 2) {
        raw.* = seam_wire.toWire(.{ .previous = point });
        return;
    }
    var state = seam_wire.fromWire(raw);
    if (state.update(point, s.server, seamOutput)) |held| {
        var target: c.struct_edge_snap = .{};
        if (edgeTarget(s, held.point.x, held.point.y, held, &target)) {
            effective_x.* = held.point.x;
            effective_y.* = held.point.y;
        } else state.lease = null;
    }
    raw.* = seam_wire.toWire(state);
}

// Preview and release both validate the same lease against live output
// geometry. A stale lease cannot turn into a different snap at release.
export fn window_edge_target_move(s: *Surface, x: f64, y: f64, raw: *const c.struct_move_seam_state, result: *c.struct_edge_snap) bool {
    result.* = .{};
    if (raw.side == 0) return window_edge_target(s, x, y, result);
    const lease = seam_wire.fromWire(raw).lease orelse return false;
    const held = seam.resolve(lease, .{ .x = x, .y = y }, s.server, seamOutput) orelse return false;
    return edgeTarget(s, held.point.x, held.point.y, held, result);
}

export fn window_edge_drop_move(s: *Surface, x: f64, y: f64, raw: *const c.struct_move_seam_state, expected: *const c.struct_edge_snap, origin: [*c]const Box) bool {
    var target: c.struct_edge_snap = .{};
    if (!window_edge_target_move(s, x, y, raw, &target) or !std.meta.eql(target, expected.*)) return false;
    return applyEdgeDrop(s, target, origin);
}

export fn window_edge_drop(s: *Surface, x: f64, y: f64, expected: *const c.struct_edge_snap, origin: [*c]const Box) bool {
    var target: c.struct_edge_snap = .{};
    if (!window_edge_target(s, x, y, &target) or !std.meta.eql(target, expected.*)) return false;
    return applyEdgeDrop(s, target, origin);
}

fn applyEdgeDrop(s: *Surface, target: c.struct_edge_snap, origin: [*c]const Box) bool {
    // Classic and Alex's nested route preserve the floating box from the
    // beginning of an ordinary move. A restored fixed window instead uses
    // its current acknowledged floating box. Reject a size mutation during
    // an ordinary move. The window stays where it is until configure commits.
    const before = window_bounds(s);
    if (!validRestoreSize(before)) return false;
    const saved = if (origin != null) origin.* else before;
    if (!validRestoreSize(saved) or saved.width != before.width or saved.height != before.height) return false;
    if (target.kind >= c.EDGE_SNAP_STRIP) {
        for (s.server.*.heads[0..s.server.*.head_count], 0..) |*head, index| {
            if (snapOutputIdentity(s.server, head) == target.output_id) return layouts.stripSnap(s, index, @fromBackingInt(@intCast(target.kind - c.EDGE_SNAP_STRIP)), saved);
        }
        return false;
    }
    s.manual_snap_output = target.output_id;
    if (isX11(s)) {
        c.xwm_set_floating(s, saved);
        return c.xwm_apply_snap(s, if (target.kind == 1) 0 else target.kind - 1, target.kind == 1);
    }
    s.restore = saved;
    s.manual_half = .{};
    s.maximized = target.kind == 1;
    s.maximize_tile = 0;
    s.tile = if (s.maximized) 0 else target.kind - 1;
    configure(s, band.inset(s, target.box), 0, if (s.maximized) c.XDG_TOPLEVEL_STATE_MAXIMIZED else 0, if (s.tile != 0) tiledEdges(@fromBackingInt(@intCast(s.tile - 1))) else 0, 0, band.snapshot(s));
    return true;
}

pub fn magneticTarget(s: *Surface, held: c.struct_half_placement) ?c.struct_half_placement {
    const server: *Server = s.server;
    if (!halfEligible(s) or !edgeEligible(s) or server.automatic_layout or s.workspace_id != held.workspace or
        s.tab_group != null or s.constraint != null or c.window_modal(s) != s or s.visual.primary >= server.head_count or
        snapOutputIdentity(server, &server.heads[s.visual.primary]) != held.output_id) return null;
    const frame = band.appliedFrame(s) orelse return null;
    const rim = band.snapshot(s);
    var half = held;
    half.tile = 3 - held.tile;
    half.base = snap.tileRect(Box, held.area, if (held.tile == 1) .right else .left, held.gap);
    half.box = @import("magnetic_dock.zig").vacancy(held.tile == 1, held.base, held.box, half.base) orelse return null;
    half.rim_depth = band.depth(rim);
    half.header = rim.header;
    if (frame.depth != half.rim_depth or frame.header != half.header or !validRestoreSize(half.box)) return null;
    const client = halfClient(half.box, half.rim_depth, half.header) orelse return null;
    const limits = s.window.limits;
    if (client.width < limits.min_width or client.height < limits.min_height or
        (limits.max_width > 0 and client.width > limits.max_width) or (limits.max_height > 0 and client.height > limits.max_height)) return null;
    return half;
}

pub fn dockMagnetic(s: *Surface, half: c.struct_half_placement) bool {
    const serial = s.debug_configure_serial;
    if (!applyEdgeDrop(s, .{ .box = half.box, .kind = half.tile + 1, .output_id = half.output_id }, null)) return false;
    if (serial == s.debug_configure_serial) {
        s.tile = 0;
        s.manual_snap_output = 0;
        s.restore = .{};
        return false;
    }
    s.manual_half = half;
    return true;
}

fn tiledEdges(tile: snap.Tile) u32 {
    const l = c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT;
    const r = c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT;
    const t = c.XDG_TOPLEVEL_RESIZE_EDGE_TOP;
    const b = c.XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM;
    return switch (tile) {
        .left => l | t | b,
        .right => r | t | b,
        .top_left => l | t,
        .top_right => r | t,
        .bottom_left => l | b,
        .bottom_right => r | b,
    };
}

fn validRestoreSize(box: Box) bool {
    return box.width > 0 and box.height > 0 and box.width <= c.MAX_SIDE and box.height <= c.MAX_SIDE;
}

// Only a committed manual XDG placement has a known floating restore box.
// Fullscreen, automatic tiling, transients and in-flight mode changes
// retain their previous policy.
export fn window_drag_restore_can(s: *Surface) bool {
    if (isX11(s) and (s.maximized or s.tile != 0) and !c.xwm_floating(s, &s.restore)) return false;
    if (s.server.*.locker != null or s.server.*.head_count == 0 or !isWindow(s) or
        s.root == null or s.map_id == 0 or (!isX11(s) and s.phase == c.INITIAL) or s.minimized or s.owner != null or s.fullscreen or
        s.automatic_box.width != 0 or s.drag_restore.pending or s.drag_restore.held or !validRestoreSize(s.restore))
        return false;
    const ack = s.window.ack;
    const pending = s.pending_window.ack;
    if (pending.serial != 0 and !sameFixedPlacement(pending, ack)) return false;
    for (queue(s)) |entry| if (!sameFixedPlacement(entry, ack)) return false;
    if (s.maximized) return ack.state == c.XDG_TOPLEVEL_STATE_MAXIMIZED and ack.tiled_edges == 0;
    if (s.tile == 0 or ack.state != 0) return false;
    return ack.tiled_edges == tiledEdges(@fromBackingInt(@intCast(s.tile - 1)));
}

fn sameFixedPlacement(entry: Entry, applied: Entry) bool {
    return entry.state == applied.state and entry.tiled_edges == applied.tiled_edges and (entry.edges == 0 or entry.edges == applied.edges) and entry.restore_drag == 0;
}

fn float(value: i32) f64 {
    return @floatFromInt(value);
}

fn restoreDragBox(s: *Surface, size: Box) Box {
    const drag = &s.drag_restore;
    var px = drag.pointer_x;
    var py = drag.pointer_y;
    c.output_clamp(s.server, &px, &py);
    const anchor_x = @min(drag.fraction_x * float(@max(1, size.width)), float(@max(0, size.width - 1)));
    const anchor_y = @min(drag.offset_y, float(@max(0, size.height - 1)));
    var box = size;
    box.x = c.rediwm_node_coordinate(@intFromFloat(@round(px - anchor_x)));
    box.y = c.rediwm_node_coordinate(@intFromFloat(@round(py - anchor_y)));
    return box;
}

fn dragPosition(s: *Surface, box: Box) void {
    if (isX11(s)) return ipcPosition(s, box.x, box.y);
    c.rediwm_node_set_position(&s.tree.*.node, c.rediwm_node_coordinate(@as(i64, box.x) - s.window.geometry.x), c.rediwm_node_coordinate(@as(i64, box.y) - s.window.geometry.y));
}

export fn window_drag_restore_start(s: *Surface, press_x: f64, press_y: f64, x: f64, y: f64) bool {
    if (!window_drag_restore_can(s)) return false;
    const initial = window_bounds(s);
    if (!validRestoreSize(initial)) return false;
    const generation = s.drag_restore.generation +% 1;
    const head = pinnedHead(s) orelse &s.server.*.heads[if (s.visual.primary < s.server.*.head_count) s.visual.primary else 0];
    s.drag_restore = .{
        .generation = if (generation == 0) 1 else generation,
        .pending = true,
        .held = true,
        .maximized = s.maximized,
        .tile = s.tile,
        .automatic_override = s.automatic_override,
        .automatic_floating = s.automatic_floating,
        .output_id = snapOutputIdentity(s.server, head),
        .original_snap_output = s.manual_snap_output,
        .original_restore = s.restore,
        .initial = initial,
        .fraction_x = std.math.clamp((press_x - float(initial.x)) / float(initial.width), 0, 1),
        .offset_y = std.math.clamp(press_y - float(initial.y), 0, float(initial.height - 1)),
        .pointer_x = x,
        .pointer_y = y,
    };
    s.maximized = false;
    s.tile = 0;
    s.manual_snap_output = 0;
    if (s.server.*.automatic_layout) {
        s.automatic_override = true;
        s.automatic_floating = true;
    }
    s.restore = restoreDragBox(s, s.restore);
    if (isX11(s)) {
        c.xwm_set_floating(s, s.restore);
        s.maximize_tile = 0;
        return c.xwm_apply_snap(s, 0, false);
    }
    window_configure(s);
    // The old maximized/tiled buffer stays put until the client commits
    // the floating configure; do not move or scale it asynchronously.
    return true;
}

export fn window_drag_restore_update(s: *Surface, x: f64, y: f64) void {
    const drag = &s.drag_restore;
    if (!drag.held) return;
    if (s.server.*.locker != null) return window_drag_restore_end(s, true);
    if (s.owner != null or s.minimized or s.maximized or s.fullscreen or s.tile != 0 or s.automatic_box.width != 0) {
        interruptRestoreDrag(s);
        return;
    }
    drag.pointer_x = x;
    drag.pointer_y = y;
    if (drag.pending) return;
    dragPosition(s, restoreDragBox(s, window_bounds(s)));
    @import("native_repaint_origin.zig").emit(s.server, .seat_grab_move_to);
}

fn interruptRestoreDrag(s: *Surface) void {
    if (s.drag_restore.pending) s.restore = s.drag_restore.original_restore;
    s.drag_restore.pending = false;
    s.drag_restore.held = false;
}

fn cancelledBox(s: *Surface) Box {
    // Cancel back to the original output if it still exists. If it was
    // removed, use the current output rather than restoring to a dead head.
    const server = s.server;
    if (server.*.head_count == 0) return s.drag_restore.initial;
    var area = c.output_area(s, false);
    for (server.*.heads[0..server.*.head_count]) |*head| {
        if (snapOutputIdentity(server, head) != s.drag_restore.output_id) continue;
        area = if (head.usable.width > 0) head.usable else if (head.index == 0 and server.*.work_area.width > 0) server.*.work_area else head.box;
        break;
    }
    if (area.width <= 0 or area.height <= 0) return s.drag_restore.initial;
    if (s.maximized) return band.inset(s, area);
    if (s.manual_half.output_id != 0) if (halfGeometry(s)) |half| {
        if (half.output_id == s.drag_restore.output_id) return band.inset(s, half.box);
    };
    return band.inset(s, snap.tileRect(Box, area, @fromBackingInt(@intCast(s.tile - 1)), windowGap(s)));
}

export fn window_drag_restore_end(s: *Surface, cancel: bool) void {
    const drag = &s.drag_restore;
    if (!drag.held) return;
    if (s.owner != null) return interruptRestoreDrag(s);
    drag.held = false;
    if (!cancel) return; // A delayed acknowledge uses the last pointer sample.
    drag.pending = false;
    s.restore = drag.original_restore;
    s.manual_snap_output = drag.original_snap_output;
    s.maximized = drag.maximized;
    s.tile = drag.tile;
    s.automatic_override = drag.automatic_override;
    s.automatic_floating = drag.automatic_floating;
    if (isX11(s)) {
        c.xwm_set_floating(s, s.restore);
        s.restore = .{};
        _ = c.xwm_apply_snap(s, if (drag.maximized) 0 else drag.tile, drag.maximized);
        return;
    }
    const tiled_edges = if (s.tile != 0) tiledEdges(@fromBackingInt(@intCast(s.tile - 1))) else 0;
    configure(s, cancelledBox(s), 0, if (s.maximized) c.XDG_TOPLEVEL_STATE_MAXIMIZED else 0, tiled_edges, 0, band.snapshot(s));
}

fn rememberFloating(s: *Surface) void {
    if (!s.maximized and !s.fullscreen and s.tile == 0 and s.automatic_box.width == 0 and s.restore.width == 0 and (s.root != null or (s.map_id != 0 and s.tree != null))) s.restore = window_bounds(s);
}

// Split policy owns the requested rectangle, not the applied surface geometry.
// Preserve the first untiled geometry and use the normal configure/ack queue.
export fn window_auto_place(s: *Surface, requested: Box, requested_edges: u32) bool {
    const x11 = xwayland and s.xwindow != null and !s.x_unmanaged;
    if ((!x11 and s.top == null) or s.tree == null or s.map_id == 0 or s.tile != 0) return false;
    const box: Box = if (requested.width > 0 and requested.height > 0) requested else .{};
    const edges = if (box.width != 0) requested_edges else 0;
    if (std.meta.eql(s.automatic_box, box) and s.automatic_edges == edges) return false;
    if (box.width != 0 and !x11) {
        interruptRestoreDrag(s);
        rememberFloating(s);
    }
    s.automatic_box = box;
    s.automatic_edges = edges;
    // X11's mode model retains the placement while a cover owns geometry.
    if (x11) {
        window_configure(s);
        return true;
    }
    // A cover still owns its configure; its eventual exit reads this intent.
    if (!s.maximized and !s.fullscreen and s.phase != c.INITIAL) window_configure(s);
    return true;
}

export fn window_tile_step(target: ?*Surface, action: c_int) bool {
    const s = target orelse return false;
    const x11 = xwayland and s.xwindow != null and !s.x_unmanaged;
    if ((!x11 and s.top == null) or s.root == null or s.minimized or s.server.*.locker != null or s.fullscreen) return false;
    const direction: snap.Direction = switch (action) {
        c.SHORTCUT_TILE_LEFT => .left,
        c.SHORTCUT_TILE_RIGHT => .right,
        c.SHORTCUT_TILE_UP => .up,
        c.SHORTCUT_TILE_DOWN => .down,
        else => return false,
    };
    const area = c.output_area(s, false);
    if (area.width < 2 or area.height < 2) return false;
    const old: snap.Layout = if (s.maximized) .maximized else if (s.tile != 0) .{ .tiled = @fromBackingInt(@intCast(s.tile - 1)) } else .floating;
    const next = snap.step(old, direction);
    if (old.eql(next)) return true;
    if (x11) return c.xwm_apply_snap(s, if (next == .tiled) @as(u32, @backingInt(next.tiled)) + 1 else 0, next == .maximized);
    applyLayout(s, next);
    return true;
}

/// Same actual constraints for the visible control band and Start's preview
/// band. No preview-specific placement math or configure path.
pub fn bandTileCommand(s: *Surface, tile: snap.Tile) layouts.BandTile {
    if (s.owner != null or s.fullscreen or s.minimized or !isWindow(s) or s.root == null or s.server.*.locker != null) return .unavailable;
    const command = layouts.bandTile(s, tile);
    if (command != .manual) return command;
    const restore = s.tile == @as(u32, @backingInt(tile)) + 1 and !s.maximized;
    const box = band.inset(s, snap.tileRect(Box, manualArea(s), tile, windowGap(s)));
    const limits = s.window.limits;
    return if (restore or (validRestoreSize(box) and box.width >= limits.min_width and box.height >= limits.min_height and
        (limits.max_width == 0 or box.width <= limits.max_width) and (limits.max_height == 0 or box.height <= limits.max_height)))
        .manual
    else
        .unavailable;
}

pub fn bandTileAvailable(s: *Surface, tile: snap.Tile) bool {
    return bandTileCommand(s, tile) != .unavailable;
}

pub fn bandTile(s: *Surface, tile: snap.Tile, expected: layouts.BandTile) bool {
    if (!std.meta.eql(expected, bandTileCommand(s, tile))) return false;
    switch (expected) {
        .unavailable => return false,
        .strip => |command| return layouts.runBandStrip(s, command),
        .manual => {
            var change = layouts.Control.start(s);
            defer change.end();
            // Taking the snapshot can reflow the desktop.
            if (bandTileCommand(s, tile) != .manual) return false;
            applyBandManual(s, tile);
            return true;
        },
    }
}

fn applyBandManual(s: *Surface, tile: snap.Tile) void {
    const restore = s.tile == @as(u32, @backingInt(tile)) + 1 and !s.maximized;
    applyLayout(s, if (restore) .floating else .{ .tiled = tile });
}

/// Out of a strip, to where it last floated.
pub fn floatFromStrip(s: *Surface) void {
    applyLayout(s, .floating);
}

fn applyLayout(s: *Surface, next: snap.Layout) void {
    interruptRestoreDrag(s);
    if (isX11(s)) {
        const back: u32 = if (next == .floating and s.maximized) s.maximize_tile else 0;
        if (next == .floating and back == 0) s.manual_snap_output = 0;
        s.strip_return = .{};
        _ = c.xwm_apply_snap(s, if (next == .tiled) @as(u32, @backingInt(next.tiled)) + 1 else back, next == .maximized);
        return;
    }
    rememberFloating(s);
    s.automatic_box = .{};
    s.automatic_edges = 0;
    s.automatic_output = 0;
    s.strip_return = .{};
    s.automatic_override = s.server.*.automatic_layout;
    s.automatic_floating = s.automatic_override;
    // A maximized window goes back to the tile it came from, as in Classic.
    const back: u32 = if (next == .floating and s.maximized) s.maximize_tile else 0;
    s.maximize_tile = if (next == .maximized) s.tile else 0;
    s.maximized = next == .maximized;
    if (back != 0) {
        s.tile = back;
        s.manual_half = .{};
        window_configure(s);
        return;
    }
    if (next == .floating) s.manual_snap_output = 0;
    s.manual_half = .{};
    s.tile = if (next == .tiled) @as(u32, @backingInt(next.tiled)) + 1 else 0;
    window_configure(s);
}

/// For undo and saved layouts: the window becomes a floating one in `box`.
pub fn restoreFloating(s: *Surface, box: Box) void {
    if (!isWindow(s)) return;
    interruptRestoreDrag(s);
    if (isX11(s)) {
        s.strip_return = .{};
        s.manual_snap_output = 0;
        if (floats(s)) return c.xwm_resize(s, box, 0);
        c.xwm_set_floating(s, box);
        _ = c.xwm_apply_snap(s, 0, false);
        return;
    }
    const free = s.tile == 0 and s.automatic_box.width == 0 and !s.maximized and !s.fullscreen;
    const at = window_bounds(s);
    s.tile = 0;
    s.manual_half = .{};
    s.manual_snap_output = 0;
    s.automatic_box = .{};
    s.automatic_edges = 0;
    s.automatic_output = 0;
    s.strip_return = .{};
    s.restore = box;
    // Only the place changes: the client has nothing to answer.
    if (free and s.serials.size == 0 and at.width == box.width and at.height == box.height) return ipcPosition(s, box.x, box.y);
    window_configure(s);
}

/// As `restoreFloating`, snapped to `tile` on the display `output`. `floating`
/// is where it goes when it leaves the tile, if known.
pub fn restoreTile(s: *Surface, tile: snap.Tile, floating: Box, output: u64) void {
    if (!isWindow(s)) return;
    if (validRestoreSize(floating)) {
        if (isX11(s)) c.xwm_set_floating(s, floating) else s.restore = floating;
    }
    s.manual_snap_output = output;
    applyLayout(s, .{ .tiled = tile });
}

/// Moves a window placed by a strip so that its geometry begins at `x`, `y`,
/// with the answers still under way. Its floating place is not touched.
pub fn stripMove(s: *Surface, x: i32, y: i32) struct { x: i64, y: i64 } {
    for (queue(s)) |*entry| ipcAnchor(entry, x, y);
    ipcAnchor(&s.pending_window.ack, x, y);
    const at = window_bounds(s);
    const dx = @as(i64, x) - at.x;
    const dy = @as(i64, y) - at.y;
    if (dx != 0 or dy != 0) shift(s, dx, dy);
    return .{ .x = dx, .y = dy };
}

/// Whether an answer still under way changes the size to another than this, by
/// more than a pixel of rounding.
pub fn resizing(s: *Surface, width: i32, height: i32) bool {
    for (queue(s)) |entry| if (otherSize(entry, width, height)) return true;
    return otherSize(s.pending_window.ack, width, height);
}

fn otherSize(entry: Entry, width: i32, height: i32) bool {
    return entry.serial != 0 and entry.box.width != 0 and (@abs(entry.box.width - width) > 1 or @abs(entry.box.height - height) > 1);
}

/// Maximizes or covers the display, or stops doing so.
pub fn restoreMode(s: *Surface, maximized: bool, full: bool) void {
    if (isX11(s)) {
        if (s.fullscreen != full) _ = c.xwm_toggle_mode(s, true);
        if (s.maximized != maximized) _ = c.xwm_toggle_mode(s, false);
        return;
    }
    if (s.top == null) return;
    if (s.fullscreen != full) {
        if (!full) s.fullscreen_head = null;
        mode(s, true, full);
    }
    if (s.maximized != maximized) mode(s, false, maximized);
}

/// Leaves a snapped place for the split layout, which sends the new size.
pub fn restoreAutomatic(s: *Surface, floating: Box) void {
    if (!isWindow(s)) return;
    s.strip_return = .{};
    if (s.automatic_box.width != 0) return;
    if (isX11(s)) {
        // The placement of the next pass takes over from the tile.
        s.tile = 0;
        s.manual_snap_output = 0;
        if (validRestoreSize(floating)) c.xwm_set_floating(s, floating);
        return;
    }
    interruptRestoreDrag(s);
    s.tile = 0;
    s.manual_half = .{};
    s.manual_snap_output = 0;
    if (validRestoreSize(floating)) s.restore = floating;
}

fn mode(s: *Surface, full: bool, enabled: bool) void {
    if ((if (full) s.fullscreen else s.maximized) != enabled) interruptRestoreDrag(s);
    // Capture floating bounds once across bursts of mode requests.
    if (enabled) rememberFloating(s);
    if (full) {
        s.fullscreen = enabled;
    } else {
        if (enabled and !s.maximized) s.maximize_tile = s.tile;
        const back: u32 = if (!enabled and s.maximized) s.maximize_tile else 0;
        s.maximized = enabled;
        if (enabled) {
            s.tile = 0;
            s.manual_half = .{};
        } else {
            if (back != 0) s.tile = back;
            s.maximize_tile = 0;
        }
        if (!enabled and s.tile == 0) s.manual_snap_output = 0;
    }
    if (s.phase != c.INITIAL) window_configure(s);
}
/// Gives `s` the place `from` has: workspace, mode and tile with the floating
/// bounds they return to, or otherwise its position and size.
export fn window_take_place(s: *Surface, from: *Surface) void {
    if (s.map_id == 0 or s.tree == null or s.top == null) return;
    interruptRestoreDrag(s);
    const bounds = window_bounds(from);
    const free = !from.maximized and !from.fullscreen and from.tile == 0 and from.automatic_box.width == 0;
    const settled = free and !s.maximized and !s.fullscreen and s.tile == 0 and s.automatic_box.width == 0 and s.restore.width == 0;
    s.workspace_id = from.workspace_id;
    s.maximized = from.maximized;
    s.maximize_tile = from.maximize_tile;
    s.fullscreen = from.fullscreen;
    s.fullscreen_head = from.fullscreen_head;
    s.tile = from.tile;
    s.manual_snap_output = from.manual_snap_output;
    s.manual_half = from.manual_half;
    s.automatic_box = from.automatic_box;
    s.automatic_edges = from.automatic_edges;
    s.automatic_output = from.automatic_output;
    // As in Classic, a new front does not take back the old one's snap.
    s.strip_return = .{};
    from.strip_return = .{};
    s.automatic_floating = from.automatic_floating;
    s.automatic_override = from.automatic_override;
    window_put(s, bounds.x, bounds.y);
    const size = window_bounds(s);
    s.restore = if (!free) from.restore else if (settled and size.width == bounds.width and size.height == bounds.height) .{} else bounds;
    if (s.phase != c.INITIAL and (!free or s.restore.width != 0)) window_configure(s);
}

/// Moves the window's geometry, and every answer still under way, to `x`, `y`.
export fn window_put(s: *Surface, x: i32, y: i32) void {
    ipcPosition(s, x, y);
}

// The native shell uses the same requested-mode and configure queue as
// client xdg requests. A second shortcut may precede the first client ack.
export fn window_toggle_mode(target: ?*Surface, full: bool) bool {
    const s = target orelse return false;
    if (s.root == null or s.minimized or s.server.*.locker != null) return false;
    if (xwayland and s.xwindow != null) return c.xwm_toggle_mode(s, full);
    if (s.top == null) return false;
    if (full) {
        if (s.fullscreen) s.fullscreen_head = null;
        mode(s, true, !s.fullscreen);
    } else {
        // While fullscreen the pending maximize intent may still be selected
        // for the later exit, exactly as a client maximize request.
        mode(s, false, !s.maximized);
    }
    return true;
}
export fn window_set_mode(target: ?*Surface, full: bool, enabled: bool, head: ?*c.struct_output_head) bool {
    const s = target orelse return false;
    if (s.root == null or s.minimized or s.server.*.locker != null) return false;
    // X11 clients choose their display by position.
    if (full and enabled and head != null and s.top != null and s.phase != c.INITIAL) {
        s.fullscreen_head = head;
        mode(s, true, true);
        return true;
    }
    return (if (full) s.fullscreen else s.maximized) == enabled or window_toggle_mode(s, full);
}
fn maximize(_: Client, r: R) callconv(.c) void {
    mode(surface(r), false, true);
}
fn unmaximize(_: Client, r: R) callconv(.c) void {
    mode(surface(r), false, false);
}
fn fullscreen(_: Client, r: R, output: R) callconv(.c) void {
    const s = surface(r);
    s.fullscreen_head = if (output != null) wl.owner(c.struct_output_head, output) else null;
    mode(s, true, true);
}
fn unfullscreen(_: Client, r: R) callconv(.c) void {
    const s = surface(r);
    s.fullscreen_head = null;
    mode(s, true, false);
}
fn menu(client: Client, r: R, seat: R, serial: u32, x: i32, y: i32) callconv(.c) void {
    const s = surface(r);
    if (s.server.*.show_window_menu) |show| show(s, client, seat, serial, x, y);
}
export const window_requests = c.struct_xdg_toplevel_interface{ .destroy = destroy, .set_parent = c.window_parent, .set_title = title, .set_app_id = appId, .show_window_menu = menu, .move = move, .resize = resize, .set_max_size = maximum, .set_min_size = minimum, .set_maximized = maximize, .unset_maximized = unmaximize, .set_fullscreen = fullscreen, .unset_fullscreen = unfullscreen, .set_minimized = minimize };
