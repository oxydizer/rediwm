// Wayland transactions stage state and ordering until commit. A synchronized
// commit owns everything it captured, including its children's queued updates.
const std = @import("std");
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const tree = @import("native_tree.zig");
const opaque_state = @import("native_opaque.zig");
const alloc = std.heap.c_allocator;
const Surface = c.struct_surface;
const Server = c.struct_server;
const Update = c.struct_update;
const Rules = c.struct_pointer_rules;
const Node = c.struct_rediwm_node;
const List = c.struct_wl_list;
const Updates = wl.Iterator(Update, "queue");
const Children = wl.Iterator(Surface, "pending_link");
const Placements = wl.Iterator(Placement, "link");

const Placement = struct {
    link: List = .{},
    child_link: List = .{},
    child: *Surface,
    dependency: ?*Update,
    x: i32,
    y: i32,
    above: bool,

    fn drop(self: *Placement) void {
        c.wl_list_remove(&self.link);
        c.wl_list_remove(&self.child_link);
        discard(self.dependency);
        alloc.destroy(self);
    }
};

pub fn synchronized(surface: *Surface) bool {
    var ancestor: *Surface = surface;
    while (ancestor.parent) |parent| : (ancestor = parent) {
        if (ancestor.synchronized) return true;
    }
    return false;
}

pub export fn rules_ref(rules: ?*Rules) ?*Rules {
    if (rules) |shared| shared.refs += 1;
    return rules;
}

pub export fn rules_drop(rules: ?*Rules) void {
    const shared = rules orelse return;
    shared.refs -= 1;
    if (shared.refs != 0) return;
    c.pixman_region32_fini(&shared.region);
    alloc.destroy(shared);
}

fn discard(dropped: ?*Update) void {
    const update = dropped orelse return;
    var placements = Placements.init(&update.placements);
    while (placements.next()) |position| position.drop();
    c.discard_frames(&update.frames);
    c.discard_feedback(&update.feedback);
    if (update.image) |image| _ = c.pixman_image_unref(image);
    rules_drop(update.rules);
    c.pixman_region32_fini(&update.input);
    opaque_state.drop(update.opaque_region);
    alloc.destroy(update);
}

pub export fn append_list(destination: *List, source: *List) void {
    c.wl_list_insert_list(destination.prev, source);
    c.wl_list_init(source);
}

// A second synchronized commit replaces the content and positions, but
// callbacks and earlier child commits must survive until the parent applies.
fn merge(previous: ?*Update, next: ?*Update) ?*Update {
    const older = previous orelse return next;
    const newer = next orelse return older;
    newer.dirty = newer.dirty or older.dirty;
    newer.pacing.set = newer.pacing.set or older.pacing.set;
    newer.pacing.target = @max(newer.pacing.target, older.pacing.target);
    c.wl_list_insert_list(&newer.frames, &older.frames);
    c.wl_list_init(&older.frames);
    var priors = Placements.init(&older.placements);
    while (priors.next()) |prior| {
        if (prior.dependency == null) continue;
        var placements = Placements.init(&newer.placements);
        while (placements.next()) |position| {
            if (position.child != prior.child) continue;
            position.dependency = merge(prior.dependency, position.dependency);
            prior.dependency = null;
            break;
        }
    }
    discard(older);
    return newer;
}

fn captureChildren(surface: *Surface, update: *Update) bool {
    var children = Children.init(&surface.children);
    while (children.next()) |child| {
        const position = alloc.create(Placement) catch return false;
        position.* = .{
            .child = child,
            .above = child.pending_above,
            .x = child.pending_x,
            .y = child.pending_y,
            .dependency = child.cached,
        };
        child.cached = null;
        c.wl_list_insert(update.placements.prev, &position.link);
        c.wl_list_insert(&child.placements, &position.child_link);
    }
    return true;
}

