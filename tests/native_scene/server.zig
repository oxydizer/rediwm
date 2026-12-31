// Runs the whole server entry point on a fake display. The event loop replays
// surfaces, roles, regions, commits, frame callbacks and rendering on the real
// scene graph. The expected hash was recorded from server.c at 49a3a2cd.
const std = @import("std");
const c = @import("native_scene");
const trace = @import("trace.zig");
const expect = std.testing.expect;
const Surface = c.struct_surface;
const Server = c.struct_server;
const Box = c.struct_rediwm_snap;
const Image = c.pixman_image_t;
const Resource = trace.Resource;
// 15811644210659510996 until 5415ad19, which made the software renderer draw a
// client surface with its opacity. Of 1,395,040 calls that changed one: the
// blit of a surface with opacity 0 has a mask, which `masked` below checks.
const recorded: u64 = 13459980386033875301;

const calls = trace.Log(enum { run, terminate, idle, timer, remove, wire_error, publish, request_frame, defer_render, direct, finish, tree, popup, window, windows_changed, configure, forget, membership, order, feedback, damage, cull, capture, focus, snapshot, blit, pixels, state });
const log = calls.log;
const slots = &trace.slots;

// Resource slots; id 0 is the server's own. Surface i uses base + i, role + i and top + i.
const compositor = 6;
const shell = 1;
const buffer_slot = 2;
const region_slot = 5;
const extra_slot = 7;
const base = 8;
const role = 12;
const top = 16;
const callback_slot = 20;

var server: *Server = undefined;
var headless = false;
var word: u64 align(16) = 0;
var time: u32 = 0;
var idle: c.wl_event_loop_idle_func_t = null;
var idle_data: ?*anyopaque = null;
var tick: c.wl_event_loop_timer_func_t = null;
var tick_data: ?*anyopaque = null;
// What the collaborators answer next.
var snapshot_fails = false;
var publish_fails = false;
var blit_fails = false;
var layer_refuses = false;
var deferred = false;
var scanout = false;
var damaged: Box = .{};

fn surfaceOf(i: usize) ?*Surface {
    for ([_]usize{ base + i, role + i, top + i }) |id| {
        if (live(id)) return @ptrCast(@alignCast(slots[id].data.?));
    }
    return null;
}
fn live(id: usize) bool {
    return slots[id].requests != null or slots[id].gone != null;
}

export fn wl_display_create() ?*c.struct_wl_display {
    return @ptrCast(&word);
}
export fn wl_display_destroy(_: ?*c.struct_wl_display) void {}
export fn wl_display_init_shm(_: ?*c.struct_wl_display) c_int {
    return 0;
}
export fn wl_display_add_socket(_: ?*c.struct_wl_display, name: [*:0]const u8) c_int {
    return if (std.mem.eql(u8, std.mem.span(name), "native-busy")) -1 else 0;
}
export fn wl_display_terminate(_: ?*c.struct_wl_display) void {
    log(.terminate, .{});
}
export fn wl_display_run(_: ?*c.struct_wl_display) void {
    log(.run, .{});
    if (headless) checkHeadless() catch |err| std.debug.panic("headless output: {t}", .{err}) else replay();
}
export fn wl_display_destroy_clients(_: ?*c.struct_wl_display) void {
    // Any order is allowed on disconnect: bases first here, then roles.
    for (0..slots.len) |id| if (live(id)) trace.wl_resource_destroy(&slots[id].resource);
}
export fn wl_client_post_implementation_error(_: ?*c.struct_wl_client, _: [*c]const u8, ...) void {
    log(.wire_error, .{});
}
export fn wl_resource_set_user_data(resource: Resource, data: ?*anyopaque) void {
    log(.forget, .{trace.number(resource)});
    slots[trace.number(resource)].data = data;
}
export fn wl_display_get_event_loop(_: ?*c.struct_wl_display) ?*c.struct_wl_event_loop {
    return null;
}
export fn wl_event_loop_add_signal(_: ?*c.struct_wl_event_loop, number: c_int, _: c.wl_event_loop_signal_func_t, _: ?*anyopaque) ?*c.struct_wl_event_source {
    log(.idle, .{number});
    return @ptrCast(&word);
}
export fn wl_event_loop_add_timer(_: ?*c.struct_wl_event_loop, callback: c.wl_event_loop_timer_func_t, data: ?*anyopaque) ?*c.struct_wl_event_source {
    tick = callback;
    tick_data = data;
    return @ptrCast(&word);
}
export fn wl_event_loop_add_idle(_: ?*c.struct_wl_event_loop, callback: c.wl_event_loop_idle_func_t, data: ?*anyopaque) ?*c.struct_wl_event_source {
    log(.idle, .{});
    idle = callback;
    idle_data = data;
    return @ptrCast(&word);
}
export fn wl_event_source_timer_update(_: ?*c.struct_wl_event_source, delay: c_int) c_int {
    log(.timer, .{delay});
    return 0;
}
export fn wl_event_source_remove(_: ?*c.struct_wl_event_source) c_int {
    log(.remove, .{});
    return 0;
}

