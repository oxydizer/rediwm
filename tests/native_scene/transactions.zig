// Surface transactions on the real scene graph. Only the frame clock, the
// server callbacks and resource creation are replaced.
const std = @import("std");
const c = @import("native_scene");
const expect = std.testing.expect;
const Surface = c.struct_surface;
const Server = c.struct_server;
const Resource = [*c]c.struct_wl_resource;

var repaints: usize = 0;
var windows: usize = 0;
var now: u64 = 1000;
var held: ?*c.pixman_image_t = null;
var last_error: ?u32 = null;
var freed: usize = 0;

export fn touch_active(_: *const c.struct_touch) bool {
    return false;
}
export fn repaint(_: *Server) void {
    repaints += 1;
}
export fn desktop_windows_changed(_: *Server) void {
    windows += 1;
}
export fn desktop_stop_capture(_: *Server) void {}
export fn desktop_session_failed(server: *Server) void {
    server.failed = 1;
}
export fn schedule_callbacks(_: *Server) void {}
export fn discard_frames(frames: *c.struct_wl_list) void {
    c.wl_list_init(frames);
}
export fn resource_gone(resource: Resource) void {
    c.wl_list_remove(&resource.*.link);
}
export fn frame_time_ns() u64 {
    return now;
}
export fn wl_resource_post_error(_: Resource, code: u32, _: [*c]const u8, ...) void {
    last_error = code;
}

const Slot = struct { resource: c.struct_wl_resource = .{}, requests: ?*const anyopaque = null, data: ?*anyopaque = null, gone: c.wl_resource_destroy_func_t = null };
var slots: [8]Slot = @splat(.{});
fn slot(resource: Resource) *Slot {
    const inner: *c.struct_wl_resource = resource;
    return @fieldParentPtr("resource", inner);
}
export fn wl_resource_create(_: ?*c.struct_wl_client, _: [*c]const c.struct_wl_interface, _: c_int, id: u32) Resource {
    return if (id < slots.len) &slots[id].resource else null;
}
export fn wl_resource_get_client(_: Resource) ?*c.struct_wl_client {
    return null;
}
extern fn test_window_open(surface: *Surface) void;

export fn desktop_changed(_: *c.struct_server) void {}
export fn wl_client_post_no_memory(_: ?*c.struct_wl_client) void {}
export fn wl_resource_set_implementation(resource: Resource, requests: ?*const anyopaque, data: ?*anyopaque, gone: c.wl_resource_destroy_func_t) void {
    const target = slot(resource);
    target.requests = requests;
    target.data = data;
    target.gone = gone;
}
export fn wl_resource_get_user_data(resource: Resource) ?*anyopaque {
    return slot(resource).data;
}
export fn wl_resource_set_user_data(resource: Resource, data: ?*anyopaque) void {
    slot(resource).data = data;
}
export fn wl_resource_destroy(resource: Resource) void {
    if (slot(resource).gone) |gone| gone(resource);
    slot(resource).* = .{};
}
var bind: c.wl_global_bind_func_t = null;
export fn wl_global_create(_: ?*c.struct_wl_display, _: [*c]const c.struct_wl_interface, _: c_int, _: ?*anyopaque, callback: c.wl_global_bind_func_t) ?*c.struct_wl_global {
    bind = callback;
    return @ptrCast(&bind);
}

fn publish(_: [*c]Server) callconv(.c) bool {
    return true;
}
fn sampleReady(image: ?*c.pixman_image_t) callconv(.c) bool {
    return image != held;
}
fn released(_: ?*c.pixman_image_t, _: ?*anyopaque) callconv(.c) void {
    freed += 1;
}

const Fixture = struct {
    server: Server = .{},
    surfaces: [4]Surface = @splat(.{}),
    created: usize = 0,
    requests: *const c.struct_wl_subcompositor_interface = undefined,

    fn init(self: *Fixture) !void {
        slots = @splat(.{});
        repaints = 0;
        windows = 0;
        freed = 0;
        now = 1000;
        held = null;
        last_error = null;
        const server = &self.server;
        server.scene = c.rediwm_scene_create(null, null);
        server.publish = publish;
        server.sample_ready = sampleReady;
        c.wl_list_init(&server.surfaces);
        c.wl_list_init(&server.transactions);
        c.wl_list_init(&server.stack);
        c.wl_list_init(&server.popups);
        for (&self.surfaces, 1..) |*surface, id| {
            surface.server = server;
            surface.pending_scale = 1;
            surface.opacity = std.math.maxInt(u32);
            surface.pending_opacity = surface.opacity;
            surface.base = &slots[id].resource;
            slots[id].data = surface;
            c.wl_list_init(&surface.frames);
            c.pixman_region32_init(&surface.input);
            c.pixman_region32_init(&surface.pending_input);
            try expect(c.tree_init(surface));
            c.wl_list_insert(server.surfaces.prev, &surface.link);
        }
        self.surfaces[0].top = self.surfaces[0].base;
        self.surfaces[3].top = self.surfaces[3].base;
        try expect(c.init_subcompositor(server));
        bind.?(null, server, 1, 0);
        self.requests = @ptrCast(@alignCast(slots[0].requests.?));
    }

    fn child(self: *Fixture, index: usize, parent: usize) *const c.struct_wl_subsurface_interface {
        self.requests.get_subsurface.?(null, &slots[0].resource, @intCast(index + 4), self.surfaces[index].base, self.surfaces[parent].base);
        return @ptrCast(@alignCast(slots[index + 4].requests.?));
    }

    fn attach(self: *Fixture, index: usize) *c.pixman_image_t {
        const surface = &self.surfaces[index];
        if (surface.latest) |old| _ = c.pixman_image_unref(old);
        const image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 8, 8, null, 0).?;
        c.pixman_image_set_destroy_function(image, released, null);
        surface.latest = image;
        surface.attached = true;
        surface.geometry_dirty = true;
        return image;
    }

    fn shown(self: *Fixture, index: usize) ?*c.pixman_image_t {
        return self.surfaces[index].visual.buffer.*.image;
    }

    fn deinit(self: *Fixture) !void {
        for (&self.surfaces) |*surface| c.tree_destroy(surface);
        try expect(c.wl_list_empty(&self.server.transactions) != 0);
        for (&self.surfaces) |*surface| {
            try expect(c.wl_list_empty(&surface.placements) != 0 and surface.cached == null);
            if (surface.latest) |image| _ = c.pixman_image_unref(image);
            c.rediwm_node_destroy(&surface.tree.*.node);
            c.pixman_region32_fini(&surface.input);
        }
        c.rediwm_scene_destroy(self.server.scene);
    }
};

// Scene order of the direct children, bottom first. 0 is the parent's content.
fn order(fixture: *Fixture, expected: []const usize) !void {
    const parent = &fixture.surfaces[0];
    const Nodes = c.struct_wl_list;
    const list: *Nodes = &parent.tree.*.children;
    var link: *Nodes = list.next;
    for (expected) |index| {
        try expect(link != list);
        const node: *c.struct_rediwm_node = @fieldParentPtr("link", link);
        const wanted = if (index == 0) &parent.visual.buffer.*.node else &fixture.surfaces[index].tree.*.node;
        try expect(node == wanted);
        link = link.next;
    }
}

test "synchronized commits merge until the parent applies them and then restack once" {
    var fixture: Fixture = .{};
    try fixture.init();
    const surfaces = &fixture.surfaces;
    const first = fixture.child(1, 0);
    const second = fixture.child(2, 0);
    var frames: [2]c.struct_wl_list = undefined;
    _ = fixture.attach(1);
    c.wl_list_insert(&surfaces[1].frames, &frames[0]);
    c.tree_commit(&surfaces[1], true);
    const latest = fixture.attach(1);
    c.wl_list_insert(&surfaces[1].frames, &frames[1]);
    c.tree_commit(&surfaces[1], true);
    // The replaced image is gone; both callbacks wait on one cached commit.
    try expect(freed == 1 and surfaces[1].cached != null and fixture.shown(1) == null and repaints == 0);
    first.set_position.?(null, surfaces[1].subsurface, 5, 6);
    second.place_below.?(null, surfaces[2].subsurface, surfaces[0].base);
    _ = fixture.attach(0);
    c.tree_commit(&surfaces[0], false);
    try expect(repaints == 1 and windows == 1 and surfaces[0].map_id == 1);
    try expect(fixture.shown(1) == latest and surfaces[1].cached == null);
    try expect(c.wl_list_length(&surfaces[1].committed_frames) == 2);
    try expect(surfaces[1].tree.*.node.x == 5 and surfaces[1].tree.*.node.y == 6 and surfaces[1].tree.*.node.enabled);
    try expect(!surfaces[2].tree.*.node.enabled);
    try order(&fixture, &.{ 2, 0, 1 });
    // Order stays pending until the parent commits, then moves as one step.
    second.place_above.?(null, surfaces[2].subsurface, surfaces[1].base);
    try order(&fixture, &.{ 2, 0, 1 });
    c.tree_commit(&surfaces[0], false);
    try order(&fixture, &.{ 0, 1, 2 });
    first.place_above.?(null, surfaces[1].subsurface, surfaces[2].base);
    second.place_below.?(null, surfaces[2].subsurface, surfaces[0].base);
    c.tree_commit(&surfaces[0], false);
    try order(&fixture, &.{ 2, 0, 1 });
    first.place_above.?(null, surfaces[1].subsurface, surfaces[3].base);
    try expect(last_error == @as(u32, c.WL_SUBSURFACE_ERROR_BAD_SURFACE));
    c.wl_list_init(&surfaces[1].committed_frames);
    try fixture.deinit();
}

test "desync releases a nested branch in order and a removed role discards its queue" {
    var fixture: Fixture = .{};
    try fixture.init();
    const surfaces = &fixture.surfaces;
    const outer = fixture.child(1, 0);
    for (0..2) |i| {
        _ = fixture.attach(i);
        c.tree_commit(&surfaces[i], true);
    }
    c.tree_commit(&surfaces[0], false);
    const inner = fixture.child(2, 1);
    // A desynchronized child still inherits its parent's synchronization.
    inner.set_desync.?(null, surfaces[2].subsurface);
    _ = fixture.attach(2);
    c.tree_commit(&surfaces[2], true);
    try expect(surfaces[2].cached != null);
    outer.set_desync.?(null, surfaces[1].subsurface);
    try expect(surfaces[2].cached == null and fixture.shown(2) != null);
    // The new child stays detached until its parent commits.
    try expect(!surfaces[2].tree.*.node.enabled);
    c.tree_commit(&surfaces[1], false);
    try expect(surfaces[2].tree.*.node.enabled);

    fixture.requests.get_subsurface.?(null, &slots[0].resource, 7, surfaces[1].base, surfaces[2].base);
    try expect(last_error == @as(u32, c.WL_SUBCOMPOSITOR_ERROR_BAD_SURFACE));
    fixture.requests.get_subsurface.?(null, &slots[0].resource, 7, surfaces[0].base, surfaces[2].base);
    try expect(last_error == @as(u32, c.WL_SUBCOMPOSITOR_ERROR_BAD_PARENT));

    held = fixture.attach(1);
    c.tree_commit(&surfaces[1], true);
    try expect(c.wl_list_length(&fixture.server.transactions) == 1);
    const before = repaints;
    c.wl_resource_destroy(surfaces[1].subsurface);
    try expect(surfaces[1].parent == null and surfaces[1].latest == null and repaints == before + 1);
    try expect(c.wl_list_empty(&fixture.server.transactions) != 0 and !surfaces[1].tree.*.node.enabled);
    try expect(surfaces[2].parent == @as([*c]Surface, &surfaces[1]));
    try fixture.deinit();
}

