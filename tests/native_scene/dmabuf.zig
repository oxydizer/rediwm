// Replays client DMA-BUFs and explicit sync against fake syncobj and renderer
// calls. File descriptors are real, so a leak or double close shows up. The
// expected hash was recorded from dmabuf.c and sync.c at 49a3a2cd.
const std = @import("std");
const c = @import("native_scene");
const trace = @import("trace.zig");
const expect = std.testing.expect;
const Surface = c.struct_surface;
const Server = c.struct_server;
const Image = c.pixman_image_t;
const Resource = trace.Resource;
const recorded: u64 = 4319889915862141786;

const calls = trace.Log(enum { syncobj_create, syncobj_destroy, import_timeline, wait_point, signal, offer, import_image, drop_image, terminate, resume_tree, frame_done, add_source, remove_source, fence, fault, state });
const log = calls.log;
const slots = &trace.slots;

// Resource slots.
const first_buffer = 3;
const manager = 8;
const sync_manager = 9;
const first_params = 10;
const first_timeline = 14;
const first_sync = 18;
const feedback_slot = 22;

const formats = [_]u32{ c.DRM_FORMAT_ARGB8888, c.DRM_FORMAT_XRGB8888, c.DRM_FORMAT_XBGR8888, c.DRM_FORMAT_ABGR8888 };
const modifiers = [_]u64{ 0, 0x0100000000000001, 0xffffffffffffff };

var server: Server = undefined;
var surfaces: [3]Surface = undefined;
var client: u64 align(16) = 0;
var graphics: u64 align(16) = 0;
var pool: *c.struct_dma_formats = undefined;
var views: [3]c.struct_scene_view = undefined;
var view_buffers: [3]c.struct_rediwm_buffer = undefined;
var draws: [3]c.struct_scene_draw = undefined;
// Which fake calls fail next.
var import_fails = false;
var timeline_fails = false;
var wait_fails = false;
var signal_fails = false;
var fence_fails = false;
var renderer_disabled = false;
var handles: u32 = 0;
var images_alive: isize = 0;
var objects_alive: isize = 0;

export fn drmGetCap(_: c_int, _: u64, value: *u64) c_int {
    value.* = 1;
    return 0;
}
export fn drmSyncobjCreate(_: c_int, _: u32, handle: *u32) c_int {
    handles += 1;
    objects_alive += 1;
    handle.* = handles;
    log(.syncobj_create, .{handles});
    return 0;
}
export fn drmSyncobjDestroy(_: c_int, handle: u32) c_int {
    objects_alive -= 1;
    log(.syncobj_destroy, .{handle});
    return 0;
}
export fn drmSyncobjFDToHandle(_: c_int, _: c_int, handle: *u32) c_int {
    log(.import_timeline, .{timeline_fails});
    if (timeline_fails) return -1;
    handles += 1;
    objects_alive += 1;
    handle.* = handles;
    return 0;
}
export fn drmSyncobjEventfd(_: c_int, handle: u32, point: u64, wake: c_int, flags: u32) c_int {
    log(.wait_point, .{ handle, point, wake >= 0, flags });
    return if (wait_fails) -1 else 0;
}
export fn drmSyncobjTimelineSignal(_: c_int, handle: *const u32, point: *const u64, count: u32) c_int {
    log(.signal, .{ handle.*, point.*, count });
    return if (signal_fails) -1 else 0;
}
export fn native_wake_fd() c_int {
    return std.c.dup(0);
}
export fn tree_resume(_: *Server) void {
    log(.resume_tree, .{});
}
export fn wl_display_terminate(_: ?*c.struct_wl_display) void {
    log(.terminate, .{});
}
export fn wl_client_post_implementation_error(_: ?*c.struct_wl_client, _: [*c]const u8, ...) void {
    log(.fault, .{});
}