export fn frame_time_ms() u32 {
    return time;
}
fn yes(_: *Server) callconv(.c) bool {
    return true;
}
comptime {
    for (.{ "scale_init", "color_init", "layer_init", "init_dialogs", "init_system_bell", "init_xdg_foreign", "init_viewporter", "init_subcompositor", "init_pixels", "init_hints" }) |name| @export(&yes, .{ .name = name });
}
// Like the ones above, later than the recording and tested on its own
// (protocols.zig). The real one would announce two globals more.
export fn init_decorations(_: *Server) bool {
    return true;
}
export fn init_presentation(_: *Server, clock: u32) bool {
    return clock == 1;
}
export fn output_layout(target: *Server, mode: *const c.struct_output_mode, count: c_uint) bool {
    log(.state, .{ mode.width, mode.height, count });
    target.head_count = 2;
    for (target.heads[0..2], 0..) |*head, i| head.box = .{ .x = @intCast(i * 160), .width = 160, .height = 240 };
    target.output = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, c.WIDTH, c.HEIGHT, null, 0);
    return target.output != null;
}
export fn output_pixels(head: *const c.struct_output_head, box: Box) Box {
    return .{ .x = box.x - head.box.x, .y = box.y, .width = box.width * 2, .height = box.height * 2 };
}
export fn output_intersections(_: *Server, view: *c.struct_scene_view) u32 {
    return @as(u32, @intFromBool(view.box.x < 160)) | @as(u32, @intFromBool(view.box.x + view.box.width > 160)) << 1;
}
export fn output_membership(view: *c.struct_scene_view, mask: u32) void {
    log(.membership, .{ view.box.x, mask });
    view.outputs = mask;
    view.visible_outputs = mask;
}
/// Blits through a mask, and those whose mask lets something through.
var masked: usize = 0;
var visible_masks: usize = 0;
export fn output_blit(_: ?*Image, mask: ?*Image, target: ?*Image, matrix: ?*const c.pixman_transform_t, source: Box, box: Box) bool {
    if (mask) |image| {
        masked += 1;
        var alpha: u32 = 0xffffffff;
        const pixel = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 1, 1, &alpha, 4) orelse return false;
        defer _ = c.pixman_image_unref(pixel);
        c.pixman_image_composite32(c.PIXMAN_OP_SRC, image, null, pixel, 0, 0, 0, 0, 0, 0, 1, 1);
        if (alpha >> 24 != 0) visible_masks += 1;
    }
    log(.blit, .{ mask != null, target == server.output, matrix != null, source.x, source.y, source.width, source.height, box.x, box.y, box.width, box.height });
    return !blit_fails;
}
export fn color_software(view: *c.struct_scene_view) ?*Image {
    return view.buffer.*.image;
}
export fn full_frame(_: *const Server) Box {
    return .{ .width = c.WIDTH, .height = c.HEIGHT };
}
export fn frame_damage(_: *Server) Box {
    log(.damage, .{});
    return damaged;
}
export fn draw_intersects(draw: *const c.struct_scene_draw, area: Box) bool {
    log(.damage, .{ draw.head, draw.target.x, draw.target.width, area.x, area.width });
    return draw.target.x < area.x + area.width;
}
export fn cull_covered(target: *Server) void {
    log(.cull, .{target.draws.size / @sizeOf(c.struct_scene_draw)});
}
export fn capture_sync(_: *Server) void {
    log(.capture, .{});
}
export fn desktop_order(_: *Server) void {
    log(.order, .{0});
}
export fn layer_order(_: *Server) void {
    log(.order, .{1});
}
export fn desktop_capture_cancel(_: *Server, _: u64) void {}
export fn desktop_finish(_: *Server) void {
    log(.order, .{2});
}
export fn desktop_windows_changed(_: *Server) void {
    log(.windows_changed, .{});
}
export fn discard_feedback(list: *c.struct_wl_list) void {
    log(.feedback, .{});
    c.wl_list_init(list);
}
export fn image_changed(_: ?*anyopaque, _: *c.struct_rediwm_buffer, _: ?*const c.pixman_region32_t) void {}
// The original replay has no pointer seat/preview; pixel ownership is
// exercised by the real transaction fixture, not this fake collaborator.
export fn replace_image(_: *c.struct_scene_view, _: ?*Image) void {
    unreachable;
}
export fn snapshot_presented(_: *Server) void {
    log(.publish, .{1});
}
export fn pacing_head(view: *const c.struct_scene_view) c_uint {
    return view.primary;
}
export fn snapshot(_: ?*c.struct_wl_client, buffer: Resource) ?*Image {
    log(.snapshot, .{trace.number(buffer)});
    return if (snapshot_fails) null else c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 8, 6, null, 0);
}
export fn append_list(destination: *c.struct_wl_list, source: *c.struct_wl_list) void {
    c.wl_list_insert_list(destination.prev, source);
    c.wl_list_init(source);
}

