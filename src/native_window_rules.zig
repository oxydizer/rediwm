//! Resolve live native Wayland window rules through the trusted desktop host.
//! Keep pinned windows above ordinary managed windows, not above shell or lock
//! surfaces. This runs only on metadata, mapping, owner and raise transitions.
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const isWindow = @import("native_surface_role.zig").isWindow;
const Surface = c.struct_surface;
const Server = c.struct_server;
const Node = c.struct_rediwm_node;
// Runtime-only override, cleared with the mapping. The low bits are
// the host's configured rule flags; metadata refresh cannot erase a choice.
const pin_override: u32 = 1 << 31;

pub fn hasPinOverride(surface: *const Surface) bool {
    return surface.window_rules & pin_override != 0;
}

pub fn alwaysOnTop(surface: *const Surface) bool {
    return surface.window_rules & c.DESKTOP_RULE_PINNED != 0;
}

pub fn setPinned(surface: *Surface, enabled: bool) void {
    surface.window_rules |= pin_override;
    if (enabled) {
        surface.window_rules |= c.DESKTOP_RULE_PINNED;
        c.window_raise(surface);
    } else {
        surface.window_rules &= ~@as(u32, c.DESKTOP_RULE_PINNED);
        reconcile(surface.server);
    }
    c.desktop_windows_changed(surface.server);
    @import("native_repaint_origin.zig").emit(surface.server, .window_rules_changed);
}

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
    var flags = resolveFlags(surface);
    if (surface.window_rules & pin_override != 0) {
        flags &= ~@as(u32, c.DESKTOP_RULE_PINNED);
        flags |= surface.window_rules & (pin_override | c.DESKTOP_RULE_PINNED);
    }
    if (surface.window_rules == flags) return false;
    surface.window_rules = flags;
    return true;
}

fn pinned(surface: *const Surface) bool {
    var member: ?*const Surface = surface;
    while (member) |window| : (member = window.owner) {
        if (alwaysOnTop(window)) return true;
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
        if (surface.map_id != 0 and isWindow(surface) and surface.window_rules & c.DESKTOP_RULE_PINNED != 0) break;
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