test "a delayed commit blocks only its own window tree and keeps commit order" {
    var fixture: Fixture = .{};
    try fixture.init();
    const surfaces = &fixture.surfaces;
    const child = fixture.child(1, 0);
    child.set_desync.?(null, surfaces[1].subsurface);
    held = fixture.attach(0);
    surfaces[0].pending_scale = 2;
    surfaces[0].pending_window.ack.serial = 77;
    surfaces[0].pending_color = .{ .transfer = c.TRANSFER_PQ, .wide = true, .tagged = true };
    c.tree_commit(&surfaces[0], true);
    // New pending state is not the delayed commit's live state.
    surfaces[0].pending_scale = 1;
    surfaces[0].pending_color = .{};
    const child_image = fixture.attach(1);
    c.tree_commit(&surfaces[1], true);
    const other = fixture.attach(3);
    c.tree_commit(&surfaces[3], true);
    try expect(fixture.shown(0) == null and fixture.shown(1) == null and fixture.shown(3) == other);
    try expect(c.tree_geometry_pending(&surfaces[0]));
    held = null;
    c.tree_resume(&fixture.server);
    try expect(fixture.shown(0) != null and fixture.shown(1) == child_image and repaints == 3);
    try expect(surfaces[0].committed_buffer_scale == 2 and surfaces[0].debug_applied_ack_serial == 77);
    try expect(!c.tree_geometry_pending(&surfaces[0]));
    try expect(surfaces[0].color.tagged and surfaces[0].color.transfer == c.TRANSFER_PQ);

    // A child captured by a synchronized parent can delay the parent too.
    child.set_sync.?(null, surfaces[1].subsurface);
    held = fixture.attach(1);
    c.tree_commit(&surfaces[1], true);
    const parent_image = fixture.attach(0);
    c.tree_commit(&surfaces[0], true);
    try expect(fixture.shown(0) != parent_image);
    fixture.server.failed = 1;
    held = null;
    c.tree_resume(&fixture.server);
    try expect(fixture.shown(0) != parent_image);
    fixture.server.failed = 0;
    c.tree_resume(&fixture.server);
    try expect(fixture.shown(0) == parent_image);
    try expect(surfaces[0].committed_buffer_scale == 1 and surfaces[0].debug_applied_ack_serial == 77);
    try expect(!surfaces[0].color.tagged);

    // Cancelling removes the surface's queued commits and their images.
    held = fixture.attach(3);
    c.tree_commit(&surfaces[3], true);
    c.tree_commit(&surfaces[3], true);
    try expect(c.wl_list_length(&fixture.server.transactions) == 2);
    c.tree_cancel(&surfaces[3]);
    try expect(c.wl_list_empty(&fixture.server.transactions) != 0 and fixture.shown(3) == other);
    try fixture.deinit();
    // Every image was released exactly once.
    try expect(freed == 6);
}

test "locked stacking shows only the guard and lock surfaces, and icons pass hits through" {
    var fixture: Fixture = .{};
    try fixture.init();
    const server = &fixture.server;
    const surfaces = &fixture.surfaces;
    server.head_count = 1;
    server.heads[0].box = .{ .width = 100, .height = 100 };
    server.logical = server.heads[0].box;
    for ([_]usize{ 0, 3 }) |i| {
        _ = fixture.attach(i);
        c.tree_commit(&surfaces[i], true);
        surfaces[i].visual.outputs = 1;
    }
    c.tree_stack(server);
    try expect(c.wl_list_length(&server.stack) == 2 and surfaces[3].root == @as([*c]Surface, &surfaces[3]));
    var sx: c.wl_fixed_t = undefined;
    var sy: c.wl_fixed_t = undefined;
    const at = 3 * 256;
    try expect(c.surface_at(server, at, at, &sx, &sy) == @as([*c]Surface, &surfaces[3]) and sx == at and sy == at);
    // Ordinary shell buffers block picking; a registered OSD must not.
    var feedback: c.struct_scene_view = .{
        .outputs = 1,
        .box = .{ .width = 8, .height = 8 },
    };
    c.wl_list_insert(server.stack.prev, &feedback.link);
    try expect(c.surface_at(server, at, at, &sx, &sy) == null);
    server.osd_view = &feedback;
    try expect(c.surface_at(server, at, at, &sx, &sy) == @as([*c]Surface, &surfaces[3]));
    server.osd_view = null;
    c.wl_list_remove(&feedback.link);
    server.drag_icon = &surfaces[3];
    try expect(c.surface_at(server, at, at, &sx, &sy) == @as([*c]Surface, &surfaces[0]));
    server.drag_icon = null;
    // An empty input region lets the pointer through.
    surfaces[3].limited = true;
    try expect(c.surface_at(server, at, at, &sx, &sy) == @as([*c]Surface, &surfaces[0]));
    try expect(c.surface_at(server, 50 * 256, at, &sx, &sy) == null and c.surface_at(server, -at, at, &sx, &sy) == null);
    // Grabs map beyond the edge and follow the X client's own size.
    surfaces[0].xwayland = true;
    surfaces[0].client_width = 16;
    surfaces[0].client_height = 8;
    try expect(c.surface_local(&surfaces[0], 10 * 256, at, true, &sx, &sy) and sx == 20 * 256 and sy == at);
    server.locker = @ptrCast(&slots);
    c.tree_stack(server);
    try expect(c.wl_list_empty(&server.stack) != 0);
    surfaces[3].lock_head = &server.heads[0];
    c.tree_stack(server);
    try expect(c.wl_list_length(&server.stack) == 1);
    server.locker = null;
    surfaces[3].lock_role = true;
    c.tree_stack(server);
    try expect(c.wl_list_length(&server.stack) == 1 and surfaces[0].root == @as([*c]Surface, &surfaces[0]));
    server.head_count = 0;
    try fixture.deinit();
}

test "workspace membership hides owner groups and hidden commits cannot revive scene hits" {
    var fixture: Fixture = .{};
    try fixture.init();
    const server = &fixture.server;
    const surfaces = &fixture.surfaces;
    c.wl_list_init(&server.popups);
    server.head_count = 1;
    server.heads[0].box = .{ .width = 100, .height = 100 };
    server.logical = server.heads[0].box;
    for ([_]usize{ 0, 3 }) |i| {
        _ = fixture.attach(i);
        c.tree_commit(&surfaces[i], true);
        surfaces[i].visual.outputs = 1;
    }
    try expect(surfaces[0].workspace_id == 1 and surfaces[3].workspace_id == 1);
    server.workspace_enabled = true;
    server.workspace_id = 2;
    // A second workspace owns the other surface.
    surfaces[3].workspace_id = 2;
    c.window_refresh(server);
    c.tree_stack(server);
    try expect(!surfaces[0].tree.*.node.enabled and surfaces[0].root == null);
    try expect(surfaces[3].tree.*.node.enabled and c.wl_list_length(&server.stack) == 1);
    var sx: c.wl_fixed_t = undefined;
    var sy: c.wl_fixed_t = undefined;
    try expect(c.surface_at(server, 3 * 256, 3 * 256, &sx, &sy) == @as([*c]Surface, &surfaces[3]));
    _ = fixture.attach(0);
    c.tree_commit(&surfaces[0], true);
    c.tree_stack(server);
    try expect(!surfaces[0].tree.*.node.enabled and surfaces[0].root == null);
    // A transient follows its owner across the switch, even if mapped on
    // the currently active workspace and then detached.
    try expect(c.window_set_owner(&surfaces[3], &surfaces[0]));
    c.tree_stack(server);
    try expect(!surfaces[3].tree.*.node.enabled and c.wl_list_empty(&server.stack) != 0);
    try expect(c.window_set_owner(&surfaces[3], null));
    try expect(surfaces[3].workspace_id == 1);
    server.workspace_id = 1;
    c.window_refresh(server);
    c.tree_stack(server);
    try expect(surfaces[0].tree.*.node.enabled and surfaces[3].tree.*.node.enabled);
    try expect(c.wl_list_length(&server.stack) == 2);
    // New maps belong to the requested workspace, not pointer/old focus.
    surfaces[1].top = surfaces[1].base;
    server.workspace_id = 7;
    _ = fixture.attach(1);
    c.tree_commit(&surfaces[1], true);
    c.window_refresh(server);
    c.tree_stack(server);
    try expect(surfaces[1].workspace_id == 7 and surfaces[1].tree.*.node.enabled);
    try expect(!surfaces[0].tree.*.node.enabled and !surfaces[3].tree.*.node.enabled);
    server.head_count = 0;
    try fixture.deinit();
}

var ready_receipts: [8]u64 = @splat(0);
var ready_count: usize = 0;
fn recordReady(_: [*c]Server, at: u64) callconv(.c) void {
    ready_receipts[ready_count] = at;
    ready_count += 1;
}

test "causal transaction entry observes only acquired dirty updates" {
    var fixture: Fixture = .{};
    try fixture.init();
    fixture.server.batch_frames = true;
    fixture.server.causal_transaction = recordReady;
    ready_count = 0;
    const surfaces = &fixture.surfaces;
    held = fixture.attach(0);
    c.tree_commit(&surfaces[0], true);
    try expect(ready_count == 0 and repaints == 0);
    now = 2000;
    _ = fixture.attach(3);
    c.tree_commit(&surfaces[3], true);
    try expect(ready_count == 1 and ready_receipts[0] == 2000);
    now = 3000;
    held = null;
    c.tree_resume(&fixture.server);
    try expect(ready_count == 2 and ready_receipts[1] == 3000 and repaints == 2);
    fixture.server.causal_transaction = null;
    now = 4000;
    _ = fixture.attach(0);
    c.tree_commit(&surfaces[0], true);
    try expect(ready_count == 2 and repaints == 3);
    try fixture.deinit();
}

test "live native Wayland pinning preserves owner order, focus, geometry and lock isolation" {
    const Rule = struct {
        fn resolve(_: ?*anyopaque, _: [*c]const u8, title: [*c]const u8, _: bool) callconv(.c) u32 {
            return if (title != null and std.mem.eql(u8, std.mem.span(title), "Pinned")) c.DESKTOP_RULE_PINNED | c.DESKTOP_RULE_FLOAT else 0;
        }
    };
    const host: c.struct_desktop_host = .{ .window_rules = Rule.resolve };
    var fixture: Fixture = .{};
    try fixture.init();
    const server = &fixture.server;
    const surfaces = &fixture.surfaces;
    server.desktop_input = &host;
    server.x11_scale = 1;
    c.wl_list_init(&server.popups);
    server.head_count = 1;
    server.heads[0].box = .{ .width = 100, .height = 100 };
    server.logical = server.heads[0].box;
    // Two ordinary Wayland windows, a transient, and a managed X11 window.
    surfaces[1].top = surfaces[1].base;
    surfaces[2].top = surfaces[2].base;
    surfaces[3].top = null;
    surfaces[3].xwindow = @ptrCast(&fixture);
    surfaces[3].xwayland = true;
    surfaces[3].client_width = 8;
    surfaces[3].client_height = 8;
    const req = &c.window_requests;
    req.set_title.?(null, surfaces[1].top, "Pinned");
    defer c.free(surfaces[1].title);
    for (0..4) |i| {
        _ = fixture.attach(i);
        c.tree_commit(&surfaces[i], true);
        // Stacked, wherever each of them opened.
        c.rediwm_node_set_position(&surfaces[i].tree.*.node, 0, 0);
        surfaces[i].visual.outputs = 1;
    }
    try expect(surfaces[1].window_rules == (c.DESKTOP_RULE_PINNED | c.DESKTOP_RULE_FLOAT));
    c.tree_stack(server);
    const at = 3 * 256;
    var sx: c.wl_fixed_t = undefined;
    var sy: c.wl_fixed_t = undefined;
    // Later ordinary maps cannot obscure an already pinned window.
    try expect(c.surface_at(server, at, at, &sx, &sy) == @as([*c]Surface, &surfaces[1]));
    try expect(c.window_set_owner(&surfaces[1], &surfaces[0]));
    try expect(c.window_set_owner(&surfaces[2], &surfaces[1]));
    // The ancestor is ordinary; the pinned child and its descendant stay
    // above it even if an ordinary full-screen X11 window raises.
    surfaces[3].fullscreen = true;
    server.focused_window = surfaces[3].map_id;
    const bounds = c.window_bounds(&surfaces[1]);
    c.window_raise(&surfaces[3]);
    c.tree_stack(server);
    try expect(c.surface_at(server, at, at, &sx, &sy) == @as([*c]Surface, &surfaces[2]));
    try expect(surfaces[1].tree.*.node.link.next == &surfaces[2].tree.*.node.link);
    try expect(server.focused_window == surfaces[3].map_id and std.meta.eql(bounds, c.window_bounds(&surfaces[1])));
    // Pinning does not add a new path around lock's scene filtering.
    server.locker = @ptrCast(&slots);
    c.tree_stack(server);
    try expect(c.wl_list_empty(&server.stack) != 0);
    server.locker = null;
    // Workspace membership is independent of pinning and the dialog chain.
    server.workspace_enabled = true;
    server.workspace_id = 2;
    surfaces[3].workspace_id = 2;
    c.window_refresh(server);
    c.tree_stack(server);
    try expect(c.surface_at(server, at, at, &sx, &sy) == @as([*c]Surface, &surfaces[3]));
    server.workspace_id = 1;
    surfaces[3].workspace_id = 1;
    c.window_refresh(server);
    c.tree_stack(server);
    try expect(c.surface_at(server, at, at, &sx, &sy) == @as([*c]Surface, &surfaces[2]));
    // Changing title re-resolves rules, releases the pinned class, and a
    // normal window can raise above the former pinned group again.
    req.set_title.?(null, surfaces[1].top, "Normal");
    try expect(surfaces[1].window_rules == 0);
    c.window_raise(&surfaces[3]);
    c.tree_stack(server);
    try expect(c.surface_at(server, at, at, &sx, &sy) == @as([*c]Surface, &surfaces[3]));
    try expect(server.focused_window == surfaces[3].map_id);
    server.head_count = 0;
    try fixture.deinit();
}