var feedback_links: [32]c.struct_wl_list = undefined;

// A plain tree without subsurfaces or queued transactions.
export fn tree_init(surface: *Surface) bool {
    surface.tree = c.rediwm_tree_create(&surface.server.*.scene.*.tree);
    surface.visual.buffer = c.rediwm_buffer_create_bound(surface.tree, null, null);
    surface.visual.surface = surface;
    c.rediwm_node_set_enabled(&surface.tree.*.node, false);
    for ([_]*c.struct_wl_list{ &surface.committed_frames, &surface.submitted_frames, &surface.feedback, &surface.visual.link }) |list| c.wl_list_init(list);
    return true;
}
export fn tree_commit(surface: *Surface, dirty: bool) void {
    log(.tree, .{ 0, dirty, surface.attached, surface.latest != null, surface.pending_scale, surface.pending_transform, surface.dx, c.pixman_region32_n_rects(&surface.pending_input), surface.pending_limited });
    c.rediwm_buffer_set_image(surface.visual.buffer, surface.latest);
    const mapped = surface.latest != null;
    surface.root = if (mapped) surface else null;
    if (mapped) surface.visual.box = .{ .x = @intCast(100 + (time * 7) % 90), .y = 5, .width = 8 + surface.dx * 10, .height = 6 };
    surface.visual.item.content.opacity = if (time % 5 == 0) 0 else 1;
    surface.visual.primary = time % 2;
    c.rediwm_node_set_enabled(&surface.tree.*.node, mapped);
    append_list(&surface.committed_frames, &surface.frames);
    if (mapped) surface.map_id = 1;
    if (time % 3 == 0 and c.wl_list_empty(&surface.feedback) != 0) c.wl_list_insert(&surface.feedback, &feedback_links[trace.number(surface.base)]);
}
export fn tree_cancel(_: *Surface) void {
    log(.tree, .{1});
}
export fn tree_destroy(surface: *Surface) void {
    log(.tree, .{2});
    c.wl_list_remove(&surface.visual.link);
    c.wl_list_init(&surface.visual.link);
    surface.root = null;
}
export fn tree_stack(target: *Server) void {
    log(.tree, .{3});
    c.wl_list_init(&target.stack);
    var link = target.surfaces.next;
    while (link != &target.surfaces) : (link = link.*.next) {
        const surface: *Surface = @fieldParentPtr("link", @as(*c.struct_wl_list, link));
        if (surface.root != null) c.wl_list_insert(target.stack.prev, &surface.visual.link) else c.wl_list_init(&surface.visual.link);
    }
}
export fn popup_refresh(_: *Server) void {
    log(.popup, .{0});
}
export fn popup_close_children(_: *Surface) void {
    log(.popup, .{1});
}
export fn popup_detach(surface: *Surface) void {
    log(.popup, .{2});
    surface.popup.parent = null;
}
export fn create_positioner(_: ?*c.struct_wl_client, _: Resource, _: u32) void {}
extern fn resource_gone(resource: Resource) void;
export fn get_popup(client: ?*c.struct_wl_client, resource: Resource, id: u32, parent: Resource, _: Resource) void {
    const surface: *Surface = @ptrCast(@alignCast(slots[trace.number(resource)].data.?));
    surface.popup.resource = c.wl_resource_create(client, &c.xdg_popup_interface, 1, id);
    c.wl_resource_set_implementation(surface.popup.resource, null, surface, resource_gone);
    if (parent != null) surface.popup.parent = surface;
    surface.constructed = true;
}
export fn window_unparent(_: *Surface) void {
    log(.window, .{0});
}
export fn window_configure(surface: *Surface) void {
    log(.configure, .{});
    surface.phase = c.CONFIGURED;
}
// This replay never enables automatic layout; its narrower fake window
// collaborator must still satisfy the imported symbol. Other protocol and
// workspace fixtures exercise real window_auto_place and the split tree.
export fn window_auto_place(_: *Surface, _: Box, _: u32) bool {
    unreachable;
}
// The narrow server replay also never acquires a paired visual intent.
// The real pair/transaction fixtures own window bounds and eligibility.
export fn window_bounds(_: *Surface) Box {
    unreachable;
}
// The real layout, chip and border code that the server object contains names
// these too. No step here has a layout, a seat or a desktop to reach them by:
// one that does fails, and is not answered with a guess.
export fn window_owner(_: *Surface) *Surface {
    @panic("the server replay has no window owners");
}
export fn window_visible(_: ?*const Surface) bool {
    @panic("the server replay shows no windows");
}
export fn window_raise(_: *Surface) void {
    @panic("the server replay raises no window");
}
export fn window_refresh(_: *Server) void {
    @panic("the server replay changes no window state");
}
export fn popup_placement(_: *Surface) Box {
    @panic("the server replay places no popup");
}
export fn scale_membership(_: ?*Surface, _: u32) void {
    @panic("the server replay has a membership of its own");
}
export fn desktop_changed(_: *Server) void {
    @panic("the server replay has no desktop");
}
export fn window_ack(_: ?*c.struct_wl_client, resource: Resource, _: u32) void {
    const surface: *Surface = @ptrCast(@alignCast(slots[trace.number(resource)].data.?));
    surface.phase = c.ACKED;
}
export fn window_geometry(_: ?*c.struct_wl_client, _: Resource, _: i32, _: i32, _: i32, _: i32) void {}
export const window_requests: c.struct_xdg_toplevel_interface = .{};
export fn layer_commit(_: *Surface) bool {
    return !layer_refuses;
}
export fn layer_forget(_: *Surface) void {
    log(.forget, .{100});
}
export fn lock_forget(_: *Surface) void {
    log(.forget, .{101});
}
export fn color_forget(_: *Surface) void {
    log(.forget, .{102});
}