fn applyOffset(surface: *Surface, update: *const Update) void {
    const node = &surface.tree.*.node;
    const server: *Server = surface.server;
    var x: i64 = 0;
    var y: i64 = 0;
    if (update.image != null) {
        x = @as(i64, node.x) + update.dx;
        y = @as(i64, node.y) + update.dy;
        if (surface.top != null and surface.map_id == 0 and server.head_count != 0) {
            x += server.heads[0].box.x;
            y += server.heads[0].box.y;
        }
    }
    c.rediwm_node_set_position(node, c.rediwm_node_coordinate(x), c.rediwm_node_coordinate(y));
}

// Content, then the role state that depends on its size. Mapping comes last.
fn applyContent(surface: *Surface, update: *Update) bool {
    var dirty = false;
    if (update.attached and surface.subsurface == null) applyOffset(surface, update);
    surface.committed_buffer_scale = update.buffer_scale;
    surface.client_width = update.client_width;
    surface.client_height = update.client_height;
    c.replace_image(&surface.visual, update.image);
    c.rediwm_buffer_set_dest_size(surface.visual.buffer, update.width, update.height);
    if (surface.top != null or surface.popup.parent != null) c.window_apply(surface, update);
    if (@hasDecl(c, "xwm_associate")) {
        if (update.xserial != 0) {
            surface.xserial = update.xserial;
            c.xwm_associate(surface);
        }
        if (surface.xwindow != null) c.xwm_commit_mode(surface);
    }
    if (surface.layer != null) {
        c.layer_apply(surface, update);
        dirty = update.image != null;
    }
    if (surface.lock_head) |head|
        c.rediwm_node_set_position(&surface.tree.*.node, head.*.box.x, head.*.box.y);
    tree.map_content(surface);
    if (surface.tab_hidden) surface.server.*.tab_host.*.committed.?(surface);
    return dirty;
}

fn applyInput(surface: *Surface, update: *Update) void {
    if (update.rules) |rules| {
        if (surface.constraint != null and rules.*.generation == surface.constraint_generation) {
            rules_drop(surface.pointer_rules);
            surface.pointer_rules = rules_ref(rules);
        }
    }
    surface.limited = update.limited;
    c.pixman_region32_fini(&surface.input);
    surface.input = update.input;
    c.pixman_region32_init(&update.input);
}

fn stackAfter(node: *Node, previous: ?*Node) void {
    if (previous) |sibling| c.rediwm_node_place_above(node, sibling) else c.rediwm_node_lower_to_bottom(node);
}

// Restack children around the parent's own content, applying each child's
// captured commit once its node is in place.
fn applyChildren(surface: *Surface, update: *Update) bool {
    var dirty = false;
    var previous: ?*Node = null;
    var content: ?*Node = &surface.visual.buffer.*.node;
    var placements = Placements.init(&update.placements);
    while (placements.next()) |position| {
        const child = position.child;
        const node = &child.tree.*.node;
        c.rediwm_node_reparent(node, surface.tree);
        c.rediwm_node_set_position(node, position.x, position.y);
        if (position.above) if (content) |own| {
            stackAfter(own, previous);
            previous = own;
            content = null;
        };
        stackAfter(node, previous);
        previous = node;
        tree.map_content(child);
        if (position.dependency) |dependency| {
            position.dependency = null;
            if (apply(child, dependency)) dirty = true;
        }
    }
    if (previous != null) if (content) |own| stackAfter(own, previous);
    return dirty;
}

fn apply(surface: *Surface, update: *Update) bool {
    var dirty = update.dirty;
    if (update.pacing.set) {
        c.pacing_arm(surface);
        dirty = true;
    }
    if (applyContent(surface, update)) dirty = true;
    c.rediwm_buffer_set_source(surface.visual.buffer, update.source);
    c.rediwm_buffer_set_transform(surface.visual.buffer, update.transform);
    if (update.image != null and c.pixman_image_set_transform(update.image, &update.matrix) == 0)
        c.wl_resource_post_no_memory(surface.base);
    if (c.color_apply(surface, update)) dirty = true;
    if (surface.opacity != update.opacity) dirty = true;
    c.apply_opacity(surface, update.opacity);
    surface.hints = update.hints;
    if (update.image != null) rootOf(surface).pictures +%= 1;
    if (dirty) if (surface.cursor_commit) |commit| {
        commit(surface, if (update.attached) update.dx else 0, if (update.attached) update.dy else 0);
    };
    applyInput(surface, update);
    if (opaque_state.replace(&surface.opaque_region, update.opaque_region)) dirty = true;
    update.opaque_region = null;
    append_list(&surface.committed_frames, &update.frames);
    c.discard_feedback(&surface.feedback);
    append_list(&surface.feedback, &update.feedback);
    if (c.wl_list_empty(&surface.feedback) == 0) dirty = true;
    if (applyChildren(surface, update)) dirty = true;
    discard(update);
    return dirty and !surface.cursor_role;
}