// These resources are fixture slots. Inspect the actual configure queue
// rather than handing synthetic resource pointers to libwayland.
export fn wl_display_next_serial(_: ?*c.struct_wl_display) u32 {
    const Serial = struct {
        var next: u32 = 0;
    };
    Serial.next += 1;
    return Serial.next;
}
export fn wl_resource_get_version(_: Resource) c_int {
    return 6;
}
export fn wl_resource_post_event(_: Resource, _: u32, ...) void {}
extern fn bandClick(server: *Server, x: f64, y: f64, up_x: f64, click: bool) void;
extern fn fixtureBand(enabled: bool) void;
extern fn bandHit(server: *Server, x: f64, y: f64) i32;
extern fn fixtureAccent(enabled: bool) void;

test "actual snap preview scene produces exact scaled pixels, damage and transparent input" {
    try scaledWindow(.preview);
}

test "border rim covers only exterior pixels and click queues inset tile then exact floating restore" {
    try scaledWindow(.controls);
    try scaledWindow(.reach);
}

extern fn fixtureStyle(width: i32, fill: u32) void;
extern fn fixtureChrome(backing: u32, outer: u32, inner: u32, tint: u32, active: u32) void;
extern fn fixtureHover(x: f64, y: f64, inside: bool) void;
extern fn fixtureHoverNeedsFrame(server: *Server) bool;
extern fn fixtureSculpt(enabled: bool) void;
extern fn fixturePressed(server: *Server, x: f64, y: f64, pressed: bool) void;

test "translucent rim retains chrome backing and actual hovered segment at 125 percent" {
    try scaledWindow(.themed_controls);
}

test "125 percent native rim paints relief and a retained moving edge light without touching client pixels" {
    try scaledWindow(.sculpted_controls);
}

test "125 percent fixed rims follow acquired maximized and tiled configures across reload" {
    try scaledWindow(.maximized);
    try scaledWindow(.tiled);
}

fn commitFixed(s: *Surface, w: i32, d: i32, delay: bool) !void {
    try expect(s.serials.size == @sizeOf(c.struct_window_configure));
    const entry: *c.struct_window_configure = @ptrCast(@alignCast(s.serials.data.?));
    const b = entry.box;
    try expect(b.x == d and b.y == d and b.width == w - 2 * d and b.height == 80 - 2 * d);
    try expect(c.window_take_configure(s, entry.serial));
    s.pending_window.geometry = .{ .width = b.width, .height = b.height };
    if (s.latest) |old| _ = c.pixman_image_unref(old);
    const img = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, b.width, b.height, null, 0).?;
    @memset(c.pixman_image_get_data(img)[0..@intCast(b.width * b.height)], 0xffffffff);
    s.latest = img;
    s.attached = true;
    s.geometry_dirty = true;
    if (delay) held = img;
    c.tree_commit(s, true);
}

extern fn fixtureButtonsSurface(surface: ?*Surface) void;
extern fn fixtureResizeEdges(server: *Server, x: f64, y: f64) u32;

extern fn fixturePairPublish(server: *Server, a: *Surface, first: *const c.struct_half_placement, b: *Surface, second: *const c.struct_half_placement) bool;
extern fn fixturePairSettle(server: *Server) void;
extern fn fixturePairActive(server: *Server) bool;
extern fn fixturePairFrame(s: *Surface, out: *c.struct_rediwm_snap, acquired: bool) bool;

test "live paired half intent uses actual rendered unequal Buttons and Border rims and client ACKs" {
    const Box = c.struct_rediwm_snap;
    const Policy = struct {
        fn gap(_: ?*anyopaque) callconv(.c) u32 {
            return 8;
        }
        fn frame(server: *Server) !Box {
            c.tree_stack(server);
            try expect(c.render_layout_scene(server));
            c.cull_covered(server);
            server.damage = c.frame_damage(server);
            if (server.damage.width != 0) c.software_frame(server);
            try expect(server.failed == 0);
            return server.damage;
        }
        fn last(s: *Surface) c.struct_window_configure {
            const entries: [*]const c.struct_window_configure = @ptrCast(@alignCast(s.serials.data.?));
            return entries[s.serials.size / @sizeOf(c.struct_window_configure) - 1];
        }
        fn commit(s: *Surface, entry: c.struct_window_configure, delay: bool) !void {
            try expect(c.window_take_configure(s, entry.serial));
            const b = entry.box;
            s.pending_window.geometry = .{ .width = b.width, .height = b.height };
            if (s.latest) |old| _ = c.pixman_image_unref(old);
            const img = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, b.width, b.height, null, 0).?;
            @memset(c.pixman_image_get_data(img)[0..@intCast(b.width * b.height)], 0xffffffff);
            s.latest = img;
            s.attached = true;
            s.geometry_dirty = true;
            if (delay) held = img;
            c.tree_commit(s, true);
        }
    };
    var fixture: Fixture = .{};
    try fixture.init();
    defer fixture.deinit() catch unreachable;
    const server = &fixture.server;
    c.wl_array_init(&server.draws);
    defer c.wl_array_release(&server.draws);
    c.wl_array_init(&server.draw_history);
    defer c.wl_array_release(&server.draw_history);
    server.scene.*.buffer_damaged = c.image_changed;
    server.scene.*.changed_data = server;
    c.wl_list_init(&server.output_bindings);
    server.head_count = 1;
    server.heads[0].box = .{ .width = 800, .height = 600 };
    server.heads[0].usable = server.heads[0].box;
    server.heads[0].pixels = .{ .width = 1000, .height = 750 };
    server.heads[0].mode.identity = 19;
    server.heads[0].mode.scale = 150;
    server.logical = server.heads[0].box;
    server.output = c.pixman_image_create_bits(c.PIXMAN_x8r8g8b8, 1000, 750, null, 0).?;
    defer _ = c.pixman_image_unref(server.output);
    var host: c.struct_desktop_host = .{ .window_gap = Policy.gap };
    server.desktop_input = &host;
    const pair = [_]*Surface{ &fixture.surfaces[0], &fixture.surfaces[3] };
    defer for (pair) |s| c.wl_array_release(&s.serials);
    fixtureBand(true);
    fixtureStyle(4, 0xff00ff00);
    fixtureRadius(10); // Acquired tiles round; only the active pair lease is rectangular.
    defer fixtureRadius(0);
    fixtureButtonsSurface(pair[0]);
    defer fixtureButtonsSurface(null);
    defer fixtureBand(false);
    defer fixtureStyle(4, 0xff00ff00);
    for (pair, [_]usize{ 0, 3 }, 0..) |s, i, position| {
        _ = fixture.attach(i);
        c.tree_commit(s, true);
        s.phase = c.ACKED;
        // The fixture's resource is a real toplevel role slot.
        s.role = s.base;
        s.tile = @intCast(position + 1);
        s.restore = .{ .x = 40, .y = 50, .width = 300, .height = 220 };
        c.window_configure(s);
        try Policy.commit(s, Policy.last(s), false);
    }
    server.full_repaint = true;
    _ = try Policy.frame(server);
    var halves: [2]c.struct_half_placement = @splat(.{});
    for (pair, &halves) |s, *half| try expect(c.window_half_target(s, half, true));
    try expect(halves[0].rim_depth == 2 and halves[1].rim_depth == 6);
    for (pair, halves) |s, half| {
        try expect(s.visual.item.clip != null);
        try expect(s.visual.item.clip.*.radii[0] == 10 + @as(f64, @floatFromInt(half.rim_depth)));
    }
    try expect(halves[0].box.x == 8 and halves[0].box.width == 388 and halves[1].box.x == 404 and halves[1].box.width == 388);
    // The actual rendered Buttons inner edge emits a normal resize edge;
    // the complementary Border rim remains a band command, never resize.
    try expect(fixtureResizeEdges(server, 395, 200) == c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT);
    try expect(bandHit(server, 405, 200) >= 0 and fixtureResizeEdges(server, 405, 200) == 0);

    var desired = [_]Box{ halves[0].box, halves[1].box };
    desired[0].width += 76;
    desired[1].x += 76;
    desired[1].width -= 76;
    const prior = [_]Box{ c.window_bounds(pair[0]), c.window_bounds(pair[1]) };
    for (pair, &halves, desired) |s, *half, outer| {
        try expect(c.window_half_resize(s, half, outer, true));
        const req = Policy.last(s);
        try expect(req.box.x == outer.x + half.rim_depth and req.box.width == outer.width - 2 * half.rim_depth);
        try expect(req.box.y == outer.y + half.rim_depth and req.box.height == outer.height - 2 * half.rim_depth);
        try expect(req.rim.outer + req.rim.band + req.rim.inner == half.rim_depth);
        half.box = outer;
    }
    try expect(fixturePairPublish(server, pair[0], &halves[0], pair[1], &halves[1]));
    const receipt = struct {
        fn check(members: [2]*Surface, expected: [2]Box) !void {
            for (members, expected) |s, outer| {
                var shown: Box = undefined;
                try expect(fixturePairFrame(s, &shown, false));
                try expect(std.meta.eql(shown, outer));
            }
        }
    }.check;
    _ = try Policy.frame(server);
    try receipt(pair, desired);
    try expect(pair[0].visual.item.clip == null and pair[1].visual.item.clip == null);
    // Both desired rims are presented while neither client has ACKed. The
    // acquired bounds are real, untouched and intentionally different.
    try expect(std.meta.eql(c.window_bounds(pair[0]), prior[0]) and std.meta.eql(c.window_bounds(pair[1]), prior[1]));
    var actual_frame: Box = undefined;
    try expect(!fixturePairFrame(pair[0], &actual_frame, true) and !fixturePairFrame(pair[1], &actual_frame, true));
    const pixels = c.pixman_image_get_data(server.output);
    const stride: usize = @intCast(@divTrunc(c.pixman_image_get_stride(server.output), 4));
    // A missing strip is themed; the old shrinking peer is clipped behind
    // it even before the peer commits. Retained outer pixels stay white.
    try expect(pixels[250 * stride + 475] == 0xffffffff);
    try expect(pixels[250 * stride + 525] != 0xffffffff and pixels[250 * stride + 525] != pixels[250 * stride + 562]);
    // A theme's outline stays during the lease: it cuts the fill of the gap,
    // and its ring runs over that fill.
    const at = struct {
        fn pixel(target: *c.struct_server, x: i32, y: i32) u32 {
            const row: usize = @intCast(@divTrunc(y * 5, 4));
            const width: usize = @intCast(@divTrunc(c.pixman_image_get_stride(target.output), 4));
            return c.pixman_image_get_data(target.output)[row * width + @as(usize, @intCast(@divTrunc(x * 5, 4)))];
        }
    }.pixel;
    const notch = .{ .x = desired[0].x + desired[0].width - 20, .y = desired[0].y + 230 };
    const ring_x = desired[0].x + desired[0].width - 41;
    const filled = [_]u32{ at(server, notch.x, notch.y), at(server, ring_x, notch.y) };
    fixtureShape(true);
    server.full_repaint = true;
    _ = try Policy.frame(server);
    try receipt(pair, desired);
    for (pair) |s| try expect(s.visual.item.clip != null and s.visual.item.clip.*.poly_count == 8);
    try expect(at(server, notch.x, notch.y) != filled[0] and at(server, notch.x, notch.y) == at(server, 2, 2));
    // The rings are red and blue here, the fill mostly green.
    try expect(at(server, ring_x, notch.y) >> 8 & 0xff < 0x30 and filled[1] >> 8 & 0xff > 0x60);
    fixtureShape(false);
    server.full_repaint = true;
    _ = try Policy.frame(server);
    try expect(pair[0].visual.item.clip == null and at(server, notch.x, notch.y) == filled[0]);
    var sx: c.wl_fixed_t = 0;
    var sy: c.wl_fixed_t = 0;
    try expect(c.surface_at(server, 420 * 256, 200 * 256, &sx, &sy) == null);
    try expect(c.surface_at(server, 500 * 256, 200 * 256, &sx, &sy) == @as([*c]Surface, pair[1]) and sx == (500 - prior[1].x) * 256);
    // Release the divider while the growing client is still stopped.
    for (pair, &halves, desired) |s, *half, outer| try expect(c.window_half_resize(s, half, outer, false));
    fixturePairSettle(server);
    try Policy.commit(pair[1], Policy.last(pair[1]), false);
    _ = try Policy.frame(server);
    try receipt(pair, desired);
    try expect(fixturePairActive(server) and std.meta.eql(c.window_bounds(pair[0]), prior[0]));
    try expect(fixturePairFrame(pair[1], &actual_frame, true));
    try expect((try Policy.frame(server)).width == 0);
    // An ACK with a blocked acquire still cannot replace retained pixels.
    try Policy.commit(pair[0], Policy.last(pair[0]), true);
    _ = try Policy.frame(server);
    try receipt(pair, desired);
    try expect(fixturePairActive(server) and std.meta.eql(c.window_bounds(pair[0]), prior[0]));
    held = null;
    c.tree_resume(server);
    _ = try Policy.frame(server);
    try receipt(pair, desired);
    try expect(!fixturePairActive(server) and pixels[250 * stride + 525] == 0xffffffff);
    for (pair, &halves, desired) |s, *half, outer| {
        try expect(c.window_half_target(s, half, true) and std.meta.eql(half.box, outer));
        // Both real acquisitions have retired the rectangular lease.
        try expect(s.visual.item.clip != null);
        try expect(s.visual.item.clip.*.radii[0] == 10 + @as(f64, @floatFromInt(half.rim_depth)));
        try expect(s.restore.width == 300 and s.serials.size == 0);
    }
    try expect(halves[1].box.x - (halves[0].box.x + halves[0].box.width) == 8);
    try expect(c.window_bounds(pair[1]).width == 300);
    try expect((try Policy.frame(server)).width == 0);
    // A later movement must clear BOTH staged rims if either peer retires.
    var more = desired;
    more[0].width -= 20;
    more[1].x -= 20;
    more[1].width += 20;
    for (pair, &halves, more) |s, *half, box| {
        try expect(c.window_half_resize(s, half, box, true));
        half.box = box;
    }
    try expect(fixturePairPublish(server, pair[0], &halves[0], pair[1], &halves[1]));
    _ = try Policy.frame(server);
    try receipt(pair, more);
    pair[1].minimized = true;
    _ = try Policy.frame(server);
    try expect(!fixturePairActive(server));
    try expect(fixturePairFrame(pair[0], &actual_frame, true) and std.meta.eql(actual_frame, desired[0]));
}

