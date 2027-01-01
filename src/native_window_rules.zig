//! Resolve live native Wayland window rules through the trusted desktop host.
//! Keep pinned windows above ordinary managed windows, not above shell or lock
//! surfaces. This runs only on metadata, mapping, owner and raise transitions.
const c = @import("native_scene");
const stacking = @import("desktop_model").stacking;
const workspace = @import("native_workspace.zig");
const wl = @import("native_resource.zig");
const isWindow = @import("native_surface_role.zig").isWindow;
const Surface = c.struct_surface;
const Server = c.struct_server;
const Node = c.struct_rediwm_node;

const focus_mask = c.DESKTOP_RULE_FOCUS | c.DESKTOP_RULE_NO_FOCUS;

pub fn captureMapFocus(surface: *Surface) void {
    surface.open_focus_rule = resolveFlags(surface) & focus_mask;
}

pub fn mapFocus(surface: *const Surface) ?bool {
    const rule = if (surface.open_focus_rule != 0) surface.open_focus_rule else surface.window_rules & focus_mask;
    if (rule & c.DESKTOP_RULE_NO_FOCUS != 0) return false;
    if (rule & c.DESKTOP_RULE_FOCUS != 0) return true;
    return null;
}

fn resolveFlags(surface: *const Surface) u32 {
    const host = surface.server.*.desktop_input;
    return if (surface.top != null and host != null)
        if (host.*.window_rules) |resolve|
            resolve(host.*.context, surface.app_id, surface.title, surface.owner != null)
        else
            0
    else
        0;
}

pub fn update(surface: *Surface) bool {
    const flags = resolveFlags(surface);
    if (surface.window_rules == flags) return false;
    surface.window_rules = flags;
    return true;
}

/// The user's choice for this window, else the rules.
pub export fn window_always_on_top(surface: *const Surface) bool {
    if (surface.always_on_top != 0) return surface.always_on_top > 0;
    return surface.window_rules & c.DESKTOP_RULE_PINNED != 0;
}

/// The menu's toggle, as Classic's `window_stacking.set`: the choice lasts as
/// long as the window and wins over every rule. On brings the window and its
/// dialogs to the top; off puts it under the active window. Neither focuses,
/// moves or resizes it.
pub export fn window_toggle_always_on_top(surface: *Surface) void {
    const server: *Server = surface.server;
    if (server.locker != null or surface.map_id == 0 or surface.tree == null or server.scene == null) return;
    const enabled = !window_always_on_top(surface);
    surface.always_on_top = if (enabled) 1 else -1;
    if (enabled) c.window_raise(surface) else demote(surface);
    if (surface.titlebar_tabs != null) server.tab_host.*.on_top_changed.?(surface);
    reconcile(server);
    @import("native_state_note.zig").windows(server);
    @import("native_repaint_origin.zig").emit(server, .window_rules_changed);
}

/// A surface as the shared stacking model reads it.
const Window = opaque {
    fn from(surface: *Surface) *Window {
        return @ptrCast(surface);
    }

    fn of(window: *Window) *Surface {
        return @ptrCast(@alignCast(window));
    }

    pub fn owner(window: *Window) ?*Window {
        return if (window.of().owner == null) null else from(window.of().owner);
    }
};

fn anchorFacts(window: *Window, top: *Window) stacking.AnchorFacts {
    const surface = window.of();
    return .{
        .modal = surface.modal,
        .mapped = surface.map_id != 0 and surface.tree != null,
        .minimized = surface.minimized,
        .visible = workspace.visible(surface),
        .same_workspace = workspace.slot(surface) == workspace.slot(top.of()),
        .pinned = pinned(surface),
        .in_group = stacking.ownedBy(window, top),
    };
}

/// The window and the dialogs that were pinned only through it go right under
/// the active window; `reconcile` has the last word.
fn demote(surface: *Surface) void {
    // The headless scene has no seat.
    if (comptime !@hasDecl(c, "seat_init")) return;
    const server: *Server = surface.server;
    // The selection: a shell menu takes the keyboard from the active window.
    const seat: *c.struct_seat = server.seat orelse return;
    const active: *Window = .from(seat.selected orelse return);
    const top = Window.from(surface);
    const anchor = stacking.demotionAnchor(top, active, anchorFacts) orelse return;
    var group: Group = .{ .server = server, .top = top };
    _ = stacking.sinkBelow(&group, &anchor.of().tree.*.node);
}

/// The scene's windows, where the movers are the ordinary ones of a group.
const Group = struct {
    server: *Server,
    top: *Window,

    pub fn first(self: *Group) ?*Node {
        return self.after(&self.server.scene.*.tree.children);
    }

    pub fn next(self: *Group, node: *Node) ?*Node {
        return self.after(&node.link);
    }

    fn after(self: *Group, link: *c.struct_wl_list) ?*Node {
        const following: *c.struct_wl_list = link.next;
        return if (following == &self.server.scene.*.tree.children) null else @fieldParentPtr("link", following);
    }

    pub fn moves(self: *Group, node: *Node) bool {
        const surface = windowOf(self.server, node) orelse return false;
        return stacking.ownedBy(Window.from(surface), self.top) and !pinned(surface);
    }

    pub fn moveBelow(_: *Group, node: *Node, anchor: *Node) void {
        c.rediwm_node_place_below(node, anchor);
    }
};

fn pinned(surface: *const Surface) bool {
    var member: ?*const Surface = surface;
    while (member) |window| : (member = window.owner) {
        if (window_always_on_top(window)) return true;
    }
    return false;
}

fn windowOf(server: *Server, node: *Node) ?*Surface {
    // Other scene-root siblings can contain unrelated opaque data. Do not
    // interpret their data pointers as surfaces.
    var items = wl.Surfaces.init(&server.surfaces);
    while (items.next()) |surface| {
        if (surface.map_id != 0 and isWindow(surface) and surface.tree != null and &surface.tree.*.node == node) return surface;
    }
    return null;
}

/// Stable partition in scene order; owner-relative order is preserved inside
/// each partition. Normal layer and shell ordering still applies at repaint.
pub fn reconcile(server: *Server) void {
    const scene: *c.struct_rediwm_scene = server.scene orelse return;
    var items = wl.Surfaces.init(&server.surfaces);
    while (items.next()) |surface| {
        if (surface.map_id != 0 and isWindow(surface) and window_always_on_top(surface)) break;
    } else return;

    const head = &scene.tree.children;
    var link = head.next;
    var floor: ?*Node = null;
    while (link != head) {
        const current: *c.struct_wl_list = link;
        link = current.next;
        const node: *Node = @fieldParentPtr("link", current);
        const surface = windowOf(server, node) orelse continue;
        if (pinned(surface)) {
            if (floor == null) floor = node;
        } else if (floor) |anchor| {
            c.rediwm_node_place_below(node, anchor);
        }
    }
}

/// The configured rules changed under windows that are already open.
export fn desktop_window_rules_refresh(server: *Server) void {
    var changed = false;
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| {
        if (surface.map_id != 0 and update(surface)) changed = true;
    }
    if (!changed) return;
    reconcile(server);
    @import("native_repaint_origin.zig").emit(server, .window_rules_changed);
}