export fn gpu_formats(_: ?*c.struct_graphics) ?*c.struct_dma_formats {
    return if (renderer_disabled) null else pool;
}
export fn gpu_enumerate(_: ?*c.struct_graphics, target: *c.struct_dma_formats) ?[*:0]const u8 {
    for (formats, 0..) |format, i| for (modifiers) |modifier| {
        // The last format has no linear layout. Offering twice adds nothing.
        if (i == 3 and modifier == 0) continue;
        log(.offer, .{ c.dma_offer(target, format, modifier), c.dma_offer(target, format, modifier) });
    };
    return "/dev/null";
}
export fn gpu_import(_: ?*c.struct_graphics, layout: *const c.struct_dma_layout, target: bool) ?*c.struct_gpu_image {
    log(.import_image, .{ layout.width, layout.height, layout.format, @as(u63, @truncate(layout.modifier)), layout.planes, layout.offset[0], layout.stride[0], layout.fd[0] >= 0, target });
    if (import_fails) return null;
    images_alive += 1;
    return @ptrCast(std.c.malloc(8));
}
export fn gpu_drop(image: ?*c.struct_gpu_image) void {
    images_alive -= 1;
    log(.drop_image, .{});
    std.c.free(image);
}
// The real helper is a static inline ioctl wrapper.
export fn ioctl(_: c_int, _: c_ulong, ...) c_int {
    log(.fence, .{fence_fails});
    if (fence_fails) std.c._errno().* = 22;
    return if (fence_fails) -1 else 0;
}

const Bo = struct { width: u32 = 64, modifier: u64 = 5, planes: c_int = 3, broken: c_int = -1 };
fn boOf(bo: *c.struct_gbm_bo) *Bo {
    return @ptrCast(@alignCast(bo));
}
export fn gbm_bo_get_width(bo: *c.struct_gbm_bo) u32 {
    return boOf(bo).width;
}
export fn gbm_bo_get_height(_: *c.struct_gbm_bo) u32 {
    return 48;
}
export fn gbm_bo_get_format(_: *c.struct_gbm_bo) u32 {
    return formats[1];
}
export fn gbm_bo_get_modifier(bo: *c.struct_gbm_bo) u64 {
    return boOf(bo).modifier;
}
export fn gbm_bo_get_plane_count(bo: *c.struct_gbm_bo) c_int {
    return boOf(bo).planes;
}
export fn gbm_bo_get_fd_for_plane(bo: *c.struct_gbm_bo, plane: c_int) c_int {
    return if (plane == boOf(bo).broken) -1 else std.c.dup(0);
}
export fn gbm_bo_get_offset(_: *c.struct_gbm_bo, plane: c_int) u32 {
    return @intCast(plane * 4096);
}
export fn gbm_bo_get_stride_for_plane(_: *c.struct_gbm_bo, plane: c_int) u32 {
    return @intCast(256 + plane);
}

const Source = struct { word: u64 = 0, callback: c.wl_event_loop_fd_func_t = null, data: ?*anyopaque = null, fd: c_int = -1 };
var sources: [64]Source = @splat(.{});
export fn wl_display_get_event_loop(_: ?*c.struct_wl_display) ?*c.struct_wl_event_loop {
    return null;
}
export fn wl_event_loop_add_fd(_: ?*c.struct_wl_event_loop, fd: c_int, mask: u32, callback: c.wl_event_loop_fd_func_t, data: ?*anyopaque) ?*c.struct_wl_event_source {
    const free = for (&sources, 0..) |*source, i| {
        if (source.callback == null) break i;
    } else return null;
    log(.add_source, .{ free, mask });
    sources[free] = .{ .callback = callback, .data = data, .fd = fd };
    return @ptrCast(&sources[free]);
}
export fn wl_event_source_remove(source: *c.struct_wl_event_source) c_int {
    const index = (@intFromPtr(source) - @intFromPtr(&sources)) / @sizeOf(Source);
    log(.remove_source, .{index});
    sources[index] = .{};
    return 0;
}

fn frameDone(_: [*c]Server) callconv(.c) void {
    log(.frame_done, .{});
}
fn publish(_: [*c]Server) callconv(.c) bool {
    return true;
}

fn openDescriptors() usize {
    var count: usize = 0;
    for (0..256) |fd| count += @intFromBool(std.c.fcntl(@intCast(fd), std.c.F.GETFD) >= 0);
    return count;
}