test "acquired Buttons rim stays painted until the next border configure is acquired" {
    try scaledWindow(.buttons);
}

// Compare independently calculated bilinear coverage at 125% rather than
// treating a resampled device texel as an exact source pixel. A tolerance
// of two channel values covers Pixman fixed-point rounding only.
fn expectColorNear(want: u32, got: u32, tolerance: u32) !void {
    for ([_]u5{ 0, 8, 16, 24 }) |shift| {
        const a: i32 = @intCast((want >> shift) & 255);
        const b: i32 = @intCast((got >> shift) & 255);
        try expect(@abs(a - b) <= tolerance);
    }
}

fn scaledWindow(which: enum { preview, controls, themed_controls, sculpted_controls, maximized, tiled, buttons, reach }) !void {
    const Box = c.struct_rediwm_snap;
    const Policy = struct {
        var wanted: bool = true;
        var pointer_x: f64 = 0.25;
        var pointer_y: f64 = 0.25;
        var window: *Surface = undefined;

        fn enabled(_: ?*anyopaque) callconv(.c) bool {
            return wanted;
        }
        fn candidate(_: [*c]Server, result: [*c]c.struct_edge_snap) callconv(.c) bool {
            return c.window_edge_target(window, pointer_x, pointer_y, result);
        }
        fn frame(server: *Server) !Box {
            c.snap_preview_sync(server);
            c.tree_stack(server);
            try expect(c.render_layout_scene(server));
            c.cull_covered(server);
            server.damage = c.frame_damage(server);
            if (server.damage.width != 0) c.software_frame(server);
            try expect(server.failed == 0);
            return server.damage;
        }
    };
    var fixture: Fixture = .{};
    try fixture.init();
    defer fixture.deinit() catch unreachable;
    const server = &fixture.server;
    c.wl_array_init(&server.draws);
    defer c.wl_array_release(&server.draws);
    c.wl_array_init(&server.draw_history);
    defer c.wl_array_release(&server.draw_history);
    // Actual globally unique scene image revisions, including preview leaf.
    server.scene.*.buffer_damaged = c.image_changed;
    server.scene.*.changed_data = server;
    c.wl_list_init(&server.output_bindings);
    server.head_count = 1;
    server.heads[0].box = .{ .width = 100, .height = 80 };
    server.heads[0].usable = server.heads[0].box;
    server.heads[0].pixels = .{ .width = 125, .height = 100 };
    server.heads[0].mode.identity = 19;
    if (which == .buttons or which == .controls or which == .themed_controls or which == .sculpted_controls or which == .reach) server.heads[0].mode.scale = 150;
    server.logical = server.heads[0].box;
    server.output = c.pixman_image_create_bits(c.PIXMAN_x8r8g8b8, 125, 100, null, 0).?;
    defer _ = c.pixman_image_unref(server.output);
    defer c.snap_preview_finish(server);

    var host: c.struct_desktop_host = .{ .snap_to_edges = Policy.enabled };
    server.desktop_input = &host;
    const surface = &fixture.surfaces[0];
    const image = fixture.attach(0);
    @memset(c.pixman_image_get_data(image)[0..64], 0xffffffff);
    c.tree_commit(surface, true);
    c.rediwm_node_set_position(&surface.tree.*.node, 0, 0);
    surface.phase = c.ACKED;
    surface.window.geometry = .{ .width = 8, .height = 8 };
    Policy.window = surface;
    Policy.wanted = true;
    Policy.pointer_x = 0.25;
    Policy.pointer_y = 0.25;
    server.full_repaint = true;
    _ = try Policy.frame(server);
    const data = c.pixman_image_get_data(server.output);
    const stride: usize = @intCast(@divTrunc(c.pixman_image_get_stride(server.output), 4));
    try expect(data[3 * stride + 3] == 0xffffffff and data[30 * stride + 20] == 0xff000000);
    var sx: c.wl_fixed_t = undefined;
    var sy: c.wl_fixed_t = undefined;
    const at = 3 * 256;
    try expect(c.surface_at(server, at, at, &sx, &sy) == @as([*c]Surface, surface));

    if (which == .reach) {
        fixtureBand(true);
        fixtureStyle(4, 0xff00ff00);
        defer fixtureBand(false);
        c.rediwm_node_set_position(&surface.tree.*.node, 32, 32);
        _ = try Policy.frame(server);
        if (surface.latest) |old| _ = c.pixman_image_unref(old);
        surface.latest = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 40, 40, null, 0).?;
        surface.pending_window.geometry = .{ .width = 40, .height = 40 };
        surface.attached = true;
        surface.geometry_dirty = true;
        c.tree_commit(surface, true);
        _ = try Policy.frame(server);
        // Actual rendered frame: x/y 26..78, all four painted rims.
        // Fractional physical coordinate 25.6 logical is outside the rim.
        try expect(fixtureResizeEdges(server, 25.6, 52) == c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT);
        try expect(fixtureResizeEdges(server, 16, 52) == c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT);
        try expect(fixtureResizeEdges(server, 15.75, 52) == 0);
        try expect(fixtureResizeEdges(server, 25.6, 25.6) == c.XDG_TOPLEVEL_RESIZE_EDGE_TOP_LEFT);
        try expect(bandHit(server, 26.4, 52) >= 0 and fixtureResizeEdges(server, 26.4, 52) == 0);
        try expect(bandHit(server, 36, 52) == -1);
        // A higher real client wins; the identical client underneath the
        // floating frame loses to its invisible reach.
        const cover = &fixture.surfaces[3];
        _ = fixture.attach(3);
        c.tree_commit(cover, true);
        c.rediwm_node_set_position(&cover.tree.*.node, 21, 49);
        _ = try Policy.frame(server);
        try expect(fixtureResizeEdges(server, 25.6, 52) == 0);
        c.rediwm_node_raise_to_top(&surface.tree.*.node);
        _ = try Policy.frame(server);
        try expect(c.surface_at(server, c.wl_fixed_from_double(25.6), 52 * 256, &sx, &sy) == @as([*c]Surface, cover));
        try expect(fixtureResizeEdges(server, 25.6, 52) == c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT);
        try expect(fixtureResizeEdges(server, 15.75, 52) == 0);
        c.rediwm_node_raise_to_top(&cover.tree.*.node);
        _ = try Policy.frame(server);
        try expect(fixtureResizeEdges(server, 25.6, 52) == 0);
        c.rediwm_node_set_enabled(&cover.tree.*.node, false);
        _ = try Policy.frame(server);
        surface.tile = 1;
        try expect(fixtureResizeEdges(server, 25.6, 52) == 0);
        return;
    }
    if (which == .buttons) {
        fixtureBand(true);
        fixtureStyle(0, 0xff00ff00);
        defer fixtureBand(false);
        defer fixtureStyle(4, 0xff00ff00);
        defer c.wl_array_release(&surface.serials);
        const row = 50 * stride;
        surface.maximized = true;
        c.window_configure(surface);
        try commitFixed(surface, 100, 2, false);
        _ = try Policy.frame(server);
        const first = data[row];
        try expect((first >> 16 & 255) > (first & 255));
        try expect(data[row + 4] == 0xffffffff);
        try expect(c.window_bounds(surface).x == 2 and surface.serials.size == 0);
        try expect((try Policy.frame(server)).width == 0);
        // A Buttons frame has resize edges, not an actionable snap band.
        bandClick(server, 0.5, 40, 0.5, true);
        try expect(surface.maximized and surface.serials.size == 0);
        fixtureStyle(8, 0xff00ff00);
        _ = try Policy.frame(server);
        // A configure request is not a committed visual transaction.
        try expect(data[row] == first and c.window_bounds(surface).x == 2);
        try expect(data[row + 4] == 0xffffffff);
        try commitFixed(surface, 100, 10, false);
        _ = try Policy.frame(server);
        try expect(c.window_bounds(surface).x == 10 and data[row + 14] == 0xffffffff);
        try expect((try Policy.frame(server)).width == 0);
        return;
    }

    if (which == .maximized or which == .tiled) {
        defer c.wl_array_release(&surface.serials);
        defer fixtureBand(false);
        defer fixtureStyle(4, 0xff00ff00);
        const w: i32 = if (which == .maximized) 100 else 50;
        const right: usize = if (which == .maximized) 124 else 62;
        const row = 50 * stride;
        surface.maximized = which == .maximized;
        surface.tile = if (which == .tiled) 1 else 0;
        c.window_configure(surface);
        try commitFixed(surface, w, 0, false);
        _ = try Policy.frame(server);
        fixtureBand(true);
        _ = try Policy.frame(server);
        try expect(data[row] == 0xffffffff and data[row + right] == 0xffffffff);
        try commitFixed(surface, w, 6, true);
        _ = try Policy.frame(server);
        try expect(surface.serials.size == 0 and data[row] == 0xffffffff);
        // Queue another size while the first ACK is waiting for acquisition.
        fixtureStyle(6, 0xff00ff00);
        _ = try Policy.frame(server);
        held = null;
        c.tree_resume(server);
        _ = try Policy.frame(server);
        try expect(data[row] == 0xffff0000 and data[row + right] == 0xffff0000 and data[row + 8] == 0xffffffff);
        try commitFixed(surface, w, 8, false);
        _ = try Policy.frame(server);
        try expect(data[row + 7] == 0xff00ff00 and data[row + 10] == 0xffffffff);
        try expectColorNear(0xff00b300, data[row + 8], 2);
        fixtureStyle(6, 0xffffff00);
        _ = try Policy.frame(server);
        try expect(surface.serials.size == 0 and data[row + 7] == 0xffffff00);
        try expectColorNear(0xffb3b300, data[row + 8], 2);
        fixtureBand(false);
        _ = try Policy.frame(server);
        try expect(data[row] == 0xffff0000);
        try commitFixed(surface, w, 0, false);
        _ = try Policy.frame(server);
        try expect(data[row] == 0xffffffff and data[row + right] == 0xffffffff);
        if (which == .tiled) try expect(data[row + right + 1] == 0xff000000);
        try expect((try Policy.frame(server)).width == 0 and surface.serials.size == 0);
        return;
    }
    if (which == .sculpted_controls) {
        fixtureBand(true);
        fixtureStyle(4, 0xff808080);
        fixtureChrome(0, 0xff505050, 0xff505050, 0, 0);
        defer fixtureBand(false);
        defer fixtureStyle(4, 0xff00ff00);
        defer fixtureChrome(0, 0xffff0000, 0xff0000ff, 0, 0);
        defer fixtureHover(0, 0, false);
        defer fixtureSculpt(false);
        c.rediwm_node_set_position(&surface.tree.*.node, 16, 16);
        _ = try Policy.frame(server);
        const row = 25 * stride;
        const old_outer = data[row + 16];
        const old_inner = data[row + 17];
        const old_edge = data[row + 13];
        try expectColorNear(0xff4f4f4f, old_outer, 2);
        try std.testing.expectEqual(@as(u32, 0xff808080), old_inner);
        fixtureSculpt(true);
        _ = try Policy.frame(server);
        // Raised left edge is dark on the outside, bright on the inside.
        try expect((data[row + 16] & 255) < (old_outer & 255));
        try expect((data[row + 17] & 255) > (old_inner & 255));
        const sculpted = data[row + 16];
        const sculpted_inner = data[row + 17];
        try expect(data[row + 20] == 0xffffffff);
        try expect((try Policy.frame(server)).width == 0);
        fixtureHover(12, 20, true);
        try expect(fixtureHoverNeedsFrame(server));
        _ = try Policy.frame(server);
        const lit = data[row + 13];
        try expect((lit >> 16 & 255) > (old_edge >> 16 & 255));
        // Inside edge lies beyond the light depth: inset switches the old
        // raised highlight to shadow, independent of the red edge light.
        try expect((data[row + 17] & 255) < (sculpted_inner & 255));
        try expect(data[row + 20] == 0xffffffff);
        try expect(!fixtureHoverNeedsFrame(server));
        try expect((try Policy.frame(server)).width == 0);
        // Still in the same segment; the retained glow point moves.
        fixtureHover(12, 21, true);
        try expect(fixtureHoverNeedsFrame(server));
        try expect((try Policy.frame(server)).width != 0);
        try expect(!fixtureHoverNeedsFrame(server));
        fixtureHover(12, 21.01, true);
        try expect(!fixtureHoverNeedsFrame(server));
        fixtureHover(0, 0, false);
        _ = try Policy.frame(server);
        try expect(data[row + 13] == old_edge and data[row + 16] == sculpted and data[row + 17] == sculpted_inner);
        try expect((try Policy.frame(server)).width == 0);
        return;
    }
    if (which == .themed_controls) {
        fixtureBand(true);
        fixtureStyle(4, 0x10101010);
        fixtureChrome(0xcc080a0c, 0x18181818, 0, 0x66006600, 0x66000066);
        defer fixtureBand(false);
        defer fixtureStyle(4, 0xff00ff00);
        defer fixtureChrome(0, 0xffff0000, 0xff0000ff, 0, 0);
        defer fixtureHover(0, 0, false);
        c.rediwm_node_set_position(&surface.tree.*.node, 16, 16);
        _ = try Policy.frame(server);
        const row = 25 * stride;
        // 80%-opaque chrome backing with 6%-alpha decoration is visibly
        // stronger than the old 6%-only white over black. The client stays white.
        try std.testing.expectEqual(@as(u32, 0xff17191b), data[row + 17]);
        try expectColorNear(0xff0e1012, data[row + 18], 2);
        try expectColorNear(0xff090b0d, data[row + 15], 2);
        const opposite = data[row + 31];
        try std.testing.expectEqual(@as(u32, 0xffffffff), data[row + 20]);
        try expect(bandHit(server, 12, 20) == 3);
        try expect((try Policy.frame(server)).width == 0);
        try expect(!fixtureHoverNeedsFrame(server));
        fixtureHover(12, 20, true);
        try expect(fixtureHoverNeedsFrame(server));
        try expect((try Policy.frame(server)).width != 0);
        try expect(!fixtureHoverNeedsFrame(server));
        const hovered = data[row + 17];
        try expect((hovered & 0x0000ff00) > (0xff17191b & 0x0000ff00));
        try expect(data[row + 31] == opposite);
        try expect((try Policy.frame(server)).width == 0);
        fixtureHover(12, 20.5, true); // same retained segment
        try expect(!fixtureHoverNeedsFrame(server));
        try expect((try Policy.frame(server)).width == 0);
        fixturePressed(server, 12, 20, true);
        fixtureHover(0, 0, false);
        _ = try Policy.frame(server);
        try expect((data[row + 17] & 0x0000ff00) > (hovered & 0x0000ff00)); // Classic uses stronger pressed ink
        fixturePressed(server, 12, 20, false);
        try expect((try Policy.frame(server)).width != 0);
        try std.testing.expectEqual(@as(u32, 0xff17191b), data[row + 17]);
        // A cancelled/non-primary press or an inactive parent keyboard
        // makes the pointer ineligible while held. Restoring eligibility
        // at the same coordinates must ask for a frame once, not wait
        // for independent pointer motion or render repeatedly.
        fixtureHover(12, 20, true);
        try expect(fixtureHoverNeedsFrame(server));
        _ = try Policy.frame(server);
        try expect(!fixtureHoverNeedsFrame(server));
        fixtureHover(12, 20, false);
        try expect(fixtureHoverNeedsFrame(server));
        _ = try Policy.frame(server);
        try expect(!fixtureHoverNeedsFrame(server));
        fixtureHover(12, 20, true);
        try expect(fixtureHoverNeedsFrame(server));
        _ = try Policy.frame(server);
        try std.testing.expectEqual(hovered, data[row + 17]);
        try expect(!fixtureHoverNeedsFrame(server));
        fixtureHover(0, 0, false);
        _ = try Policy.frame(server);
        // The active slot follows a genuinely acquired maximized configure.
        defer c.wl_array_release(&surface.serials);
        surface.maximized = true;
        c.window_configure(surface);
        try commitFixed(surface, 100, 6, false);
        _ = try Policy.frame(server);
        try expect((data[5 * stride + 62] & 0xff) > (data[5 * stride + 10] & 0xff));
        try expect((try Policy.frame(server)).width == 0);
        // A fully transparent theme still has the explicitly requested alpha.
        fixtureChrome(0, 0x18181818, 0, 0, 0);
        _ = try Policy.frame(server);
        try std.testing.expectEqual(@as(u32, 0xff101010), data[5 * stride + 62]);
        try expect((try Policy.frame(server)).width == 0);
        return;
    }
    if (which == .controls) {
        fixtureBand(true);
        defer fixtureBand(false);
        c.rediwm_node_set_position(&surface.tree.*.node, 16, 16);
        _ = try Policy.frame(server);
        // Classic's inner blue ring precedes its green control band.
        // A quarter-scaled coverage sample need not have full alpha.
        const row = 25 * stride;
        try expectColorNear(0xffee000d, data[row + 13], 2);
        try expect((data[row + 15] & 255) > (data[row + 15] >> 16 & 255));
        try expect(data[row + 17] == 0xff00ff00);
        try expectColorNear(0xff006900, data[row + 18], 2);
        try expect(data[row + 20] == 0xffffffff);
        try expect(bandHit(server, 10, 20) == 3 and bandHit(server, 15.99, 20) == 3 and bandHit(server, 16, 20) == -1);
        try expect(bandHit(server, 10, 10) == 0);
        // The first coordinate just beyond the painted right edge now owns
        // a resize reach, not a band command.
        try expect(fixtureResizeEdges(server, 30, 20) != 0);
        try expect((try Policy.frame(server)).width == 0);
        bandClick(server, 10, 20, 10, false);
        bandClick(server, 10, 20, 26, true);
        try expect(surface.serials.size == 0);
        defer c.wl_array_release(&surface.serials);
        bandClick(server, 10, 20, 10, true);
        try expect(surface.tile != 0 and surface.serials.size == @sizeOf(c.struct_window_configure));
        const entries: [*]c.struct_window_configure = @ptrCast(@alignCast(surface.serials.data.?));
        try expect(std.meta.eql(entries[0].box, @as(Box, .{ .x = 6, .y = 6, .width = 38, .height = 68 })));
        bandClick(server, 10, 20, 10, true);
        try expect(surface.tile == 0 and surface.serials.size == 2 * @sizeOf(c.struct_window_configure));
        const restored_entries: [*]c.struct_window_configure = @ptrCast(@alignCast(surface.serials.data.?));
        try expect(std.meta.eql(restored_entries[1].box, c.window_bounds(surface)));
        surface.fullscreen = true;
        _ = try Policy.frame(server);
        try expect(bandHit(server, 10, 20) == -1 and data[25 * stride + 16] == 0xff000000);
        return;
    }

    server.snap_preview_target = Policy.candidate;
    const first = try Policy.frame(server);
    try expect(std.meta.eql(first, @as(Box, .{ .width = 63, .height = 50 })));
    try expect(server.snap_preview.kind == 4 and server.snap_preview.output_id == 19);
    const view = server.snap_preview_view;
    try expect(view != null and view.*.surface == null and view.*.buffer.*.node.enabled);
    const pixel = view.*.buffer.*.image;
    try expect(c.pixman_image_get_width(pixel) == 1 and c.pixman_image_get_height(pixel) == 1);
    try expect(data[3 * stride + 3] == 0xffd7faf4 and data[30 * stride + 20] == 0xff183b35);
    try expect(data[49 * stride + 62] == 0xff183b35 and data[50 * stride + 62] == 0xff000000 and data[49 * stride + 63] == 0xff000000);
    try expect(c.surface_at(server, at, at, &sx, &sy) == @as([*c]Surface, surface));
    try expect((try Policy.frame(server)).width == 0 and server.snap_preview_view == view and view.*.buffer.*.image == pixel);

    fixtureAccent(true);
    defer fixtureAccent(false);
    try expect((try Policy.frame(server)).width == 63);
    try expect(data[30 * stride + 20] == 0xff290000 and data[49 * stride + 62] == 0xff9e0000);
    try expect(c.surface_at(server, 256, 256, &sx, &sy) == @as([*c]Surface, surface));
    try expect((try Policy.frame(server)).width == 0);
    fixtureAccent(false);
    _ = try Policy.frame(server);
    const restored = view.*.buffer.*.image;

    // Only the old and new target areas require repair when moving to a
    // different corner, with the same 1x1 immutable backing image.
    Policy.pointer_y = 79.5;
    const second = try Policy.frame(server);
    try expect(std.meta.eql(second, @as(Box, .{ .width = 63, .height = 100 })));
    try expect(view.*.buffer.*.image == restored and data[3 * stride + 3] == 0xffffffff and data[70 * stride + 20] == 0xff183b35);
    Policy.wanted = false;
    const hidden = try Policy.frame(server);
    try expect(std.meta.eql(hidden, @as(Box, .{ .y = 50, .width = 63, .height = 50 })));
    try expect(server.snap_preview.kind == 0 and !view.*.buffer.*.node.enabled and data[70 * stride + 20] == 0xff000000);
    try expect((try Policy.frame(server)).width == 0);

    Policy.wanted = true;
    _ = try Policy.frame(server);
    server.locker = @ptrCast(&fixture);
    c.snap_preview_sync(server);
    c.tree_stack(server);
    try expect(server.snap_preview.kind == 0 and c.wl_list_empty(&server.stack) != 0);
    server.locker = null;
    _ = try Policy.frame(server);
    server.head_count = 0;
    c.snap_preview_sync(server);
    try expect(server.snap_preview.kind == 0 and !view.*.buffer.*.node.enabled);
    server.head_count = 1;
    server.snap_preview_target = null; // seat retirement
    _ = try Policy.frame(server);
    try expect(server.snap_preview.kind == 0 and !view.*.buffer.*.node.enabled);
    c.snap_preview_finish(server);
    c.tree_stack(server);
    try expect(server.snap_preview_view == null and server.snap_preview.kind == 0);
    try expect(c.surface_at(server, at, at, &sx, &sy) == @as([*c]Surface, surface));
}