const Backend = struct {
    fn start(target: [*c]Server) callconv(.c) bool {
        server = target;
        server.publish = publish;
        server.request_frame = requestFrame;
        server.defer_render = deferRender;
        server.render_direct = renderDirect;
        server.sync_focus = syncFocus;
        return !refuse_start;
    }
    fn finish(_: [*c]Server) callconv(.c) void {
        log(.finish, .{});
    }
    fn publish(target: [*c]Server) callconv(.c) bool {
        const image = target.*.output;
        const bytes: [*]const u8 = @ptrCast(c.pixman_image_get_data(image));
        log(.publish, .{0});
        log(.pixels, .{@as(u32, @truncate(std.hash.Wyhash.hash(0, bytes[0 .. c.WIDTH * c.HEIGHT * 4])))});
        // Leave a mark, so the next clear shows its exact area.
        @memset(c.pixman_image_get_data(image)[0 .. c.WIDTH * c.HEIGHT], 0x55);
        return !publish_fails;
    }
    fn requestFrame(target: [*c]Server) callconv(.c) bool {
        log(.request_frame, .{target.*.frame_pending});
        return !publish_fails;
    }
    fn deferRender(_: [*c]Server) callconv(.c) bool {
        log(.defer_render, .{});
        return deferred;
    }
    fn renderDirect(_: [*c]Server) callconv(.c) bool {
        log(.direct, .{});
        return scanout;
    }
    fn syncFocus(_: ?*c.struct_seat) callconv(.c) void {
        log(.focus, .{});
    }
    const output: c.struct_native_output = .{ .model = "fixture", .description = "fixture", .start = start, .finish = finish };
};
var refuse_start = false;