fn setup() !void {
    renderer_disabled = false;
    trace.reset();
    trace.event_arguments = eventArguments;
    server = .{ .publish = publish, .gpu_ready = frameDone, .graphics = @ptrCast(&graphics) };
    for (&surfaces, &views, &view_buffers, &draws, 0..) |*surface, *view, *buffer, *draw, i| {
        surface.* = .{ .server = &server };
        slots[i].data = surface;
        slots[i].resource.client = @ptrCast(&client);
        surface.base = &slots[i].resource;
        buffer.* = .{};
        view.* = .{ .buffer = buffer };
        draw.* = .{ .view = view };
    }
    pool = c.dma_start(&server, @ptrCast(&graphics)) orelse return error.NoFormats;
    try expect(std.mem.eql(u8, std.mem.span(c.dma_node(pool)), "/dev/null") and c.dma_node(null) == null);
    for (1..5) |version| trace.bindGlobal(&c.zwp_linux_dmabuf_v1_interface, &client, pool, @intCast(version), feedback_slot);
    trace.wl_resource_destroy(&slots[feedback_slot].resource);
    trace.bindGlobal(&c.wp_linux_drm_syncobj_manager_v1_interface, &client, syncData(), 1, sync_manager);
}

// The timeline manager is private to the module; the global carries it.
fn syncData() ?*anyopaque {
    return trace.globalData(&c.wp_linux_drm_syncobj_manager_v1_interface);
}

fn eventArguments(slot: usize, opcode: u32) usize {
    const interface = slots[slot].interface;
    if (interface == &c.zwp_linux_dmabuf_v1_interface) return if (opcode == c.ZWP_LINUX_DMABUF_V1_MODIFIER) 3 else 1;
    return 0;
}

fn live(slot: usize) bool {
    return slots[slot].requests != null;
}

fn params(random: std.Random) void {
    const id = first_params + random.uintLessThan(usize, 4);
    if (!live(id)) {
        if (random.uintLessThan(u32, 3) == 0) {
            const version = 1 + random.uintLessThan(u32, 4);
            trace.bindGlobal(&c.zwp_linux_dmabuf_v1_interface, &client, pool, version, manager);
        }
        return slots[manager].as(c.struct_zwp_linux_dmabuf_v1_interface).create_params.?(@ptrCast(&client), &slots[manager].resource, @intCast(id));
    }
    const resource = &slots[id].resource;
    const requests = slots[id].as(c.struct_zwp_linux_buffer_params_v1_interface);
    const linear = random.boolean();
    const modifier = if (linear) 0 else modifiers[random.uintLessThan(usize, 3)];
    const planes = 1 + random.uintLessThan(u32, 2);
    for (0..planes) |_| {
        const index = if (random.uintLessThan(u32, 8) == 0) random.uintLessThan(u32, 6) else random.uintLessThan(u32, planes);
        const stride: u32 = switch (random.uintLessThan(u32, 12)) {
            0 => 0,
            1 => 0x90000000,
            2 => 16,
            else => 400,
        };
        requests.add.?(@ptrCast(&client), resource, std.c.dup(memory), index, random.uintLessThan(u32, 3) * 64, stride, @intCast(modifier >> 32), @truncate(modifier));
    }
    const width: i32 = if (random.uintLessThan(u32, 10) == 0) random.intRangeAtMost(i32, -1, 5000) else 100;
    const height: i32 = if (random.uintLessThan(u32, 10) == 0) random.intRangeAtMost(i32, -1, 5000) else 10;
    const format = if (random.uintLessThan(u32, 10) == 0) 7 else formats[random.uintLessThan(usize, 4)];
    const flags = if (random.uintLessThan(u32, 4) == 0) random.int(u2) else 0;
    const buffer = first_buffer + random.uintLessThan(usize, 5);
    if (random.boolean() and !live(trace.server_slot)) {
        requests.create.?(@ptrCast(&client), resource, width, height, format, flags);
    } else if (!live(buffer)) requests.create_immed.?(@ptrCast(&client), resource, @intCast(buffer), width, height, format, flags);
    if (random.boolean()) trace.wl_resource_destroy(resource);
}
var memory: c_int = -1;