fn present(server: *Server, dirty: bool) void {
    if (dirty) return @import("native_repaint_origin.zig").emit(server, .transaction_present);
    if (server.sync_focus) |sync| sync(server.seat);
    c.schedule_callbacks(server);
}

fn readyToSample(update: *Update, now: u64, deadline: *u64) bool {
    const server: *Server = update.owner.*.server;
    const target = c.pacing_target(update, now);
    if (target > now) {
        if (deadline.* == 0 or target < deadline.*) deadline.* = target;
        return false;
    }
    if (server.sample_ready) |ready| {
        if (update.image != null and !ready(update.image)) return false;
    }
    var placements = Placements.init(&update.placements);
    while (placements.next()) |position| {
        if (position.dependency) |dependency| if (!readyToSample(dependency, now, deadline)) return false;
    }
    return true;
}

fn rootOf(surface: *Surface) *Surface {
    var root = surface;
    while (root.parent) |parent| root = parent;
    return root;
}

// Observe only queued changes that can alter the applied window geometry.
// A delayed video frame of unchanged size must not keep the window unsettled.
pub export fn tree_geometry_pending(surface: *Surface) bool {
    const buffer = surface.visual.buffer;
    if (buffer == null) return true;
    var updates = Updates.init(&surface.server.*.transactions);
    while (updates.next()) |update| {
        if (update.owner != surface) continue;
        if (update.image == null or update.window.ack.serial != 0 or
            !std.meta.eql(update.window.geometry, surface.window.geometry) or
            update.width != buffer.*.dst_width or update.height != buffer.*.dst_height or
            (update.attached and (update.dx != 0 or update.dy != 0))) return true;
    }
    return false;
}

// Preserve commit order within each window tree without letting a delayed
// acquire point stall clients in other trees.
pub export fn tree_resume(server: *Server) void {
    if (server.publish == null or server.failed != 0 or c.wl_list_empty(&server.transactions) != 0) return;
    const now = c.frame_time_ns();
    var deadline: u64 = 0;
    var applied = false;
    defer if (applied) @import("native_state_note.zig").windows(server);
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| surface.blocked = false;
    var updates = Updates.init(&server.transactions);
    while (updates.next()) |update| {
        const root = rootOf(update.owner);
        if (root.blocked) continue;
        if (!readyToSample(update, now, &deadline)) {
            root.blocked = true;
            continue;
        }
        c.wl_list_remove(&update.queue);
        // Only an update that passed pacing/acquire checks and actually
        // changed the applied scene is associated with the next publication.
        const observe = if (server.batch_frames) server.causal_transaction else null;
        const ready_ns = if (observe != null) c.frame_time_ns() else 0;
        const dirty = apply(update.owner, update);
        applied = true;
        if (dirty) if (observe) |record| record(server, ready_ns);
        present(server, dirty);
    }
    c.pacing_schedule(server, deadline);
}

pub export fn tree_cancel(surface: *Surface) void {
    const server: *Server = surface.server;
    var updates = Updates.init(&server.transactions);
    while (updates.next()) |update| {
        if (update.owner != @as([*c]Surface, surface)) continue;
        c.wl_list_remove(&update.queue);
        discard(update);
    }
    if (c.wl_list_empty(&server.transactions) != 0) c.pacing_schedule(server, 0);
}

fn enqueue(update: *Update) void {
    c.wl_list_insert(update.owner.*.server.*.transactions.prev, &update.queue);
}