fn surfaceStep(random: std.Random, i: usize) void {
    const compositor_requests = slots[compositor].as(c.struct_wl_compositor_interface);
    const shell_requests = slots[shell].as(c.struct_xdg_wm_base_interface);
    if (!live(base + i)) {
        // The slot is free only when all objects of the old surface are gone.
        if (surfaceOf(i) == null) compositor_requests.create_surface.?(null, &slots[compositor].resource, @intCast(base + i));
        return;
    }
    const resource = &slots[base + i].resource;
    const requests = slots[base + i].as(c.struct_wl_surface_interface);
    switch (random.uintLessThan(u32, 24)) {
        0 => if (live(role + i)) {
            if (slots[role + i].data == slots[base + i].data) shell_requests.get_xdg_surface.?(null, &slots[shell].resource, extra_slot, resource);
        } else shell_requests.get_xdg_surface.?(null, &slots[shell].resource, @intCast(role + i), resource),
        1...4 => if (live(role + i)) {
            const xdg = slots[role + i].as(c.struct_xdg_surface_interface);
            const own = &slots[role + i].resource;
            if (random.uintLessThan(u32, 3) == 0) return xdg.ack_configure.?(null, own, 1);
            if (live(top + i)) return if (random.uintLessThan(u32, 8) == 0) xdg.get_toplevel.?(null, own, extra_slot);
            if (random.boolean()) return xdg.get_toplevel.?(null, own, @intCast(top + i));
            if (!surfaceOf(i).?.constructed) xdg.get_popup.?(null, own, @intCast(top + i), if (random.boolean()) own else null, null);
        },
        5 => if (random.uintLessThan(u32, 3) == 0) {
            const ids = [_]usize{ base + i, role + i, top + i };
            const id = ids[random.uintLessThan(usize, 3)];
            if (!live(id)) return;
            // Polite destruction first, then a disconnect.
            if (id != top + i and random.boolean()) {
                if (id == base + i) requests.destroy.?(null, resource) else slots[id].as(c.struct_xdg_surface_interface).destroy.?(null, &slots[id].resource);
            } else trace.wl_resource_destroy(&slots[id].resource);
        },
        6...9 => requests.attach.?(null, resource, if (random.uintLessThan(u32, 4) == 0) null else &slots[buffer_slot + random.uintLessThan(usize, 3)].resource, random.int(u2), 0),
        10...12 => {
            const id = callback_slot + random.uintLessThan(usize, 8);
            if (!live(id)) requests.frame.?(null, resource, @intCast(id));
        },
        13 => requests.set_buffer_scale.?(null, resource, random.int(u2)),
        14 => requests.set_buffer_transform.?(null, resource, random.intRangeAtMost(i32, -1, 9)),
        15 => requests.set_input_region.?(null, resource, if (live(region_slot) and random.boolean()) &slots[region_slot].resource else null),
        16 => {
            const limits = &surfaceOf(i).?.pending_window.limits;
            limits.* = .{ .min_width = random.int(u2), .max_width = random.int(u3) };
        },
        17 => if (server.drag_icon == null) {
            server.drag_icon = surfaceOf(i).?;
        },
        else => {
            requests.damage.?(null, resource, 1, 2, 3, 4);
            requests.commit.?(null, resource);
        },
    }
}