fn explicit(random: std.Random) void {
    const i = random.uintLessThan(usize, 3);
    const requests = slots[sync_manager].as(c.struct_wp_linux_drm_syncobj_manager_v1_interface);
    switch (random.uintLessThan(u32, 8)) {
        0 => {
            const id = first_timeline + random.uintLessThan(usize, 4);
            if (live(id)) return trace.wl_resource_destroy(&slots[id].resource);
            requests.import_timeline.?(@ptrCast(&client), &slots[sync_manager].resource, @intCast(id), std.c.dup(0));
        },
        1 => {
            // A surface has at most one object.
            const id: usize = if (live(first_sync + i)) first_sync + 3 else first_sync + i;
            if (!live(id)) requests.get_surface.?(@ptrCast(&client), &slots[sync_manager].resource, @intCast(id), surfaces[i].base);
        },
        2 => if (random.uintLessThan(u32, 3) == 0) {
            const id = first_sync + random.uintLessThan(usize, 4);
            if (live(id)) trace.wl_resource_destroy(&slots[id].resource);
        },
        3 => if (random.uintLessThan(u32, 4) == 0) slots[i].destroyed(),
        else => for ([_]bool{ true, false }) |acquire| {
            const id = first_timeline + random.uintLessThan(usize, 4);
            if (!live(first_sync + i) or !live(id) or random.uintLessThan(u32, 8) == 0) continue;
            const sync = slots[first_sync + i].as(c.struct_wp_linux_drm_syncobj_surface_v1_interface);
            const set = if (acquire) sync.set_acquire_point else sync.set_release_point;
            set.?(null, &slots[first_sync + i].resource, &slots[id].resource, random.uintLessThan(u32, 2), random.uintLessThan(u32, 9));
        },
    }
}

fn commit(random: std.Random) void {
    const surface = &surfaces[random.uintLessThan(usize, 3)];
    const choice = random.uintLessThan(usize, 7);
    const id = if (choice == 6) trace.server_slot else first_buffer + choice;
    surface.pending = if (choice == 5) null else if (live(id)) &slots[id].resource else null;
    const valid = c.timeline_validate(surface);
    log(.state, .{valid});
    if (!valid) return;
    var image: ?*Image = null;
    if (surface.pending != null) {
        expect(c.dma_resource(surface.pending)) catch unreachable;
        image = c.dma_acquire(@ptrCast(&client), surface) orelse return;
        const layout = c.dma_scanout(image);
        log(.state, .{ c.pixman_image_get_width(image), c.pixman_image_get_format(image), layout != null, server.sample_ready.?(image) });
    }
    if (surface.latest != null) _ = c.pixman_image_unref(surface.latest);
    surface.latest = image;
}

fn render(random: std.Random) void {
    for (&surfaces, &view_buffers) |*surface, *buffer| buffer.image = surface.latest;
    var count: usize = 0;
    for (&surfaces, 0..) |*surface, i| if (surface.latest != null) {
        draws[count].view = &views[i];
        count += 1;
    };
    server.draws = .{ .data = &draws, .size = count * @sizeOf(c.struct_scene_draw) };
    log(.state, .{ c.dma_publish(&server, 0, if (random.uintLessThan(u32, 8) == 0) -1 else std.c.dup(0)), server.gpu_pending });
}

fn fire(random: std.Random) void {
    const start = random.uintLessThan(usize, sources.len);
    for (0..sources.len) |i| {
        const source = sources[(start + i) % 8];
        const callback = source.callback orelse continue;
        const mask: u32 = if (random.uintLessThan(u32, 12) == 0) c.WL_EVENT_HANGUP else c.WL_EVENT_READABLE;
        _ = callback(source.fd, mask, source.data);
        return;
    }
}

fn step(random: std.Random) void {
    switch (random.uintLessThan(u32, 16)) {
        0...3 => params(random),
        4...7 => explicit(random),
        8, 9 => commit(random),
        10 => render(random),
        11, 12 => fire(random),
        13 => {
            const choice = random.uintLessThan(usize, 6);
            const id = if (choice == 5) trace.server_slot else first_buffer + choice;
            if (live(id)) trace.wl_resource_destroy(&slots[id].resource);
        },
        14 => {
            slots[manager].as(c.struct_zwp_linux_dmabuf_v1_interface).get_surface_feedback.?(@ptrCast(&client), &slots[manager].resource, feedback_slot, surfaces[0].base);
            trace.wl_resource_destroy(&slots[feedback_slot].resource);
        },
        else => {
            import_fails = random.uintLessThan(u32, 6) == 0;
            timeline_fails = random.uintLessThan(u32, 6) == 0;
            wait_fails = random.uintLessThan(u32, 8) == 0;
            signal_fails = random.uintLessThan(u32, 16) == 0;
            fence_fails = random.uintLessThan(u32, 8) == 0;
            server.publish = if (random.uintLessThan(u32, 8) == 0) null else publish;
            server.failed = 0;
        },
    }
}