test "a new window takes the keyboard like in Classic, but not from a game" {
    const Case = enum { newcomer, held_key, held_button, other_grant, reopened, no_focus, behind_game, asked_in_game, just_opened_game, own_window_of_x11_game, other_x11_window };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("{t}\n", .{case});
        var fixture: Fixture = .{};
        try fixture.init();
        const server = &fixture.server;
        const front = &fixture.surfaces[0];
        const new = &fixture.surfaces[3];
        var seat: c.struct_seat = .{ .server = server, .active = true, .keymap = 0 };
        var host: c.struct_desktop_host = .{};
        server.desktop_input = &host;
        server.seat = &seat;
        defer server.seat = null;
        _ = fixture.attach(0);
        c.tree_commit(front, true);
        try expect(server.pending_focus == front.map_id);
        server.pending_focus = 0;
        server.map_focus = 0;
        seat.selected = front;
        seat.focus = front;
        switch (case) {
            .newcomer => {},
            // Keys and buttons that are down follow the focus, as in Classic.
            .held_key => seat.keys.size = @sizeOf(u32),
            .held_button => seat.buttons = 1,
            .other_grant => server.pending_focus = front.map_id,
            .reopened => {
                _ = fixture.attach(3);
                c.tree_commit(new, true);
                c.window_raise(front);
                server.pending_focus = 0;
                server.map_focus = 0;
                new.map_id = 0;
            },
            .no_focus => new.open_focus_rule = c.DESKTOP_RULE_NO_FOCUS,
            .behind_game => front.fullscreen = true,
            // Both opened before the seat looked: the game is not selected yet.
            .just_opened_game => {
                front.fullscreen = true;
                server.pending_focus = front.map_id;
                seat.selected = null;
                seat.focus = null;
            },
            .asked_in_game => {
                front.fullscreen = true;
                new.open_focus_rule = c.DESKTOP_RULE_FOCUS;
            },
            .own_window_of_x11_game, .other_x11_window => {
                front.fullscreen = true;
                for ([_]*Surface{ front, new }) |surface| {
                    surface.xwindow = @ptrCast(&fixture);
                    surface.x_pid = 7;
                }
                if (case == .other_x11_window) new.x_pid = 8;
            },
        }
        // Without a rule, the last one made is on top.
        if (case != .reopened) c.rediwm_node_raise_to_top(&new.tree.*.node);
        _ = fixture.attach(3);
        c.tree_commit(new, true);
        try std.testing.expectEqual(if (server.pending_focus == new.map_id) new.map_id else 0, server.map_focus);
        const waits = case == .no_focus or case == .behind_game or case == .just_opened_game or case == .other_x11_window;
        try std.testing.expectEqual(if (case == .just_opened_game) front.map_id else if (waits) @as(u64, 0) else new.map_id, server.pending_focus);
        // What waits is below, what has the keyboard is on top.
        const list: *c.struct_wl_list = &front.tree.*.node.parent.*.children;
        var on_top: ?*Surface = null;
        var link: *c.struct_wl_list = list.next;
        while (link != list) : (link = link.next) {
            const node: *c.struct_rediwm_node = @fieldParentPtr("link", link);
            for ([_]*Surface{ front, new }) |surface| if (node == &surface.tree.*.node) {
                on_top = surface;
            };
        }
        try expect(on_top == if (waits) front else new);
        for ([_]*Surface{ front, new }) |surface| surface.xwindow = null;
        server.seat = null;
        try fixture.deinit();
    }
}

