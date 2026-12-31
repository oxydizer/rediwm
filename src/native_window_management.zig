//! Native floating XDG mapping state. Only map IDs survive a dispatch.
//! Paired clients keep separate surfaces and taskbar entries. The hidden
//! root is minimized, so the ordinary scene, input and popup rules apply.
const std = @import("std");
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const workspace = @import("native_workspace.zig");
const rules = @import("native_window_rules.zig");
const Surface = c.struct_surface;
const Server = c.struct_server;
const Box = c.struct_rediwm_snap;

pub fn position(surface: *Surface, box: Box) void {
    const geometry = surface.window.geometry;
    c.rediwm_node_set_position(
        &surface.tree.*.node,
        c.rediwm_node_coordinate(@as(i64, box.x) - geometry.x),
        c.rediwm_node_coordinate(@as(i64, box.y) - geometry.y),
    );
}

pub fn find(server: *Server, id: u64) ?*Surface {
    if (id == 0) return null;
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| {
        if (surface.map_id == id) return surface;
    }
    return null;
}

fn floating(surface: *Surface) bool {
    return surface.top != null and !surface.xwayland and surface.owner == null and !surface.modal and
        !surface.maximized and !surface.fullscreen and surface.tile == 0 and surface.automatic_box.width == 0;
}

pub fn independent(surface: *Surface) bool {
    if (!floating(surface)) return false;
    var surfaces = wl.Surfaces.init(&surface.server.*.surfaces);
    while (surfaces.next()) |child| {
        if (child.owner == surface or child.popup.parent == surface) return false;
    }
    return true;
}

fn compatible(front: *Surface, back: *Surface) bool {
    const server = front.server;
    if (server.*.automatic_layout or server.*.canvas_requested or server.*.head_count != 1 or
        workspace.slot(front) != workspace.slot(back) or !independent(front) or !independent(back) or
        rules.alwaysOnTop(front) != rules.alwaysOnTop(back)) return false;
    const target = c.window_bounds(front);
    const member = c.window_bounds(back);
    return target.width == member.width and target.height == member.height;
}

pub fn join(target: *Surface, member: *Surface, index: ?u64) !void {
    if (member == target) return error.NotJoinable;
    const server = target.server;
    if (target.tab_peer != 0 and target.tab_peer != member.map_id) return error.TabGroupFull;
    if (member.tab_peer != 0 and member.tab_peer != target.map_id) return error.NotJoinable;
    if (!compatible(target, member) or !workspace.visible(target)) return error.NotJoinable;
    if (member.tab_peer == 0) {
        if (!c.window_visible(target) or !c.window_visible(member)) return error.NotJoinable;
        server.*.window_undo = .{};
        member.tab_peer = target.map_id;
        target.tab_peer = member.map_id;
        position(member, c.window_bounds(target));
        member.minimized = true;
        member.tab_hidden = true;
        c.rediwm_node_place_below(&member.tree.*.node, &target.tree.*.node);
    }
    member.tab_second = (index orelse 1) != 0;
    target.tab_second = !member.tab_second;
    c.window_refresh(server);
    if (member.tab_hidden and server.*.focused_window == member.map_id) {
        _ = c.seat_focus_window_id(server.*.seat, target.map_id);
    } else c.repaint(server);
}

// Called for taskbar, switcher and IPC activation alike, before the seat
// refreshes visibility, raises the target and transfers keyboard focus.
pub fn activate(surface: *Surface) void {
    if (!surface.tab_hidden) return;
    const old = find(surface.server, surface.tab_peer) orelse return;
    old.tab_hidden = true;
    old.minimized = true;
    surface.tab_hidden = false;
}

fn clear(surface: *Surface) void {
    if (surface.tab_hidden) surface.minimized = false;
    surface.tab_peer = 0;
    surface.tab_hidden = false;
    surface.tab_second = false;
}

pub fn detach(surface: *Surface) void {
    if (find(surface.server, surface.tab_peer)) |other| clear(other);
    clear(surface);
    c.window_refresh(surface.server);
}

pub fn unmap(surface: *Surface) void {
    const server = surface.server;
    surface.window_zoom = 0;
    if (server.*.window_undo.id == surface.map_id) server.*.window_undo = .{};
    if (surface.tab_peer == 0) return;
    if (find(server, surface.tab_peer)) |other| {
        if (other.tab_hidden) {
            other.minimized = surface.minimized;
            other.tab_hidden = false;
            const visible = c.window_visible(other);
            c.rediwm_node_set_enabled(&other.tree.*.node, visible);
            if (visible and server.*.focused_window == surface.map_id and server.*.locker == null) {
                c.window_raise(other);
                server.*.pending_focus = other.map_id;
            }
        }
        clear(other);
    }
    clear(surface);
}

pub fn record(surface: *Surface, before: Box, after: Box) void {
    if (std.meta.eql(before, after)) return;
    const server = surface.server;
    server.*.window_undo = .{};
    if (server.*.automatic_layout or surface.tab_peer != 0 or surface.window_zoom != 0 or !independent(surface)) return;
    server.*.window_undo = .{
        .id = surface.map_id,
        .epoch = server.*.capture_epoch,
        .layout = server.*.capture_layout_revision,
        .workspace_id = workspace.slot(surface),
        .canvas = server.*.canvas_requested,
        .before = before,
        .after = after,
    };
}

pub fn current(server: *Server, surface: *Surface) bool {
    const saved = server.window_undo;
    return saved.id == surface.map_id and saved.epoch == server.capture_epoch and
        saved.layout == server.capture_layout_revision and saved.canvas == server.canvas_requested and
        saved.workspace_id == workspace.slot(surface) and workspace.visible(surface) and
        !server.automatic_layout and surface.tab_peer == 0 and surface.window_zoom == 0 and floating(surface);
}

pub fn geometrySettled(scene: *const c.struct_server, s: *c.struct_surface) bool {
    // The standalone headless scene has only an opaque seat declaration.
    if (@hasDecl(c, "seat_focus_window_id") and scene.seat != null and scene.seat.*.grab.target == s) return false;
    if (s.drag_restore.pending or s.drag_restore.held or c.tree_geometry_pending(s)) return false;
    if (s.xwayland) {
        if (@hasDecl(c, "xwm_geometry_settled")) return c.xwm_geometry_settled(s);
        return false;
    }
    if (s.top == null or s.serials.size != 0 or s.pending_window.ack.serial != 0) return false;
    return s.debug_configure_serial != 0 and s.debug_applied_ack_serial == s.debug_configure_serial;
}

// Use the scene's existing walk before collecting views. Client resizes,
// transients and layout transitions retire pairs before tiling sees them.
pub fn prepare(server: *Server, surface: *Surface) void {
    if (server.window_undo.id == surface.map_id) {
        if (!current(server, surface) or
            (!std.meta.eql(server.window_undo.after, c.window_bounds(surface)) and geometrySettled(server, surface)))
            server.window_undo = .{};
    }
    if (surface.tab_peer == 0 or surface.tab_hidden) return;
    const other = find(server, surface.tab_peer) orelse {
        clear(surface);
        return;
    };
    if (!compatible(surface, other)) return detach(surface);
    position(other, c.window_bounds(surface));
}