test "DMA-BUF imports, explicit sync and release order replay the recording" {
    memory = std.c.memfd_create("dmabuf", 0);
    defer _ = std.c.close(memory);
    // Long enough for the usual buffer, too short for some offsets.
    try expect(std.c.ftruncate(memory, 4064) == 0);
    const descriptors = openDescriptors();
    try setup();
    trace.bindGlobal(&c.zwp_linux_dmabuf_v1_interface, &client, pool, 4, manager);
    var prng = std.Random.DefaultPrng.init(541);
    for (0..60_000) |_| {
        step(prng.random());
        log(.state, .{ images_alive, objects_alive, server.failed, server.gpu_pending });
    }
    for (first_params..first_params + 4) |id| if (live(id)) trace.wl_resource_destroy(&slots[id].resource);
    for (first_timeline..first_sync + 4) |id| if (live(id)) trace.wl_resource_destroy(&slots[id].resource);
    for (first_buffer..first_buffer + 5) |id| if (live(id)) trace.wl_resource_destroy(&slots[id].resource);
    if (live(trace.server_slot)) trace.wl_resource_destroy(&slots[trace.server_slot].resource);
    for (&surfaces) |*surface| if (surface.latest != null) {
        _ = c.pixman_image_unref(surface.latest);
    };
    c.dma_finish(pool);
    // Nothing the replay created outlives it.
    try expect(images_alive == 0 and objects_alive == 0);
    try std.testing.expectEqual(descriptors, openDescriptors());
    try calls.expectComplete();
    try std.testing.expectEqual(recorded, trace.hash);
}

test "exporting a buffer closes every plane when one fails" {
    const descriptors = openDescriptors();
    var layout: c.struct_dma_layout = undefined;
    var bo: Bo = .{};
    try expect(c.dma_export(@ptrCast(&bo), &layout));
    try expect(layout.width == 64 and layout.height == 48 and layout.format == formats[1] and layout.modifier == 5 and layout.planes == 3);
    try expect(layout.offset[2] == 8192 and layout.stride[2] == 258 and layout.fd[2] >= 0 and layout.fd[3] == -1);
    try std.testing.expectEqual(descriptors + 3, openDescriptors());
    c.dma_close(&layout);
    c.dma_close(&layout);
    for ([_]Bo{ .{ .broken = 2 }, .{ .planes = 0 }, .{ .planes = 5 }, .{ .modifier = c.NATIVE_MOD_INVALID } }) |refused| {
        var copy = refused;
        try expect(!c.dma_export(@ptrCast(&copy), &layout));
        for (layout.fd) |fd| try expect(fd == -1);
    }
    try std.testing.expectEqual(descriptors, openDescriptors());
}

test "linear recorder target is imported once and retired with its buffer" {
    const fd = std.c.memfd_create("capture-target", 0);
    try expect(fd >= 0);
    defer _ = std.c.close(fd);
    try expect(std.c.ftruncate(fd, 64 * 48 * 4) == 0);
    import_fails = false;
    timeline_fails = false;
    wait_fails = false;
    signal_fails = false;
    fence_fails = false;
    try setup();
    defer c.dma_finish(pool);
    var device: c.dev_t = 0;
    try expect(c.dma_capture_device(server.graphics, &device));
    trace.bindGlobal(&c.zwp_linux_dmabuf_v1_interface, &client, pool, 4, manager);
    const proxy: ?*c.struct_wl_client = @ptrCast(&client);
    slots[manager].as(c.struct_zwp_linux_dmabuf_v1_interface).create_params.?(proxy, &slots[manager].resource, first_params);
    const params_resource = &slots[first_params].resource;
    const requests = slots[first_params].as(c.struct_zwp_linux_buffer_params_v1_interface);
    requests.add.?(proxy, params_resource, std.c.dup(fd), 0, 0, 64 * 4, 0, 0);
    requests.create_immed.?(proxy, params_resource, first_buffer, 64, 48, c.DRM_FORMAT_XRGB8888, 0);
    const buffer = &slots[first_buffer].resource;
    try expect(c.dma_resource(buffer));
    try expect(c.dma_capture_target(server.graphics, buffer, 63, 48) == null);
    const target = c.dma_capture_target(server.graphics, buffer, 64, 48) orelse return error.TargetImportFailed;
    try expect(c.dma_capture_target(server.graphics, buffer, 64, 48) == target);
    try std.testing.expectEqual(@as(isize, 2), images_alive);
    trace.wl_resource_destroy(buffer);
    trace.wl_resource_destroy(params_resource);
    try std.testing.expectEqual(@as(isize, 0), images_alive);
}