extern fn fixtureRadius(value: f32) void;
extern fn fixtureShape(enabled: bool) void;

test "125 percent native rim joins the actual CSD rounded contour without covering client alpha" {
    const Policy = struct {
        fn frame(server: *Server) !c.struct_rediwm_snap {
            c.tree_stack(server);
            try expect(c.render_layout_scene(server));
            c.cull_covered(server);
            server.damage = c.frame_damage(server);
            if (server.damage.width != 0) c.software_frame(server);
            try expect(server.failed == 0);
            return server.damage;
        }
        fn at(server: *Server, x: usize, y: usize) u32 {
            const stride: usize = @intCast(@divTrunc(c.pixman_image_get_stride(server.output), 4));
            return c.pixman_image_get_data(server.output)[y * stride + x];
        }
    };
    var fixture: Fixture = .{};
    try fixture.init();
    defer fixture.deinit() catch unreachable;
    const server = &fixture.server;
    c.wl_array_init(&server.draws);
    defer c.wl_array_release(&server.draws);
    c.wl_array_init(&server.draw_history);
    defer c.wl_array_release(&server.draw_history);
    server.scene.*.buffer_damaged = c.image_changed;
    server.scene.*.changed_data = server;
    c.wl_list_init(&server.output_bindings);
    server.head_count = 1;
    server.heads[0].box = .{ .width = 100, .height = 80 };
    server.heads[0].usable = server.heads[0].box;
    server.heads[0].pixels = .{ .width = 125, .height = 100 };
    server.heads[0].mode.identity = 19;
    server.heads[0].mode.scale = 150;
    server.logical = server.heads[0].box;
    server.output = c.pixman_image_create_bits(c.PIXMAN_x8r8g8b8, 125, 100, null, 0).?;
    defer _ = c.pixman_image_unref(server.output);
    // An actual opaque scene leaf behind the window. Culling must preserve
    // its color at every clipped pixel, not reveal black or stale pixels.
    var back: c.struct_scene_view = .{};
    back.buffer = c.rediwm_buffer_create_bound(&server.scene.*.tree, null, null).?;
    back.buffer.*.node.data = &back;
    const blue = c.pixman_image_create_bits(c.PIXMAN_x8r8g8b8, 100, 80, null, 0).?;
    @memset(c.pixman_image_get_data(blue)[0..8000], 0xff123456);
    c.replace_image(&back, blue);
    _ = c.pixman_image_unref(blue);
    c.rediwm_buffer_set_dest_size(back.buffer, 100, 80);
    c.rediwm_node_lower_to_bottom(&back.buffer.*.node);

    fixtureBand(true);
    fixtureStyle(4, 0xff00ff00);
    fixtureRadius(14);
    fixtureChrome(0xff303030, 0xffff0000, 0xff0000ff, 0, 0);
    defer {
        fixtureRadius(0);
        fixtureBand(false);
        fixtureStyle(4, 0xff00ff00);
        fixtureChrome(0, 0xffff0000, 0xff0000ff, 0, 0);
    }
    const surface = &fixture.surfaces[0];
    defer c.wl_array_release(&surface.serials);
    const im = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 40, 40, null, 0).?;
    const pixels = c.pixman_image_get_data(im);
    // Editor uses the configured radius when painting its own CSD.
    for (0..40) |yy| for (0..40) |xx| {
        const x = @as(f64, @floatFromInt(xx)) + 0.5;
        const y = @as(f64, @floatFromInt(yy)) + 0.5;
        const dx = @max(0, @abs(x - 20) - 6);
        const dy = @max(0, @abs(y - 20) - 6);
        pixels[yy * 40 + xx] = if (dx * dx + dy * dy <= 14 * 14) 0xffffffff else 0;
    };
    for (18..24) |yy| @memset(pixels[yy * 40 + 18 ..][0..6], 0);
    surface.latest = im;
    surface.attached = true;
    surface.geometry_dirty = true;
    surface.pending_window.geometry = .{ .width = 40, .height = 40 };
    c.tree_commit(surface, true);
    surface.phase = c.ACKED;
    c.rediwm_node_set_position(&surface.tree.*.node, 20, 20);
    server.full_repaint = true;
    _ = try Policy.frame(server);
    // The old four depth-only strips did not own this pixel (inside
    // rectangular client bounds, outside the client's circular contour).
    const wedge = Policy.at(server, 26, 26);
    try expect(wedge != 0xff123456 and wedge != 0xffffffff);
    try expect(Policy.at(server, 18, 18) == 0xff123456);
    try expect(Policy.at(server, 50, 50) == 0xff123456);
    try expect(Policy.at(server, 45, 40) == 0xffffffff);
    var sx: c.wl_fixed_t = undefined;
    var sy: c.wl_fixed_t = undefined;
    try expect(c.surface_at(server, 36 * 256, 32 * 256, &sx, &sy) == surface);
    try expect((try Policy.frame(server)).width == 0);

    // Change only the background twice at each phase: a straight opaque
    // rim's last device pixel must be identical with both backgrounds.
    // The genuine client alpha hole must still reveal the new background.
    for (0..4) |phase| {
        const y: i32 = 20 + @as(i32, @intCast(phase));
        c.rediwm_node_set_position(&surface.tree.*.node, 20, y);
        const client = c.window_bounds(surface);
        const target = c.output_pixels(&server.heads[0], client);
        const sample_x: usize = @intCast(target.x + @divTrunc(target.width, 2));
        const sample_y: usize = @intCast(target.y - 1);
        var before: u32 = 0;
        for ([_]u32{ 0xff123456, 0xffefc9a3 }, 0..) |color, i| {
            const next_background = c.pixman_image_create_bits(c.PIXMAN_x8r8g8b8, 100, 80, null, 0).?;
            @memset(c.pixman_image_get_data(next_background)[0..8000], color);
            c.replace_image(&back, next_background);
            _ = c.pixman_image_unref(next_background);
            server.full_repaint = true;
            _ = try Policy.frame(server);
            const current = Policy.at(server, sample_x, sample_y);
            if (i == 0) before = current else try expect(current == before);
            try expect(Policy.at(server, sample_x, @intCast(target.y + @divTrunc(target.height, 2))) == color);
        }
        try expect((try Policy.frame(server)).width == 0);
    }
}

