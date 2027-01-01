// Applied surfaces live in RediWM's scene tree, shared by rendering and
// input. Unmapped or unattached surfaces keep a disabled node.
const c = @import("native_scene");
const isWindow = @import("native_surface_role.zig").isWindow;
const workspace = @import("native_workspace.zig");
const rules = @import("native_window_rules.zig");
const wl = @import("native_resource.zig");
const pair = @import("native_pair_presentation.zig");
const band = @import("native_band.zig");
const output_geometry = @import("native_output_geometry.zig");
const windowOf = output_geometry.windowOf;
const Surface = c.struct_surface;
const Server = c.struct_server;
const View = c.struct_scene_view;
const Fixed = c.wl_fixed_t;

fn viewOf(buffer: *c.struct_rediwm_buffer) *View {
    return @ptrCast(@alignCast(buffer.node.data.?));
}

// Match the displayed extent even when the X window's size is not
// divisible by the render factor. A grab can extend past either edge.
fn clientPoint(surface: *const Surface, x: *f64, y: *f64) void {
    if (!surface.xwayland) return;
    const box = surface.visual.box;
    x.* *= float(surface.client_width) / float(box.width);
    y.* *= float(surface.client_height) / float(box.height);
}

fn float(value: c_int) f64 {
    return @floatFromInt(value);
}

fn acceptsInput(buffer: [*c]c.struct_rediwm_buffer, x: [*c]f64, y: [*c]f64) callconv(.c) bool {
    const surface: *Surface = viewOf(buffer).surface;
    clientPoint(surface, x, y);
    return !surface.limited or
        c.pixman_region32_contains_point(&surface.input, @intFromFloat(x.*), @intFromFloat(y.*), null) != 0;
}

pub export fn tree_init(surface: *Surface) bool {
    const tree: *c.struct_rediwm_tree = c.rediwm_tree_create(&surface.server.*.scene.*.tree) orelse return false;
    surface.tree = tree;
    c.rediwm_node_set_enabled(&tree.node, false);
    const buffer: *c.struct_rediwm_buffer = c.rediwm_buffer_create_bound(tree, null, null) orelse {
        surface.visual.buffer = null;
        c.rediwm_node_destroy(&tree.node);
        return false;
    };
    surface.visual.buffer = buffer;
    surface.visual.surface = surface;
    tree.node.data = surface;
    buffer.node.data = &surface.visual;
    buffer.point_accepts_input = acceptsInput;
    // Match Classic's client policy; the draw mapper keeps exact 1:1 texels.
    c.rediwm_buffer_set_filter(buffer, c.REDIWM_FILTER_BILINEAR);
    inline for (.{
        "color_feedback", "committed_frames", "submitted_frames", "pending_feedback",
        "feedback",       "children",         "placements",
    }) |list| c.wl_list_init(&@field(surface, list));
    return true;
}