fn countReleased(_: ?*Image, data: ?*anyopaque) callconv(.c) void {
    const count: *usize = @ptrCast(@alignCast(data.?));
    count.* += 1;
}

test "sampled images outside the culled scene are retained through their fence" {
    fence_fails = false;
    timeline_fails = false;
    try setup();
    defer c.dma_finish(pool);
    server.draws = .{};
    var releases: usize = 0;
    const hidden = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 1, 1, null, 0).?;
    c.pixman_image_set_destroy_function(hidden, countReleased, &releases);
    const sampled = [_]*Image{hidden};
    const fd = std.c.dup(0);
    try expect(fd >= 0);
    try expect(c.dma_publish_sampled(&server, 0, fd, @ptrCast(&sampled), sampled.len));
    _ = c.pixman_image_unref(hidden);
    try std.testing.expectEqual(@as(usize, 0), releases);
    // The original surface has dropped its attachment. Only the fence
    // retirement may release its last reference.
    const source = for (sources) |source| {
        if (source.callback != null and source.fd == fd) break source;
    } else return error.NoFenceSource;
    _ = source.callback.?(source.fd, c.WL_EVENT_READABLE, source.data);
    try std.testing.expectEqual(@as(usize, 1), releases);
    try expect(std.c.fcntl(fd, std.c.F.GETFD) < 0);
    // A failed fence publication must not leak or silently claim success.
    const failed = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 1, 1, null, 0).?;
    c.pixman_image_set_destroy_function(failed, countReleased, &releases);
    const refused = [_]*Image{failed};
    const refused_fd = std.c.dup(0);
    fence_fails = true;
    defer fence_fails = false;
    try expect(!c.dma_publish_sampled(&server, 0, refused_fd, @ptrCast(&refused), refused.len));
    try expect(std.c.fcntl(refused_fd, std.c.F.GETFD) < 0);
    _ = c.pixman_image_unref(failed);
    try std.testing.expectEqual(@as(usize, 2), releases);
}

test "reads of a private pass are held by their fence and delay no frame" {
    fence_fails = false;
    timeline_fails = false;
    try setup();
    defer c.dma_finish(pool);
    server.draws = .{};
    const pending = server.gpu_pending;
    var releases: usize = 0;
    const card = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 1, 1, null, 0).?;
    c.pixman_image_set_destroy_function(card, countReleased, &releases);
    const sampled = [_]*Image{card};
    const fd = std.c.dup(0);
    // Nothing is published, so it does not matter that no target takes a fence.
    fence_fails = true;
    defer fence_fails = false;
    try expect(c.dma_hold_sampled(&server, fd, @ptrCast(&sampled), sampled.len));
    try std.testing.expectEqual(pending, server.gpu_pending);
    _ = c.pixman_image_unref(card);
    try std.testing.expectEqual(@as(usize, 0), releases);
    const source = for (sources) |source| {
        if (source.callback != null and source.fd == fd) break source;
    } else return error.NoFenceSource;
    _ = source.callback.?(source.fd, c.WL_EVENT_READABLE, source.data);
    try std.testing.expectEqual(@as(usize, 1), releases);
    try std.testing.expectEqual(pending, server.gpu_pending);
    try expect(!c.dma_hold_sampled(&server, -1, @ptrCast(&sampled), 0));
}

var feedback_events: [256]trace.DmaFeedbackReceipt = undefined;
var feedback_count: usize = 0;
fn rememberFeedback(receipt: trace.DmaFeedbackReceipt) void {
    std.debug.assert(feedback_count < feedback_events.len);
    feedback_events[feedback_count] = receipt;
    feedback_count += 1;
}