test "floating frame, client and subsurface share rounded pixel coverage, input and damage" {
    const Policy = struct {
        fn frame(server: *Server) !c.struct_rediwm_snap {
            c.tree_stack(server);
            try expect(c.render_layout_scene(server));
            c.cull_covered(server);
            server.damage = c.frame_damage(server);
            if (server.damage.width != 0) c.software_frame(server);
            try expect(server.failed == 0);
            return server.damage;
        }
        fn at(server: *Server, x: usize, y: usize) u32 {
            const stride: usize = @intCast(@divTrunc(c.pixman_image_get_stride(server.output), 4));
            return c.pixman_image_get_data(server.output)[y * stride + x];
        }
    };
    var fixture: Fixture = .{};
    try fixture.init();
    defer fixture.deinit() catch unreachable;
    const server = &fixture.server;
    c.wl_array_init(&server.draws);
    defer c.wl_array_release(&server.draws);
    c.wl_array_init(&server.draw_history);
    defer c.wl_array_release(&server.draw_history);
    server.scene.*.buffer_damaged = c.image_changed;
    server.scene.*.changed_data = server;
    c.wl_list_init(&server.output_bindings);
    server.head_count = 1;
    server.heads[0].box = .{ .width = 100, .height = 80 };
    server.heads[0].usable = server.heads[0].box;
    server.heads[0].pixels = .{ .width = 125, .height = 100 };
    server.heads[0].mode.identity = 19;
    server.heads[0].mode.scale = 150;
    server.logical = server.heads[0].box;
    server.output = c.pixman_image_create_bits(c.PIXMAN_x8r8g8b8, 125, 100, null, 0).?;
    defer _ = c.pixman_image_unref(server.output);
    // An actual opaque scene leaf behind the window. Culling must preserve
    // its color at every clipped pixel, not reveal black or stale pixels.
    var back: c.struct_scene_view = .{};
    back.buffer = c.rediwm_buffer_create_bound(&server.scene.*.tree, null, null).?;
    back.buffer.*.node.data = &back;
    const blue = c.pixman_image_create_bits(c.PIXMAN_x8r8g8b8, 100, 80, null, 0).?;
    @memset(c.pixman_image_get_data(blue)[0..8000], 0xff123456);
    c.replace_image(&back, blue);
    _ = c.pixman_image_unref(blue);
    c.rediwm_buffer_set_dest_size(back.buffer, 100, 80);
    c.rediwm_node_lower_to_bottom(&back.buffer.*.node);

    fixtureBand(true);
    fixtureStyle(0, 0xff00ff00);
    fixtureRadius(10);
    defer {
        fixtureRadius(0);
        fixtureBand(false);
        fixtureStyle(4, 0xff00ff00);
    }
    const surface = &fixture.surfaces[0];
    defer c.wl_array_release(&surface.serials);
    const im = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 40, 40, null, 0).?;
    const pixels = c.pixman_image_get_data(im);
    @memset(pixels[0..1600], 0xffffffff);
    // A genuine client alpha hole well inside the shape stays transparent;
    // no synthesized wallpaper-coloured or opaque chrome patch.
    for (18..26) |y| @memset(pixels[y * 40 + 18 ..][0..8], 0);
    surface.latest = im;
    surface.attached = true;
    surface.geometry_dirty = true;
    surface.pending_window.geometry = .{ .width = 40, .height = 40 };
    c.tree_commit(surface, true);
    surface.phase = c.ACKED;
    c.rediwm_node_set_position(&surface.tree.*.node, 20, 20);
    // A real attached subsurface shares the parent's clip.
    const child = fixture.child(1, 0);
    child.set_position.?(null, &slots[5].resource, 0, 0);
    const child_image = fixture.attach(1);
    @memset(c.pixman_image_get_data(child_image)[0..64], 0xffff0000);
    c.tree_commit(&fixture.surfaces[1], true);
    c.tree_commit(surface, true);
    server.full_repaint = true;
    _ = try Policy.frame(server);
    try expect(Policy.at(server, 23, 23) == 0xff123456); // outside rounded rim
    try expect(Policy.at(server, 25, 25) == 0xff123456); // outside rounded client + child
    try expect(Policy.at(server, 33, 33) == 0xffff0000); // inside: child preserved
    try expect(Policy.at(server, 45, 40) == 0xffffffff); // inside: client preserved
    try expect(Policy.at(server, 51, 51) == 0xff123456); // genuine alpha stays transparent
    var sx: c.wl_fixed_t = undefined;
    var sy: c.wl_fixed_t = undefined;
    try expect(c.scene_view_at(server, 20 * 256, 20 * 256, &sx, &sy) == &back);
    try expect(c.surface_at(server, 27 * 256, 27 * 256, &sx, &sy) == &fixture.surfaces[1]);
    try expect((try Policy.frame(server)).width == 0);
    // A tile request is not an acquired buffer. Keep the floating contour
    // until the matching client ACK and commit actually arrive.
    surface.role = surface.base;
    surface.restore = c.window_bounds(surface);
    surface.tile = 1;
    c.window_configure(surface);
    try expect(surface.serials.size >= @sizeOf(c.struct_window_configure));
    try expect((try Policy.frame(server)).width == 0);
    try expect(Policy.at(server, 23, 23) == 0xff123456);
    // Radius-only theme change (without buffer replacement) must damage the
    // old contour and clear both paint and hit restrictions immediately.
    fixtureRadius(0);
    try expect((try Policy.frame(server)).width > 0);
    try expect(Policy.at(server, 23, 23) != 0xff123456);
    try expect(Policy.at(server, 25, 25) == 0xffff0000);
    try expect(c.surface_at(server, 20 * 256, 20 * 256, &sx, &sy) == &fixture.surfaces[1]);
    try expect((try Policy.frame(server)).width == 0);
    fixtureRadius(10);
    _ = try Policy.frame(server);
    try expect(surface.visual.item.clip != null);
    const Acquired = struct {
        fn commitLatest(s: *Surface) !void {
            const entries: [*]const c.struct_window_configure = @ptrCast(@alignCast(s.serials.data.?));
            const req = entries[s.serials.size / @sizeOf(c.struct_window_configure) - 1];
            try expect(c.window_take_configure(s, req.serial));
            if (s.latest) |old| _ = c.pixman_image_unref(old);
            const image = c.pixman_image_create_bits(c.PIXMAN_x8r8g8b8, req.box.width, req.box.height, null, 0).?;
            @memset(c.pixman_image_get_data(image)[0..@intCast(req.box.width * req.box.height)], 0xffffffff);
            s.latest = image;
            s.pending_window.geometry = .{ .width = req.box.width, .height = req.box.height };
            s.attached = true;
            s.geometry_dirty = true;
            c.tree_commit(s, true);
        }
        fn rounded(s: *Surface, child_surface: *Surface, compositor: *Server) !void {
            try expect(s.window.ack.rim.fixed and s.window.ack.tiled_edges != 0);
            try expect(s.visual.item.clip != null and child_surface.visual.item.clip == s.visual.item.clip);
            try expect(s.visual.item.clip.*.radii[0] == 12); // radius 10 + Buttons rim depth 2
            var frame: c.struct_rediwm_snap = undefined;
            try expect(fixturePairFrame(s, &frame, true));
            // A device pixel inside the rectangular box but outside the
            // outer curve must show the actual underlying scene at 125%.
            const x: usize = @intCast(@divTrunc(frame.x * 5, 4) + 1);
            const y: usize = @intCast(@divTrunc(frame.y * 5, 4) + 1);
            try expect(Policy.at(compositor, x, y) == 0xff123456);
        }
    };
    try Acquired.commitLatest(surface); // left half
    _ = try Policy.frame(server);
    try Acquired.rounded(surface, &fixture.surfaces[1], server);
    surface.tile = 3; // upper-left quarter
    c.window_configure(surface);
    try Acquired.commitLatest(surface);
    _ = try Policy.frame(server);
    try Acquired.rounded(surface, &fixture.surfaces[1], server);

    surface.tile = 0;
    surface.automatic_box = .{ .x = 8, .y = 8, .width = 52, .height = 55 };
    surface.automatic_edges = c.XDG_TOPLEVEL_RESIZE_EDGE_TOP | c.XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM | c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT | c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT;
    c.window_configure(surface);
    try Acquired.commitLatest(surface);
    _ = try Policy.frame(server);
    try Acquired.rounded(surface, &fixture.surfaces[1], server);

    surface.automatic_box = .{};
    surface.automatic_edges = 0;
    surface.maximized = true;
    c.window_configure(surface);
    try Acquired.commitLatest(surface);
    _ = try Policy.frame(server);
    // Maximized frames follow the theme radius, including descendants.
    try expect(surface.window.ack.state == c.XDG_TOPLEVEL_STATE_MAXIMIZED);
    try expect(surface.visual.item.clip != null and fixture.surfaces[1].visual.item.clip == surface.visual.item.clip);
    try expect(surface.visual.item.clip.*.radii[0] == 12);
    // Square changes the existing maximized contour without another configure.
    fixtureRadius(0);
    try expect((try Policy.frame(server)).width > 0);
    try expect(surface.window.ack.state == c.XDG_TOPLEVEL_STATE_MAXIMIZED and surface.visual.item.clip == null and fixture.surfaces[1].visual.item.clip == null);
    fixtureRadius(10);
    try expect((try Policy.frame(server)).width > 0);
    try expect(surface.visual.item.clip != null and fixture.surfaces[1].visual.item.clip == surface.visual.item.clip);

    surface.maximized = false;
    surface.fullscreen = true;
    c.window_configure(surface);
    try Acquired.commitLatest(surface);
    _ = try Policy.frame(server);
    try expect(surface.window.ack.state == c.XDG_TOPLEVEL_STATE_FULLSCREEN and surface.visual.item.clip == null and fixture.surfaces[1].visual.item.clip == null);
}