// The lock guard and its own surfaces are the only leaves shown while locked.
fn collect(raw: [*c]c.struct_rediwm_buffer, x: c_int, y: c_int, data: ?*anyopaque) callconv(.c) void {
    const server: *Server = @ptrCast(@alignCast(data.?));
    const buffer: *c.struct_rediwm_buffer = raw;
    const view = viewOf(buffer);
    const locked = server.locker != null;
    view.item.clip = null;
    if (view.surface) |surface| {
        var root: *c.struct_rediwm_tree = buffer.node.parent;
        while (root.node.parent != &server.scene.*.tree) root = root.node.parent;
        const owner: ?*Surface = @ptrCast(@alignCast(root.node.data));
        if (locked and (owner == null or owner.?.lock_head == null)) return;
        if (!locked and owner != null and (owner.?.lock_role or !workspace.visible(owner.?))) return;
        surface.*.root = owner;
        if (owner) |root_surface| view.item.clip = @import("native_band.zig").groupClip(root_surface, view);
    } else if (locked and view != @as(?*View, server.guard_view)) return;
    if (!locked and view.surface == null) view.item.clip = if (view.shell_clip != null) view.shell_clip else @import("native_band.zig").rimClip(view);
    const item = &view.item;
    item.kind = if (view.surface != null) c.REDIWM_ITEM_SURFACE else c.REDIWM_ITEM_BUFFER;
    item.enabled = true;
    item.scale = 1;
    var opacity = buffer.opacity * buffer.alpha_multiplier;
    view.peeked = false;
    // A peek only draws the windows away; nothing else about them changes.
    if (!locked and server.desktop_gone > 0 and !view.preview_layer) if (windowOf(server, buffer)) |window| if (isWindow(window) or window.x_unmanaged) {
        view.peeked = true;
        view.own_opacity = opacity;
        opacity *= 1 - @min(server.desktop_gone, 1);
    };
    if (server.joining_window != 0) if (windowOf(server, buffer)) |window| if (window.map_id == server.joining_window) {
        opacity *= @import("ui").widgets.title_tabs_paint.joining_opacity;
    };
    c.rediwm_item_set_buffer(item, buffer, opacity);
    const shadow = !locked and view.passive and band.shadowLeaf(view);
    const frame: ?*Surface = if (locked or view.preview_layer) null else if (view.surface) |s| s.*.root else if (shadow or band.frameLeaf(view)) windowOf(server, buffer) else null;
    @import("native_inactive.zig").apply(view, frame);
    if (shadow) {
        item.content.dim_brightness = 0;
        item.content.dim_saturation = 0;
    }
    item.edges = c.rediwm_xform_rect(.{ .scale = item.scale }, x, y, item.width, item.height);
    view.box = c.rediwm_edges_snap(item.edges);
    c.wl_list_insert(server.stack.prev, &view.link);
}

pub export fn tree_stack(server: *Server) void {
    c.wl_list_init(&server.stack);
    pair.validate(server);
    var surfaces = wl.Surfaces.init(&server.surfaces);
    if (pair.active(server)) {
        var valid = true;
        while (surfaces.next()) |surface| if (!band.sync(surface)) {
            valid = false;
        };
        // No partially prepared pair may reach stack collection or drawing.
        if (!valid) {
            pair.clear(server, true);
            surfaces = wl.Surfaces.init(&server.surfaces);
            while (surfaces.next()) |surface| _ = band.sync(surface);
        }
        surfaces = wl.Surfaces.init(&server.surfaces);
        while (surfaces.next()) |surface| {
            surface.root = null;
            surface.visual.item.clip = null;
        }
    } else while (surfaces.next()) |surface| {
        _ = band.sync(surface);
        surface.root = null;
        surface.visual.item.clip = null;
    }
    @import("native_inactive.zig").sample(server);
    c.rediwm_node_for_each_buffer(&server.scene.*.tree.node, collect, server);
}

pub export fn surface_local(surface: *Surface, x: Fixed, y: Fixed, grabbed: bool, sx: *Fixed, sy: *Fixed) bool {
    if (!grabbed) if (pair.retained(surface)) |kept| {
        if (!kept.containsPoint(c.wl_fixed_to_double(x), c.wl_fixed_to_double(y))) return false;
    };
    var local_x: f64 = undefined;
    var local_y: f64 = undefined;
    if (!c.rediwm_item_local(&surface.visual.item, surface.visual.box, surface.visual.buffer, c.wl_fixed_to_double(x), c.wl_fixed_to_double(y), grabbed, &local_x, &local_y)) return false;
    if (grabbed) clientPoint(surface, &local_x, &local_y);
    sx.* = c.wl_fixed_from_double(local_x);
    sy.* = c.wl_fixed_from_double(local_y);
    return true;
}