fn checkFeedback(preferred: []const u16, target: u64, has_table: bool) !void {
    var cursor: usize = 0;
    if (has_table) {
        try expect(feedback_events[cursor].opcode == c.ZWP_LINUX_DMABUF_FEEDBACK_V1_FORMAT_TABLE);
        cursor += 1;
    }
    try expect(feedback_events[cursor].opcode == c.ZWP_LINUX_DMABUF_FEEDBACK_V1_MAIN_DEVICE);
    const main = feedback_events[cursor].device;
    cursor += 1;
    if (preferred.len != 0) {
        try expect(feedback_events[cursor].opcode == c.ZWP_LINUX_DMABUF_FEEDBACK_V1_TRANCHE_TARGET_DEVICE);
        try expect(feedback_events[cursor].device == target);
        cursor += 1;
        try expect(feedback_events[cursor].opcode == c.ZWP_LINUX_DMABUF_FEEDBACK_V1_TRANCHE_FLAGS);
        try expect(feedback_events[cursor].flags == c.ZWP_LINUX_DMABUF_FEEDBACK_V1_TRANCHE_FLAGS_SCANOUT);
        cursor += 1;
        try expect(feedback_events[cursor].opcode == c.ZWP_LINUX_DMABUF_FEEDBACK_V1_TRANCHE_FORMATS);
        try expect(feedback_events[cursor].count == preferred.len);
        try expect(std.mem.eql(u16, feedback_events[cursor].indices[0..preferred.len], preferred));
        cursor += 1;
        try expect(feedback_events[cursor].opcode == c.ZWP_LINUX_DMABUF_FEEDBACK_V1_TRANCHE_DONE);
        cursor += 1;
    }
    try expect(feedback_events[cursor].opcode == c.ZWP_LINUX_DMABUF_FEEDBACK_V1_TRANCHE_TARGET_DEVICE);
    try expect(feedback_events[cursor].device == main);
    cursor += 1;
    try expect(feedback_events[cursor].opcode == c.ZWP_LINUX_DMABUF_FEEDBACK_V1_TRANCHE_FLAGS);
    try expect(feedback_events[cursor].flags == 0);
    cursor += 1;
    try expect(feedback_events[cursor].opcode == c.ZWP_LINUX_DMABUF_FEEDBACK_V1_TRANCHE_FORMATS);
    try expect(feedback_events[cursor].count == 11);
    try expect(std.mem.eql(u16, feedback_events[cursor].indices[0..11], &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 }));
    cursor += 1;
    try expect(feedback_events[cursor].opcode == c.ZWP_LINUX_DMABUF_FEEDBACK_V1_TRANCHE_DONE);
    cursor += 1;
    try expect(feedback_events[cursor].opcode == c.ZWP_LINUX_DMABUF_FEEDBACK_V1_DONE);
    cursor += 1;
    try std.testing.expectEqual(cursor, feedback_count);
    feedback_count = 0;
}