// Move the surface's pending state into a new update.
fn capture(surface: *Surface, dirty: bool) ?*Update {
    const update = alloc.create(Update) catch return null;
    update.* = .{ .owner = surface };
    c.wl_list_init(&update.frames);
    c.wl_list_init(&update.feedback);
    c.wl_list_init(&update.placements);
    c.pixman_region32_init(&update.input);
    update.pacing = surface.pending_pacing;
    surface.pending_pacing = .{};
    if (synchronized(surface)) update.pacing.wait = false;
    update.rules = rules_ref(surface.pending_rules);
    if (surface.layer) |layer| update.layer = layer.*.pending;
    update.color = surface.pending_color;
    update.window = surface.pending_window;
    update.xserial = surface.pending_xserial;
    surface.pending_xserial = 0;
    // A client may acknowledge the initial configure in a bufferless commit.
    // Keep its placement until a buffer can use it or a newer ack replaces it.
    if (surface.latest != null) surface.pending_window.ack = .{};
    update.attached = surface.attached;
    update.dx = surface.dx;
    update.dy = surface.dy;
    update.buffer_scale = surface.pending_scale;
    update.opacity = surface.pending_opacity;
    update.hints = surface.pending_hints;
    update.limited = surface.pending_limited;
    update.dirty = dirty or surface.children_dirty or update.window.ack.box.width != 0 or
        (update.window.ack.serial != 0 and update.window.ack.decoration != surface.window.ack.decoration) or
        update.window.kde_decoration != surface.window.kde_decoration;
    surface.children_dirty = false;
    if (surface.latest) |image| update.image = c.pixman_image_ref(image);
    return update;
}

pub export fn tree_commit(surface: *Surface, dirty: bool) void {
    const update = capture(surface, dirty) orelse return c.wl_resource_post_no_memory(surface.base);
    if (!c.resolve_geometry(surface, update) or !c.lock_validate(surface, update)) return discard(update);
    update.opaque_region = opaque_state.clone(surface.pending_opaque_region) catch {
        discard(update);
        return c.wl_resource_post_no_memory(surface.base);
    };
    if ((update.limited and c.pixman_region32_copy(&update.input, &surface.pending_input) == 0) or
        !captureChildren(surface, update))
    {
        discard(update);
        return c.wl_resource_post_no_memory(surface.base);
    }
    append_list(&update.frames, &surface.frames);
    append_list(&update.feedback, &surface.pending_feedback);
    const merged = merge(surface.cached, update).?;
    if (synchronized(surface)) {
        surface.cached = merged;
        return;
    }
    surface.cached = null;
    enqueue(merged);
    tree_resume(surface.server);
}

// Removing synchronization can release a whole branch, including descendants
// that only inherited synchronization from this surface.
pub fn flushBranch(surface: *Surface) void {
    if (surface.cached) |cached| {
        enqueue(cached);
        surface.cached = null;
    }
    var children = Children.init(&surface.children);
    while (children.next()) |child| {
        if (!child.synchronized) flushBranch(child);
    }
}

pub fn detach(surface: *Surface) void {
    tree_cancel(surface);
    if (surface.parent == null) return;
    var placements = wl.Iterator(Placement, "child_link").init(&surface.placements);
    while (placements.next()) |position| position.drop();
    c.wl_list_remove(&surface.pending_link);
    const node = &surface.tree.*.node;
    c.rediwm_node_set_enabled(node, false);
    c.rediwm_node_reparent(node, &surface.server.*.scene.*.tree);
    surface.parent = null;
    discard(surface.cached);
    surface.cached = null;
    c.rediwm_buffer_set_image(surface.visual.buffer, null);
    if (surface.latest) |image| _ = c.pixman_image_unref(image);
    surface.latest = null;
}

pub export fn tree_destroy(surface: *Surface) void {
    if (surface.subsurface != null) c.wl_resource_set_user_data(surface.subsurface, null);
    detach(surface);
    var children = Children.init(&surface.children);
    while (children.next()) |child| detach(child);
    if (surface.root != null and surface.visual.buffer.*.image == null) @import("native_repaint_origin.zig").emit(surface.server, .transaction_tree_destroy);
    tree_resume(surface.server);
}