fn regionStep(random: std.Random) void {
    if (!live(region_slot)) return slots[compositor].as(c.struct_wl_compositor_interface).create_region.?(null, &slots[compositor].resource, region_slot);
    const requests = slots[region_slot].as(c.struct_wl_region_interface);
    const resource = &slots[region_slot].resource;
    const x: i32 = random.int(u5);
    const width: i32 = random.int(i5);
    switch (random.uintLessThan(u32, 8)) {
        0 => trace.wl_resource_destroy(resource),
        1...4 => requests.add.?(null, resource, x, x, width, 9),
        else => requests.subtract.?(null, resource, x, x, width, 5),
    }
}

fn environmentStep(random: std.Random) void {
    switch (random.uintLessThan(u32, 14)) {
        0 => snapshot_fails = random.uintLessThan(u32, 5) == 0,
        1 => publish_fails = random.uintLessThan(u32, 8) == 0,
        2 => blit_fails = random.uintLessThan(u32, 10) == 0,
        3 => layer_refuses = random.uintLessThan(u32, 6) == 0,
        4 => deferred = random.uintLessThan(u32, 5) == 0,
        5 => scanout = random.uintLessThan(u32, 5) == 0,
        6, 7 => damaged = if (random.uintLessThan(u32, 4) == 0) .{} else .{ .x = random.int(u7), .y = random.int(u6), .width = random.intRangeAtMost(i32, 1, 64), .height = random.intRangeAtMost(i32, 1, 64) },
        8 => server.batch_frames = random.uintLessThan(u32, 3) != 0,
        9 => server.layer_count = random.int(u1),
        10 => if (random.uintLessThan(u32, 4) == 0) slots[buffer_slot + random.uintLessThan(usize, 3)].destroyed(),
        else => server.failed = 0,
    }
}

fn replay() void {
    var prng = std.Random.DefaultPrng.init(541);
    const random = prng.random();
    trace.bindGlobal(&c.wl_compositor_interface, null, server, 4, compositor);
    trace.bindGlobal(&c.xdg_wm_base_interface, null, server, 6, shell);
    for (0..80_000) |_| {
        time +%= random.int(u2);
        switch (random.uintLessThan(u32, 16)) {
            0...9 => surfaceStep(random, random.uintLessThan(usize, 4)),
            10 => regionStep(random),
            11 => environmentStep(random),
            12, 13 => if (idle) |ready| {
                idle = null;
                ready(idle_data);
            },
            14 => {
                const head = random.int(u1);
                if (random.boolean()) c.submit_frames(server, head) else c.complete_frames(server, head, random.uintLessThan(u32, 4) != 0);
            },
            else => if (random.boolean()) c.frame_ready(server) else c.repaint(server),
        }
        record();
    }
    // The shell object refuses to go while an xdg_surface is alive.
    slots[shell].as(c.struct_xdg_wm_base_interface).destroy.?(null, &slots[shell].resource);
}

fn record() void {
    log(.state, .{ server.failed, server.frame_pending, server.render_idle != null, c.wl_list_length(&server.surfaces), c.wl_list_length(&server.scene.*.tree.children), server.drag_icon != null });
    for (0..4) |i| if (surfaceOf(i)) |surface| {
        log(.state, .{ i, surface.phase, surface.attached, surface.geometry_dirty, surface.map_id, surface.constructed, surface.latest != null, surface.submitted_head });
        for ([_]*c.struct_wl_list{ &surface.frames, &surface.committed_frames, &surface.submitted_frames }) |list| log(.state, .{c.wl_list_length(list)});
    };
}