test "per-surface scanout feedback prefers exact renderer intersection and retires across lifecycle" {
    try setup();
    defer c.dma_finish(pool);
    feedback_count = 0;
    trace.dmabuf_feedback_receipt = rememberFeedback;
    defer trace.dmabuf_feedback_receipt = null;
    trace.bindGlobal(&c.zwp_linux_dmabuf_v1_interface, &client, pool, 4, manager);
    const requests = slots[manager].as(c.struct_zwp_linux_dmabuf_v1_interface);
    const proxy: ?*c.struct_wl_client = @ptrCast(&client);
    const surface = &surfaces[0];
    server.head_count = 2;
    server.heads[0].mode.identity = 10;
    server.heads[1].mode.identity = 20;
    const card: c.dev_t = 0x1234;
    const other_card: c.dev_t = 0x5678;
    // Includes a duplicate, an implicit layout, a plane-only layout and a
    // plane-only format. The other plane shows no ARGB8888.
    const argb = formats[0];
    const xrgb = formats[1];
    const plane_shows = [_]c.struct_dma_format{
        .{ .format = xrgb, .modifier = 0 },
        .{ .format = argb, .modifier = 0 },
        .{ .format = xrgb, .modifier = modifiers[1] },
        .{ .format = argb, .modifier = modifiers[1] },
        .{ .format = xrgb, .modifier = c.NATIVE_MOD_INVALID },
        .{ .format = xrgb, .modifier = 0xdeadbeef },
        .{ .format = c.DRM_FORMAT_XRGB2101010, .modifier = 0 },
        .{ .format = xrgb, .modifier = 0 },
    };
    const linear = [_]c.struct_dma_format{.{ .format = xrgb, .modifier = 0 }};
    c.dma_scanout_offer(&server, 0, card, &plane_shows, plane_shows.len);
    c.dma_scanout_offer(&server, 1, other_card, &linear, linear.len);
    requests.get_surface_feedback.?(proxy, &slots[manager].resource, feedback_slot, surface.base);
    try checkFeedback(&.{}, 0, true);

    // A mapped fullscreen toplevel is eligible before it allocates any
    // compatible buffer (this fixture never supplies a visual buffer).
    surface.top = &slots[0].resource;
    surface.root = surface;
    surface.map_id = 41;
    surface.fullscreen = true;
    surface.workspace_id = 1;
    server.workspace_enabled = true;
    server.workspace_id = 1;
    server.focused_window = 41;
    c.dma_scanout_refresh(&server);
    try checkFeedback(&.{ 0, 1, 3, 4 }, card, false);

    c.dma_scanout_refresh(&server);
    c.dma_scanout_offer(&server, 0, card, &plane_shows, plane_shows.len);
    server.focused_window = 0;
    c.dma_scanout_refresh(&server);
    try expect(feedback_count == 0); // neither identical parameters nor transient focus churn
    server.focused_window = 41;

    // Default feedback is never promoted, even while this window is eligible.
    const default_slot = feedback_slot + 1;
    requests.get_default_feedback.?(proxy, &slots[manager].resource, default_slot);
    try checkFeedback(&.{}, 0, true);
    trace.wl_resource_destroy(&slots[default_slot].resource);

    server.locker = &server.guard;
    c.dma_scanout_refresh(&server);
    try checkFeedback(&.{}, 0, false);
    server.locker = null;
    c.dma_scanout_refresh(&server);
    try checkFeedback(&.{ 0, 1, 3, 4 }, card, false);

    server.workspace_id = 2;
    c.dma_scanout_refresh(&server);
    try checkFeedback(&.{}, 0, false);
    server.workspace_id = 1;
    c.dma_scanout_refresh(&server);
    try checkFeedback(&.{ 0, 1, 3, 4 }, card, false);

    // A renderer failure must withdraw the old hint even when gpu_formats
    // no longer exposes it. Re-enabling a renderer alone cannot restore a
    // stale cached primary inventory.
    renderer_disabled = true;
    c.dma_scanout_refresh(&server);
    try checkFeedback(&.{}, 0, false);
    renderer_disabled = false;
    c.dma_scanout_refresh(&server);
    try expect(feedback_count == 0);
    c.dma_scanout_offer(&server, 0, card, &plane_shows, plane_shows.len);
    try checkFeedback(&.{ 0, 1, 3, 4 }, card, false);
    c.dma_scanout_offer(&server, 1, other_card, &linear, linear.len);
    try expect(feedback_count == 0);

    surface.map_id = 0;
    c.dma_scanout_refresh(&server);
    try checkFeedback(&.{}, 0, false);
    surface.map_id = 42;
    c.dma_scanout_refresh(&server);
    try expect(feedback_count == 0);
    server.focused_window = 42;
    c.dma_scanout_refresh(&server);
    try checkFeedback(&.{ 0, 1, 3, 4 }, card, false);

    // An explicit fullscreen output is authoritative. Reusing the old head
    // index for a new identity never grants its stale modifier tranche.
    surface.fullscreen_head = &server.heads[1];
    c.dma_scanout_refresh(&server);
    try checkFeedback(&.{3}, other_card, false);
    server.heads[1].mode.identity = 21;
    c.dma_scanout_refresh(&server);
    try checkFeedback(&.{}, 0, false);
    c.dma_scanout_offer(&server, 1, other_card, &linear, linear.len);
    try checkFeedback(&.{3}, other_card, false);
    c.dma_scanout_remove(&server, 1);
    try checkFeedback(&.{}, 0, false);
    surface.fullscreen_head = null;
    c.dma_scanout_refresh(&server);
    try checkFeedback(&.{ 0, 1, 3, 4 }, card, false);
    surface.fullscreen = false;
    c.dma_scanout_refresh(&server);
    try checkFeedback(&.{}, 0, false);
    surface.fullscreen = true;
    c.dma_scanout_refresh(&server);
    try checkFeedback(&.{ 0, 1, 3, 4 }, card, false);

    // A child feedback survives the manager's destruction, but not its
    // surface authority. The explicit mock signal matches real libwayland.
    trace.wl_resource_destroy(&slots[manager].resource);
    c.dma_scanout_clear(&server);
    try checkFeedback(&.{}, 0, false);
    c.dma_scanout_offer(&server, 0, card, &plane_shows, plane_shows.len);
    try checkFeedback(&.{ 0, 1, 3, 4 }, card, false);
    slots[0].destroyed();
    trace.wl_resource_destroy(&slots[0].resource);
    c.dma_scanout_clear(&server);
    try expect(feedback_count == 0);
    trace.wl_resource_destroy(&slots[feedback_slot].resource);
}