test "flat shared sector clips upright packed scene pixels, hit and retained damage" {
    const Policy = struct {
        fn frame(server: *Server) !c.struct_rediwm_snap {
            c.tree_stack(server);
            try expect(c.render_layout_scene(server));
            c.cull_covered(server);
            server.damage = c.frame_damage(server);
            if (server.damage.width != 0) c.software_frame(server);
            try expect(server.failed == 0);
            return server.damage;
        }
        fn at(server: *Server, x: usize, y: usize) u32 {
            const stride: usize = @intCast(@divTrunc(c.pixman_image_get_stride(server.output), 4));
            return c.pixman_image_get_data(server.output)[y * stride + x];
        }
    };
    var fixture: Fixture = .{};
    try fixture.init();
    defer fixture.deinit() catch unreachable;
    const server = &fixture.server;
    c.wl_array_init(&server.draws);
    defer c.wl_array_release(&server.draws);
    c.wl_array_init(&server.draw_history);
    defer c.wl_array_release(&server.draw_history);
    server.scene.*.buffer_damaged = c.image_changed;
    server.scene.*.changed_data = server;
    c.wl_list_init(&server.output_bindings);
    server.head_count = 1;
    server.heads[0].box = .{ .x = -20, .y = 10, .width = 80, .height = 80 };
    server.heads[0].usable = server.heads[0].box;
    server.heads[0].pixels = .{ .x = 7, .width = 100, .height = 100 };
    server.heads[0].mode.identity = 9;
    server.heads[0].mode.scale = 150;
    // In native composition the upright packed head already uses rotated mode spans.
    server.heads[0].mode.transform = c.WL_OUTPUT_TRANSFORM_90;
    server.logical = server.heads[0].box;
    server.output = c.pixman_image_create_bits(c.PIXMAN_x8r8g8b8, 107, 100, null, 0).?;
    defer _ = c.pixman_image_unref(server.output);

    var back: c.struct_scene_view = .{};
    back.buffer = c.rediwm_buffer_create_bound(&server.scene.*.tree, null, null).?;
    back.buffer.*.node.data = &back;
    const blue = c.pixman_image_create_bits(c.PIXMAN_x8r8g8b8, 80, 80, null, 0).?;
    @memset(c.pixman_image_get_data(blue)[0..6400], 0xff123456);
    c.replace_image(&back, blue);
    _ = c.pixman_image_unref(blue);
    c.rediwm_buffer_set_dest_size(back.buffer, 80, 80);
    c.rediwm_node_set_position(&back.buffer.*.node, -20, 10);
    c.rediwm_node_lower_to_bottom(&back.buffer.*.node);

    var front: c.struct_scene_view = .{};
    front.buffer = c.rediwm_buffer_create_bound(&server.scene.*.tree, null, null).?;
    front.buffer.*.node.data = &front;
    const red = c.pixman_image_create_bits(c.PIXMAN_x8r8g8b8, 60, 60, null, 0).?;
    @memset(c.pixman_image_get_data(red)[0..3600], 0xffee2200);
    c.replace_image(&front, red);
    _ = c.pixman_image_unref(red);
    c.rediwm_buffer_set_dest_size(front.buffer, 60, 60);
    c.rediwm_node_set_position(&front.buffer.*.node, -10, 20);
    var spec: c.struct_rediwm_clip_spec = .{ .width = 60, .height = 60, .sector = .{
        .center = .{ 30, 30 },
        .radii = .{ 10, 25 },
        .axis = .{ 0, -1 },
        .half_angle = .{ 0.8, 0.6 },
    } };
    var clip = c.rediwm_clip_resolve(.{ .scale = 1 }, -10, 20, &spec);
    front.shell_clip = &clip;
    defer front.shell_clip = null;
    server.full_repaint = true;
    _ = try Policy.frame(server);
    // At 125% upright packed coordinates center=(57,50), ring above.
    try expect(Policy.at(server, 57, 27) == 0xffee2200);
    try expect(Policy.at(server, 57, 50) == 0xff123456); // hub hole
    try expect(Policy.at(server, 57, 73) == 0xff123456); // wrong side
    var sx: c.wl_fixed_t = undefined;
    var sy: c.wl_fixed_t = undefined;
    try expect(c.scene_view_at(server, 20 * 256, 31 * 256, &sx, &sy) == &front);
    try expect(c.scene_view_at(server, 20 * 256, 50 * 256, &sx, &sy) == &back);
    try expect((try Policy.frame(server)).width == 0);
    // Same image and box, new axis: old and new coverage must be damaged.
    spec.sector.axis = .{ 0, 1 };
    clip = c.rediwm_clip_resolve(.{ .scale = 1 }, -10, 20, &spec);
    try expect((try Policy.frame(server)).width > 0);
    try expect(Policy.at(server, 57, 27) == 0xff123456);
    try expect(Policy.at(server, 57, 73) == 0xffee2200);
    try expect((try Policy.frame(server)).width == 0);
    // Freeze the two real clipped draws for the post-layout fallback below.
    const Draw = c.struct_scene_draw;
    try expect(server.draws.size == 2 * @sizeOf(Draw));
    const applied: [*]const Draw = @ptrCast(@alignCast(server.draws.data));
    var replay = applied[0..2].*;
    try expect(replay[0].view == &back and replay[1].view == &front);

    // Classic requires the POLY programs. Pixman has flat coverage only.
    // Neither the polar bounding rectangle nor its former hit may survive.
    spec.sector_texture_height = 60;
    clip = c.rediwm_clip_resolve(.{ .scale = 1 }, -10, 20, &spec);
    try expect((try Policy.frame(server)).width > 0);
    try expect(Policy.at(server, 57, 73) == 0xff123456);
    try expect(c.scene_view_at(server, 20 * 256, 68 * 256, &sx, &sy) == &back);

    // Exercise the retained preview path as well as the ordinary leaf.
    // Keep the source identity valid, so it cannot hide a missing guard.
    var source: Surface = .{};
    source.visual.buffer = front.buffer;
    c.pixman_transform_init_identity(&source.source_matrix);
    front.preview_layer = true;
    front.preview_source = &source;
    defer {
        front.preview_source = null;
        front.preview_layer = false;
    }
    c.pixman_transform_init_identity(&front.preview_matrix);
    spec.border = 2;
    spec.border_color = .{ 0, 0.5, 0, 0.5 };
    clip = c.rediwm_clip_resolve(.{ .scale = 1 }, -10, 20, &spec);
    server.full_repaint = true;
    _ = try Policy.frame(server);
    try expect(server.draws.size == @sizeOf(Draw));
    try expect(Policy.at(server, 57, 73) == 0xff123456);
    try expect((try Policy.frame(server)).width == 0);

    // A GPU failure can hand software_frame an already built draw list.
    // First prove the same retained image draws red with a flat clip.
    const saved = server.draws;
    defer server.draws = saved;
    server.draws = .{ .data = &replay, .size = @sizeOf(@TypeOf(replay)), .alloc = @sizeOf(@TypeOf(replay)) };
    server.damage = .{ .x = 49, .y = 66, .width = 16, .height = 12 };
    const pixels = c.pixman_image_get_data(server.output);
    const pitch: usize = @intCast(@divTrunc(c.pixman_image_get_stride(server.output), 4));
    pixels[73 * pitch + 48] = 0xff987654;
    c.software_frame(server);
    try expect(server.failed == 0 and Policy.at(server, 57, 73) == 0xffee2200);
    for ([_][2]f32{ .{ 75, 0 }, .{ 0, 3 }, .{ 75, 3 } }) |params| {
        replay[1].frame_clip.sector_height = params[0];
        replay[1].frame_clip.sector_border = params[1];
        replay[1].frame_clip.sector_color = spec.border_color;
        pixels[73 * pitch + 57] = 0xffee2200;
        c.software_frame(server);
        try expect(server.failed == 0);
        for (66..78) |y| {
            for (49..65) |x| try expect(Policy.at(server, x, y) == 0xff123456);
        }
        try expect(Policy.at(server, 48, 73) == 0xff987654);
    }
}

test "new windows open where Classic puts them: cascade, owner, rules and covers" {
    const Box = c.struct_rediwm_snap;
    const Rules = struct {
        fn open(_: ?*anyopaque, app_id: [*c]const u8, _: [*c]const u8, _: bool, out: [*c]c.struct_window_open_rules) callconv(.c) void {
            if (app_id == null) return;
            @memcpy(out.*.output[0..4], "DP-2");
            if (app_id[0] == 'F' or app_id[0] == 'M') {
                if (app_id[0] == 'F') out.*.fullscreen = 1 else out.*.maximized = 1;
                out.*.width = 300;
                out.*.height = 180;
                out.*.center = app_id[1] == 'c';
                out.*.has_x = true;
                out.*.has_y = true;
                out.*.x = 21;
                out.*.y = 37;
            } else if (app_id[0] == 'm') {
                out.*.maximized = 1;
            } else {
                out.*.center = true;
                out.*.width = 300;
            }
        }
    };
    const host: c.struct_desktop_host = .{ .window_open_rules = Rules.open };
    const Case = struct {
        fixture: Fixture = .{},

        fn init(self: *@This(), with: ?*const c.struct_desktop_host) !void {
            try self.fixture.init();
            const server = &self.fixture.server;
            server.desktop_input = with;
            server.head_count = 2;
            server.heads[0].box = .{ .width = 800, .height = 600 };
            server.heads[0].usable = .{ .y = 40, .width = 800, .height = 560 };
            server.heads[1].index = 1;
            server.heads[1].box = .{ .x = 800, .width = 640, .height = 480 };
            @memcpy(server.heads[1].mode.name[0..4], "DP-2");
        }
        // First commit, configure, ack, then the first buffer.
        fn map(self: *@This(), i: usize) !Box {
            const surface = &self.fixture.surfaces[i];
            surface.top = surface.base;
            surface.role = surface.base;
            test_window_open(surface);
            const entries: [*]const c.struct_window_configure = @ptrCast(@alignCast(surface.serials.data.?));
            const asked = entries[0].box;
            try expect(c.window_take_configure(surface, entries[0].serial));
            _ = self.fixture.attach(i);
            c.tree_commit(surface, true);
            return asked;
        }
        fn at(self: *@This(), i: usize, x: i32, y: i32) !void {
            const node = &self.fixture.surfaces[i].tree.*.node;
            try std.testing.expectEqual([2]i32{ x, y }, [2]i32{ node.x, node.y });
        }
        fn deinit(self: *@This()) !void {
            for (&self.fixture.surfaces) |*surface| c.wl_array_release(&surface.serials);
            self.fixture.server.head_count = 0;
            try self.fixture.deinit();
        }
    };
    {
        var case: Case = .{};
        try case.init(&host);
        const surfaces = &case.fixture.surfaces;
        try std.testing.expectEqual(Box{}, try case.map(0));
        try case.at(0, 50, 90);
        _ = try case.map(3);
        try case.at(3, 80, 120);
        // Only a modal dialog is centered on its owner.
        surfaces[1].top = surfaces[1].base;
        try expect(c.window_set_owner(&surfaces[1], &surfaces[0]));
        _ = try case.map(1);
        try case.at(1, 80, 120);
        surfaces[2].top = surfaces[2].base;
        surfaces[2].modal = true;
        surfaces[0].window.geometry = .{ .width = 108, .height = 58 };
        try expect(c.window_set_owner(&surfaces[2], &surfaces[0]));
        _ = try case.map(2);
        try case.at(2, 100, 115);
        try case.deinit();
    }
    {
        var case: Case = .{};
        try case.init(&host);
        const surfaces = &case.fixture.surfaces;
        var centered = "center".*;
        var maximized = "maximized".*;
        surfaces[0].app_id = &centered;
        surfaces[3].app_id = &maximized;
        try std.testing.expectEqual(Box{ .width = 300 }, try case.map(0));
        // Centered by the size the client took, not the one it was asked for.
        try case.at(0, 800 + 316, 236);
        try expect(surfaces[0].restore.width == 0);
        try std.testing.expectEqual(Box{ .x = 800, .width = 640, .height = 480 }, try case.map(3));
        try case.at(3, 800, 0);
        try expect(surfaces[3].maximized);
        try std.testing.expectEqual(Box{ .x = 880, .y = 80, .width = 640, .height = 480 }, surfaces[3].restore);
        surfaces[0].app_id = null;
        surfaces[3].app_id = null;
        try case.deinit();
    }
    {
        // The cascade anchors the outer frame. Two rings and a four
        // pixel band inset the first client by six logical pixels.
        fixtureBand(true);
        defer fixtureBand(false);
        fixtureStyle(4, 0xff00ff00);
        var case: Case = .{};
        try case.init(&host);
        _ = try case.map(0);
        try case.at(0, 56, 96);
        try case.deinit();
    }
    // DP-2 begins at (800,0). Centering the future 300x180 client
    // with a symmetric rim cancels its inset. Offsets anchor the rim.
    for ([_]bool{ false, true }) |decorated| {
        fixtureBand(decorated);
        defer fixtureBand(false);
        fixtureStyle(4, 0xff00ff00);
        const d: i32 = if (decorated) 6 else 0;
        for ([_]u8{ 'M', 'F' }) |cover| {
            for ([_]u8{ 'c', 'p' }) |position| {
                var case: Case = .{};
                try case.init(&host);
                const surface = &case.fixture.surfaces[0];
                var id = [_:0]u8{ cover, position };
                surface.app_id = &id;
                const asked = try case.map(0);
                const live = if (cover == 'F') 0 else d;
                try std.testing.expectEqual(Box{ .x = 800 + live, .y = live, .width = 640 - 2 * live, .height = 480 - 2 * live }, asked);
                try expect(surface.fullscreen == (cover == 'F') and surface.maximized == (cover == 'M'));
                try std.testing.expectEqual(Box{
                    .x = if (position == 'c') 970 else 821 + d,
                    .y = if (position == 'c') 150 else 37 + d,
                    .width = 300,
                    .height = 180,
                }, surface.restore);
                surface.app_id = null;
                try case.deinit();
            }
        }
    }
    {
        // Without a desktop, plain windows stay at the origin.
        var case: Case = .{};
        try case.init(null);
        _ = try case.map(0);
        try case.at(0, 0, 0);
        try case.deinit();
    }
}