extern fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
var directory: [64:0]u8 = undefined;

fn enterRuntime() !void {
    directory = @splat(0);
    _ = try std.fmt.bufPrintSentinel(&directory, "/tmp/native-server-test-{d}", .{std.c.getpid()}, 0);
    try expect(std.c.mkdir(&directory, 0o700) == 0);
    try expect(setenv("XDG_RUNTIME_DIR", &directory, 1) == 0);
}

fn leaveRuntime() !void {
    try expect(std.c.chdir("/") == 0);
    // Fails unless the server removed everything it wrote.
    try expect(std.c.rmdir(&directory) == 0);
}

fn checkHeadless() !void {
    const fd = std.c.open("native-t.argb", .{});
    try expect(fd >= 0);
    defer _ = std.c.close(fd);
    var pixels: [c.WIDTH * c.HEIGHT + 1]u32 = undefined;
    var size: usize = 0;
    while (true) {
        const count = std.c.read(fd, @as([*]u8, @ptrCast(&pixels)) + size, @sizeOf(@TypeOf(pixels)) - size);
        if (count <= 0) break;
        size += @intCast(count);
    }
    try expect(size == c.WIDTH * c.HEIGHT * 4 and pixels[0] == 0xff000000 and pixels[c.WIDTH * c.HEIGHT - 1] == 0xff000000);
    try expect(std.c.access("native-t.tmp", 0) != 0);
    // The headless clock rounds up to a 60 Hz boundary.
    for ([_]u32{ 0, 1, 16, 17, 500, 999, 1000 }) |now| {
        time = now;
        const owner: *Server = @ptrCast(@alignCast(tick_data.?));
        log(.state, .{owner.request_frame.?(owner)});
        log(.state, .{tick.?(tick_data)});
    }
}

test "server startup, surfaces, frames and teardown replay the recording" {
    trace.reset();
    try enterRuntime();
    damaged = .{ .width = c.WIDTH, .height = c.HEIGHT };
    for ([_][*:0]const u8{ "wayland-0", "native-", "native-a/b", "native-" ++ @as([80]u8, @splat('x')) ++ "" }) |name| try expect(c.run_server(name, &Backend.output) == 2);
    try expect(c.run_server("native-busy", &Backend.output) == 1);
    refuse_start = true;
    try expect(c.run_server("native-t", &Backend.output) == 1);
    refuse_start = false;
    try expect(std.c.mkdir("native-taken", 0o700) == 0);
    try expect(c.run_server("native-taken", &Backend.output) == 1);
    try expect(std.c.rmdir("native-taken") == 0);

    const before = trace.wire.count(.global);
    trace.reset();
    _ = c.run_server("native-t", &Backend.output);
    try expect(trace.wire.count(.global) == before + 2);

    // The headless server announces itself on standard output.
    var pipe: [2]c_int = undefined;
    try expect(std.c.pipe(&pipe) == 0);
    const saved = std.c.dup(1);
    _ = std.c.dup2(pipe[1], 1);
    headless = true;
    damaged = c.full_frame(server);
    const failed = c.run_server("native-t", null);
    headless = false;
    _ = std.c.dup2(saved, 1);
    for ([_]c_int{ saved, pipe[1] }) |fd| _ = std.c.close(fd);
    var line: [64]u8 = undefined;
    const size = std.c.read(pipe[0], &line, line.len);
    _ = std.c.close(pipe[0]);
    try expect(failed == 0 and std.mem.eql(u8, line[0..@intCast(size)], "ready native-t\n"));
    try leaveRuntime();
    // The one surface that turned invisible between its layout and its drawing.
    try expect(masked == 1 and visible_masks == 0);
    try calls.expectComplete();
    try std.testing.expectEqual(recorded, trace.hash);
}