// Same applied stack and input-region checks for pointer routing and the
// private read-only inspection path. A compositor leaf is a real blocker,
// not permission to inspect the surface hidden behind it.
pub export fn scene_view_at(server: *Server, x: Fixed, y: Fixed, sx: *Fixed, sy: *Fixed) ?*View {
    const px = c.wl_fixed_to_double(x);
    const py = c.wl_fixed_to_double(y);
    if (!c.output_contains(server, px, py)) return null;
    var link: *c.struct_wl_list = server.stack.prev;
    while (link != &server.stack) : (link = link.prev) {
        const view: *View = @fieldParentPtr("link", link);
        if (view.passive or view.preview_layer or view.outputs == 0 or view == @as(?*View, server.osd_view) or view == @as(?*View, server.tooltip_view) or @import("native_snap_preview.zig").owns(server, view) or (pair.active(server) and band.isFeather(view))) continue;
        if (!@import("native_frame_clip.zig").supported(view.item.clip) or !output_geometry.reaches(server, view, px, py)) continue;
        const surface: *Surface = view.surface orelse {
            // A compositor-owned leaf blocks everything beneath it.
            if (band.rimHit(view, px, py) and c.rediwm_snap_contains(view.box, px, py) and (view.item.clip == null or c.rediwm_clip_distance(view.item.clip, px, py) <= 0)) return view;
            continue;
        };
        if (server.drag_icon != null and surface.root == server.drag_icon) continue;
        if (surface.root != null and (!workspace.visible(surface.root) or (surface.root.*.ime_role and !surface.root.*.ime_visible))) continue;
        if (surface_local(surface, x, y, false, sx, sy)) return view;
    }
    return null;
}

pub export fn surface_at(server: *Server, x: Fixed, y: Fixed, sx: *Fixed, sy: *Fixed) ?*Surface {
    const view = scene_view_at(server, x, y, sx, sy) orelse return null;
    return view.surface;
}

pub export fn map_content(surface: *Surface) void {
    const server: *Server = surface.server;
    const layer = surface.layer;
    // A newly created child remains detached until its parent's commit,
    // even when its own buffer has already been applied in desync mode.
    const attached = (layer != null and layer.*.head != null and layer.*.current.initialized) or
        surface.top != null or surface.xwindow != null or surface.lock_head != null or
        server.drag_icon == @as([*c]Surface, surface) or (surface.ime_role and surface.ime_visible and surface.ime_popup != null) or
        surface.tree.*.node.parent != &server.scene.*.tree;
    var enabled = surface.base != null and surface.visual.buffer.*.image != null and attached and !surface.minimized and !surface.desktop_hidden;
    const mapping = enabled and surface.map_id == 0 and isWindow(surface);
    if (mapping) {
        server.newest_window += 1;
        surface.map_id = server.newest_window;
        surface.focus_order = 0;
        surface.workspace_id = if (surface.owner != null) workspace.slot(surface.owner) else workspace.active(server);
        server.workspace_existing |= workspace.bit(surface.workspace_id);
        if (@hasDecl(c, "xwm_mapped")) {
            if (surface.xwindow != null) c.xwm_mapped(surface);
        }
        if (surface.owner != null) c.window_place_dialog(surface) else if (surface.titlebar_tabs == null or !server.tab_host.*.place.?(surface)) @import("native_placement.zig").place(surface);
        _ = rules.update(surface);
        // A managed X11 window may start iconic. It still receives a
        // map ID/taskbar entry but never takes focus while hidden.
        const chosen = if (surface.minimized) true else @import("native_map_focus.zig").apply(surface);
        rules.reconcile(server);
        c.desktop_windows_changed(server);
        if (!chosen and workspace.visible(surface)) server.desktop_selected = false;
        // A dialog of a hidden window brings it back, as in Classic.
        var shown_owner: ?*Surface = surface.owner;
        while (shown_owner) |window| : (shown_owner = window.owner) if (window.desktop_hidden) {
            window.desktop_hidden = false;
            c.window_refresh(server);
        };
        if (surface.titlebar_tabs != null) {
            server.tab_host.*.mapped.?(surface);
            enabled = !surface.minimized;
        }
    }
    if (surface.x_unmanaged and surface.workspace_id == 0) surface.workspace_id = if (surface.owner != null) workspace.slot(surface.owner) else workspace.active(server);
    if (surface.minimized or !workspace.visible(surface)) enabled = false;
    if (surface.owner != null and !c.window_visible(surface.owner)) enabled = false;
    c.rediwm_node_set_enabled(&surface.tree.*.node, enabled);
    if (mapping) @import("native_surface_role.zig").windowSound(surface, .map);
}
