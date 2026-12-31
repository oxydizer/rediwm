// Exercise the real request tables with a socket-free resource registry.
const std = @import("std");
const c = @import("native_scene");
const expect = std.testing.expect;
const R = [*c]c.struct_wl_resource;
const Client = ?*c.struct_wl_client;
const Interface = [*c]const c.struct_wl_interface;
const Entry = struct {
    resource: c.struct_wl_resource = .{},
    implementation: ?*const anyopaque = null,
    data: ?*anyopaque = null,
    destroy: c.wl_resource_destroy_func_t = null,
    version: c_int = 0,

    pub fn handle(self: *Entry) R {
        return &self.resource;
    }

    pub fn requests(self: *Entry, comptime T: type) *const T {
        return @ptrCast(@alignCast(self.implementation.?));
    }
};
pub var entries: [12]Entry = @splat(.{});
pub var bindings: [8]c.wl_global_bind_func_t = @splat(null);
pub var globals: usize = 0;
pub var errors: usize = 0;
pub var last_error: u32 = 0;
pub var watch_toplevel: R = null;
pub var watch_gesture: R = null;
pub var gesture_cancelled: bool = false;
pub var toplevel_close_count: usize = 0;
pub var toplevel_states: [6]u32 = @splat(0);
pub var toplevel_state_count: usize = 0;
var accesses: usize = 0;
var bytes: [22]u8 = undefined;
var stride: i32 = 11;

fn entry(r: R) *Entry {
    const resource: *c.struct_wl_resource = r;
    return @fieldParentPtr("resource", resource);
}

export fn wl_global_create(_: ?*c.struct_wl_display, _: Interface, _: c_int, _: ?*anyopaque, bind: c.wl_global_bind_func_t) ?*c.struct_wl_global {
    bindings[globals] = bind;
    globals += 1;
    return @ptrCast(&globals);
}
export fn wl_resource_create(client: Client, interface: Interface, version: c_int, id: u32) R {
    if (id == 0 and interface == &c.ext_foreign_toplevel_handle_v1_interface) {
        const index = next_handle;
        next_handle += 1;
        entries[index] = .{ .version = version };
        return entries[index].handle();
    }
    if (id >= entries.len) return null;
    entries[id] = .{ .version = version };
    entries[id].resource.client = client;
    return entries[id].handle();
}
export fn wl_resource_set_implementation(r: R, impl: ?*const anyopaque, data: ?*anyopaque, destroy: c.wl_resource_destroy_func_t) void {
    entry(r).implementation = impl;
    entry(r).data = data;
    entry(r).destroy = destroy;
}
export fn wl_resource_get_user_data(r: R) ?*anyopaque {
    return entry(r).data;
}
export fn wl_resource_destroy(r: R) void {
    if (entry(r).destroy) |gone| gone(r);
    entry(r).* = .{};
}
export fn wl_resource_instance_of(r: R, _: Interface, impl: ?*const anyopaque) c_int {
    return @intFromBool(entry(r).implementation == impl);
}
export fn wl_client_post_no_memory(_: Client) void {
    errors += 1;
}
export fn wl_resource_post_error(_: R, code: u32, _: [*c]const u8, ...) void {
    errors += 1;
    last_error = code;
}
export fn wl_client_post_implementation_error(_: Client, _: [*c]const u8, ...) void {
    errors += 1;
}
const Buffer = c.struct_wl_shm_buffer;
export fn wl_shm_buffer_get(_: R) ?*Buffer {
    return @ptrCast(&bytes);
}
export fn wl_shm_buffer_get_width(_: ?*const Buffer) i32 {
    return 2;
}
export fn wl_shm_buffer_get_height(_: ?*const Buffer) i32 {
    return 2;
}
export fn wl_shm_buffer_get_stride(_: ?*const Buffer) i32 {
    return stride;
}
export fn wl_shm_buffer_get_format(_: ?*const Buffer) u32 {
    return c.WL_SHM_FORMAT_XRGB8888;
}
export fn wl_shm_buffer_get_data(_: ?*Buffer) ?*anyopaque {
    return &bytes[1];
}
export fn wl_shm_buffer_begin_access(_: ?*Buffer) void {
    accesses += 1;
}
export fn wl_shm_buffer_end_access(_: ?*Buffer) void {
    accesses -= 1;
}

test "owned pixel survives destruction and failed resource allocation" {
    globals = 0;
    errors = 0;
    var server: c.struct_server = .{};
    try expect(c.init_pixels(&server));
    bindings[0].?(null, null, 1, 0);
    const manager = entries[0].requests(c.struct_wp_single_pixel_buffer_manager_v1_interface);
    const create = manager.create_u32_rgba_buffer.?;
    create(null, entries[0].handle(), 1, 0x80000000, 0x7fffffff, 0, 0xffffffff);
    const r = entries[1].handle();
    const image = c.snapshot(null, r).?;
    defer _ = c.pixman_image_unref(image);
    entries[1].requests(c.struct_wl_buffer_interface).destroy.?(null, r);
    try expect(c.pixman_image_get_data(image)[0] == 0xff807f00);
    create(null, entries[0].handle(), 99, 0, 0, 0, 0);
    try expect(errors == 1);
}

test "modifier uniqueness, pending state, mask replacement and detached owner" {
    globals = 0;
    errors = 0;
    var server: c.struct_server = .{};
    var surface: c.struct_surface = .{};
    var buffer: c.struct_rediwm_buffer = .{};
    surface.visual.buffer = &buffer;
    entries[2].data = &surface;
    try expect(c.init_pixels(&server));
    bindings[1].?(null, null, 1, 0);
    const get = entries[0].requests(c.struct_wp_alpha_modifier_v1_interface).get_surface.?;
    get(null, entries[0].handle(), 1, entries[2].handle());
    get(null, entries[0].handle(), 3, entries[2].handle());
    try expect(errors == 1 and last_error == c.WP_ALPHA_MODIFIER_V1_ERROR_ALREADY_CONSTRUCTED);
    const set = entries[1].requests(c.struct_wp_alpha_modifier_surface_v1_interface).set_multiplier.?;
    set(null, surface.alpha_modifier, 0x80000000);
    try expect(surface.opacity == 0 and surface.pending_opacity == 0x80000000);
    c.apply_opacity(&surface, surface.pending_opacity);
    try expect(surface.visual.mask != null and buffer.alpha_multiplier == 128.0 / 255.0);
    c.destroy_request(null, surface.alpha_modifier);
    try expect(surface.alpha_modifier == null and surface.pending_opacity == 0xffffffff);
    c.apply_opacity(&surface, surface.pending_opacity);
    try expect(surface.visual.mask == null and buffer.alpha_multiplier == 1);
    get(null, entries[0].handle(), 1, entries[2].handle());
    entries[1].data = null;
    set(null, surface.alpha_modifier, 0);
    try expect(errors == 2 and last_error == c.WP_ALPHA_MODIFIER_SURFACE_V1_ERROR_NO_SURFACE);
    c.destroy_request(null, surface.alpha_modifier);
}

test "SHM is copied by row with padding and short strides rejected" {
    errors = 0;
    stride = 11;
    @memset(bytes[1..9], 42);
    @memset(bytes[12..20], 99);
    const image = c.snapshot(null, entries[4].handle()).?;
    defer _ = c.pixman_image_unref(image);
    @memset(&bytes, 0);
    const data = c.pixman_image_get_data(image);
    try expect(data[0] == 0x2a2a2a2a and data[3] == 0x63636363 and accesses == 0);
    stride = 7;
    try expect(c.snapshot(null, entries[4].handle()) == null and errors == 1 and accesses == 0);
}

test "viewport ownership, validation and commit-time crop" {
    globals = 0;
    errors = 0;
    var server: c.struct_server = .{};
    var surface: c.struct_surface = .{ .base = entries[2].handle(), .pending_scale = 2 };
    entries[2].data = &surface;
    try expect(c.init_viewporter(&server));
    bindings[0].?(null, null, 1, 0);
    const get = entries[0].requests(c.struct_wp_viewporter_interface).get_viewport.?;
    get(null, entries[0].handle(), 1, surface.base);
    get(null, entries[0].handle(), 3, surface.base);
    try expect(errors == 1 and last_error == c.WP_VIEWPORTER_ERROR_VIEWPORT_EXISTS);
    const requests = entries[1].requests(c.struct_wp_viewport_interface);
    const r = surface.viewport;
    requests.set_destination.?(null, r, -1, 0);
    requests.set_source.?(null, r, -256, 0, 256, 256);
    try expect(errors == 3 and !surface.geometry_dirty);
    requests.set_source.?(null, r, 256, 0, 384, 256);
    var update: c.struct_update = .{};
    try expect(!c.resolve_geometry(&surface, &update) and last_error == c.WP_VIEWPORT_ERROR_BAD_SIZE);
    requests.set_destination.?(null, r, 5, 3);
    try expect(c.resolve_geometry(&surface, &update) and !surface.geometry_dirty);
    update.image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 8, 4, null, 0).?;
    defer _ = c.pixman_image_unref(update.image);
    try expect(c.resolve_geometry(&surface, &update));
    try expect(update.source.x == 2 and update.source.width == 3 and update.source.height == 2);
    try expect(update.width == 5 and update.client_height == 3);
    surface.pending_transform = c.WL_OUTPUT_TRANSFORM_90;
    try expect(!c.resolve_geometry(&surface, &update) and last_error == c.WP_VIEWPORT_ERROR_OUT_OF_BUFFER);
    requests.set_source.?(null, r, -256, -256, -256, -256);
    requests.set_destination.?(null, r, -1, -1);
    try expect(c.resolve_geometry(&surface, &update) and update.width == 2 and update.height == 4);
    surface.pending_scale = 3;
    try expect(!c.resolve_geometry(&surface, &update) and last_error == c.WL_SURFACE_ERROR_INVALID_SIZE);
    requests.destroy.?(null, r);
    try expect(surface.viewport == null and surface.geometry_dirty and surface.view.width == 0);
    get(null, entries[0].handle(), 1, surface.base);
    entries[1].data = null;
    requests.set_destination.?(null, surface.viewport, 3, 4);
    try expect(last_error == c.WP_VIEWPORT_ERROR_NO_SURFACE);
    requests.destroy.?(null, surface.viewport);
}

test "all eight output transforms preserve full-image crop and oriented axes" {
    const axes = [_][4]i32{
        .{ 1, 0, 0, 1 },  .{ 0, -1, 1, 0 }, .{ -1, 0, 0, -1 }, .{ 0, 1, -1, 0 },
        .{ -1, 0, 0, 1 }, .{ 0, 1, 1, 0 },  .{ 1, 0, 0, -1 },  .{ 0, -1, -1, 0 },
    };
    var matrix: c.pixman_transform_t = undefined;
    var crop: c.struct_rediwm_source_box = undefined;
    for (axes, 0..) |expected, transform| {
        const w: i32 = if (transform & 1 == 0) 8 else 4;
        const h: i32 = if (transform & 1 == 0) 4 else 8;
        const box: c.struct_rediwm_source_box = .{ .width = @floatFromInt(w), .height = @floatFromInt(h) };
        try expect(c.pixel_mapping(@intCast(transform), 8, 4, box, w, h, &matrix, &crop));
        try expect(crop.x == 0 and crop.y == 0 and crop.width == 8 and crop.height == 4);
        for (expected, 0..) |value, i| try expect(matrix.matrix[i / 2][i % 2] == value * 65536);
    }
    try expect(!c.pixel_mapping(8, 8, 4, .{}, 8, 4, &matrix, null));
}

var now: u64 = 0;
var resume_count: usize = 0;
var timeout: i32 = 0;
var wake: c.wl_event_loop_timer_func_t = null;
var wake_data: ?*anyopaque = null;

export fn frame_time_ns() u64 {
    return now;
}
export fn tree_resume(_: [*c]c.struct_server) void {
    resume_count += 1;
}
export fn wl_display_get_event_loop(_: ?*c.struct_wl_display) ?*c.struct_wl_event_loop {
    return @ptrCast(&globals);
}
export fn wl_event_loop_add_timer(_: ?*c.struct_wl_event_loop, callback: c.wl_event_loop_timer_func_t, data: ?*anyopaque) ?*c.struct_wl_event_source {
    wake = callback;
    wake_data = data;
    return @ptrCast(&timeout);
}
export fn wl_event_source_timer_update(_: ?*c.struct_wl_event_source, delay: c_int) c_int {
    timeout = delay;
    return 0;
}

test "timing requires a monotonic clock and constraints outlive proxies" {
    globals = 0;
    errors = 0;
    var server: c.struct_server = .{ .presentation_clock = c.CLOCK_REALTIME };
    try expect(c.pacing_init(&server) and globals == 1);
    globals = 0;
    server.presentation_clock = c.CLOCK_MONOTONIC;
    try expect(c.pacing_init(&server) and globals == 2);
    var surface: c.struct_surface = .{ .base = entries[2].handle() };
    entries[2].data = &surface;
    bindings[0].?(null, &server, 1, 0);
    bindings[1].?(null, &server, 1, 1);
    const fifo = entries[0].requests(c.struct_wp_fifo_manager_v1_interface).get_fifo.?;
    fifo(null, entries[0].handle(), 3, surface.base);
    fifo(null, entries[0].handle(), 4, surface.base);
    try expect(errors == 1 and last_error == c.WP_FIFO_MANAGER_V1_ERROR_ALREADY_EXISTS);
    const requests = entries[3].requests(c.struct_wp_fifo_v1_interface);
    requests.set_barrier.?(null, surface.fifo);
    requests.wait_barrier.?(null, surface.fifo);
    requests.destroy.?(null, surface.fifo);
    try expect(surface.fifo == null and surface.pending_pacing.set and surface.pending_pacing.wait);
    const timer = entries[1].requests(c.struct_wp_commit_timing_manager_v1_interface).get_timer.?;
    timer(null, entries[1].handle(), 4, surface.base);
    const stamp = entries[4].requests(c.struct_wp_commit_timer_v1_interface).set_timestamp.?;
    stamp(null, surface.commit_timer, 0, 0, 1_000_000_000);
    try expect(errors == 2 and last_error == c.WP_COMMIT_TIMER_V1_ERROR_INVALID_TIMESTAMP and !surface.pending_pacing.timed);
    stamp(null, surface.commit_timer, 0xffffffff, 0xffffffff, 1);
    stamp(null, surface.commit_timer, 0, 1, 0);
    try expect(errors == 3 and last_error == c.WP_COMMIT_TIMER_V1_ERROR_TIMESTAMP_EXISTS);
    c.destroy_request(null, surface.commit_timer);
    try expect(surface.commit_timer == null and surface.pending_pacing.target == std.math.maxInt(u64));
}

test "only matching visible heads release older barriers and resume asynchronously" {
    globals = 0;
    now = 10;
    resume_count = 0;
    var server: c.struct_server = .{ .head_count = 2 };
    try expect(c.pacing_init(&server));
    c.wl_list_init(&server.surfaces);
    var surface: c.struct_surface = .{ .server = &server };
    c.wl_list_insert(&server.surfaces, &surface.link);
    var update: c.struct_update = .{ .owner = &surface, .pacing = .{ .wait = true, .target = 20 } };
    c.pacing_arm(&surface);
    try expect(c.pacing_target(&update, now) == now + 50_000_000);
    try expect(c.pacing_ticket(&server, 0) == 0);
    surface.visual.visible_outputs = 2;
    server.heads[1].mode.refresh_mhz = 100_000;
    try expect(c.pacing_target(&update, now) == now + 10_000_000);
    var backend: c.struct_native_output = .{};
    server.backend = &backend;
    try expect(c.pacing_target(&update, now) == now + 20_000_000);
    const old = c.pacing_ticket(&server, 1);
    c.pacing_arm(&surface);
    c.pacing_latched(&server, 1, old);
    const latest = c.pacing_ticket(&server, 1);
    try expect(latest > old);
    c.pacing_latched(&server, 0, latest);
    try expect(surface.barrier == latest);
    c.pacing_schedule(&server, std.math.maxInt(u64));
    try expect(timeout == std.math.maxInt(c_int));
    c.pacing_schedule(&server, now + 1_000_001);
    try expect(timeout == 2);
    c.pacing_latched(&server, 1, latest);
    try expect(surface.barrier == 0 and timeout == 1 and resume_count == 0);
    try expect(wake.?(wake_data) == 0 and resume_count == 1 and server.pacing_deadline == 0);
    c.pacing_arm(&surface);
    try expect(c.pacing_target(&update, now + 20_000_000) == 20 and surface.barrier == 0);
    c.pacing_schedule(&server, now + 500);
    c.pacing_schedule(&server, 0);
    try expect(timeout == 0);
}

const List = c.struct_wl_list;
pub var notifications: List = undefined;
pub var late_events: usize = 0;
pub var events: [8]u32 = @splat(0);
pub var method_events: [8]u32 = @splat(0);
pub var grab_events: [8]u32 = @splat(0);
pub var keyboard_events: [8]u32 = @splat(0);

export fn wl_resource_get_version(r: [*c]const c.struct_wl_resource) c_int {
    return entry(@constCast(r)).version;
}
export fn wl_resource_get_link(r: R) [*c]List {
    return &r.*.link;
}
export fn wl_resource_from_link(link: [*c]List) R {
    const ptr: *List = link;
    const r: *c.struct_wl_resource = @fieldParentPtr("link", ptr);
    return r;
}
export fn wl_resource_add_destroy_listener(_: R, listener: [*c]c.struct_wl_listener) void {
    c.wl_list_insert(&notifications, &listener.*.link);
}
export fn wl_resource_get_client(r: R) Client {
    return r.*.client;
}
/// Events of each entry, and the last string that `watch_string` was sent.
pub var posted: [entries.len]u32 = @splat(0);
pub var watch_string: R = null;
pub var last_string: [33]u8 = @splat(0);
export fn wl_resource_post_event(r: R, opcode: u32, ...) void {
    for (&entries, &posted) |*item, *count| if (r == item.handle()) {
        count.* += 1;
    };
    if (watch_string != null and watch_string == r) {
        var args = @cVaStart();
        defer @cVaEnd(&args);
        const text = std.mem.span(@cVaArg(&args, [*:0]const u8));
        @memcpy(last_string[0..text.len], text);
        last_string[text.len] = 0;
    }
    if (watch_toplevel != null and watch_toplevel == r and opcode == c.XDG_TOPLEVEL_CLOSE) {
        toplevel_close_count += 1;
    }
    if (watch_toplevel != null and watch_toplevel == r and opcode == c.XDG_TOPLEVEL_CONFIGURE) {
        var args = @cVaStart();
        defer @cVaEnd(&args);
        _ = @cVaArg(&args, c_int);
        _ = @cVaArg(&args, c_int);
        const states = @cVaArg(&args, *const c.struct_wl_array);
        toplevel_state_count = states.size / @sizeOf(u32);
        const values: [*]const u32 = @ptrCast(@alignCast(states.data.?));
        @memcpy(toplevel_states[0..toplevel_state_count], values[0..toplevel_state_count]);
    }
    if (r == entries[3].handle()) events[opcode] += 1;
    if (watch_gesture != null and watch_gesture == r and opcode == c.ZWP_POINTER_GESTURE_SWIPE_V1_END) {
        var args = @cVaStart();
        defer @cVaEnd(&args);
        _ = @cVaArg(&args, u32);
        _ = @cVaArg(&args, u32);
        gesture_cancelled = @cVaArg(&args, i32) != 0;
    }
    if (r == entries[6].handle()) {
        late_events += 1;
        if (opcode < method_events.len) method_events[opcode] += 1;
    }
    if (r == entries[7].handle() and opcode < grab_events.len) grab_events[opcode] += 1;
    if (r == entries[10].handle() and opcode < keyboard_events.len) keyboard_events[opcode] += 1;
    if (r == entries[2].handle() and opcode == c.WL_OUTPUT_DONE) output_done += 1;
}

fn queueFeedback(server: *c.struct_server, surface: *c.struct_surface) void {
    globals = 0;
    events = @splat(0);
    c.wl_list_init(&notifications);
    c.wl_list_init(&server.surfaces);
    c.wl_list_init(&server.output_bindings);
    c.wl_list_init(&surface.feedback);
    c.wl_list_init(&surface.pending_feedback);
    c.wl_list_insert(&server.surfaces, &surface.link);
    surface.visual.visible_outputs = 1;
    entries[2].data = surface;
    std.debug.assert(c.init_presentation(server, c.CLOCK_MONOTONIC));
    bindings[2].?(null, server, 2, 0);
    const requests = entries[0].requests(c.struct_wp_presentation_interface);
    requests.feedback.?(null, entries[0].handle(), entries[2].handle(), 3);
    requests.destroy.?(null, entries[0].handle());
    c.wl_list_insert_list(&surface.feedback, &surface.pending_feedback);
    c.wl_list_init(&surface.pending_feedback);
}

test "presentation wins once across two submissions and filters output clients" {
    var server: c.struct_server = .{};
    var surface: c.struct_surface = .{};
    queueFeedback(&server, &surface);
    try expect(entries[3].version == 2);
    for (entries[4..7], 0..) |*output, i| {
        output.data = &server.heads[i / 2];
        output.resource.client = if (i == 1) @ptrCast(&globals) else null;
        c.wl_list_insert(&server.output_bindings, &output.resource.link);
    }
    var first: List = undefined;
    var second: List = undefined;
    try expect(c.sample_feedback(&server, &first, 0));
    try expect(c.sample_feedback(&server, &second, 0));
    c.discard_feedback(&surface.feedback);
    try expect(c.wl_list_empty(&first) == 0 and c.wl_list_empty(&second) == 0);
    c.presented(&server, &second, 0, 1, 2, 3, 0, 4, 0);
    try expect(c.wl_list_empty(&first) != 0 and c.wl_list_empty(&second) != 0);
    try expect(c.wl_list_empty(&notifications) != 0);
    try expect(events[0] == 1 and events[1] == 1 and events[2] == 0);
}

test "discard waits for final sample, retry survives and surface loss unlinks samples" {
    var server: c.struct_server = .{};
    var surface: c.struct_surface = .{};
    var a: List = undefined;
    var b: List = undefined;
    queueFeedback(&server, &surface);
    try expect(c.sample_feedback(&server, &a, 0));
    c.discard_samples(&a, true);
    try expect(events[2] == 0 and c.wl_list_empty(&surface.feedback) == 0);
    try expect(c.sample_feedback(&server, &a, 0));
    try expect(c.sample_feedback(&server, &b, 0));
    c.discard_samples(&a, false);
    try expect(events[2] == 0);
    c.discard_samples(&b, false);
    try expect(events[2] == 1 and c.wl_list_empty(&notifications) != 0);
    queueFeedback(&server, &surface);
    try expect(c.sample_feedback(&server, &a, 0));
    const link: *List = notifications.next;
    const listener: *c.struct_wl_listener = @fieldParentPtr("link", link);
    listener.notify.?(listener, null);
    try expect(events[2] == 1 and c.wl_list_empty(&a) != 0 and c.wl_list_empty(&surface.feedback) != 0);
    queueFeedback(&server, &surface);
    surface.visual.visible_outputs = 0;
    try expect(c.sample_feedback(&server, &a, 0));
    try expect(events[2] == 1 and c.wl_list_empty(&a) != 0);
}

var output_done: u32 = 0;
export fn wl_resource_set_user_data(r: R, data: ?*anyopaque) void {
    entry(r).data = data;
}

test "fractional scale follows highest geometric membership and suppresses repeats" {
    globals = 0;
    errors = 0;
    events = @splat(0);
    var server: c.struct_server = .{ .head_count = 2 };
    server.heads[0].mode.scale = 120;
    server.heads[1].mode.scale = 180;
    server.heads[1].index = 1;
    var surface: c.struct_surface = .{ .server = &server, .fullscreen = true, .fullscreen_head = &server.heads[1], .base = entries[2].handle() };
    entries[2].data = &surface;
    try expect(c.scale_init(&server));
    bindings[0].?(null, &server, 1, 0);
    const get = entries[0].requests(c.struct_wp_fractional_scale_manager_v1_interface).get_fractional_scale.?;
    get(null, entries[0].handle(), 3, surface.base);
    get(null, entries[0].handle(), 4, surface.base);
    try expect(errors == 1 and surface.preferred_scale == 180);
    c.scale_membership(&surface, 3);
    try expect(events[0] == 1);
    c.scale_membership(&surface, 1);
    try expect(events[0] == 2 and surface.preferred_scale == 120);
    c.destroy_request(null, surface.fractional);
    try expect(surface.fractional == null and surface.preferred_scale == 0);
    c.scale_membership(null, 0);
}

test "logical output completion follows negotiated version and survives hot removal" {
    for (1..4) |version| {
        globals = 0;
        events = @splat(0);
        output_done = 0;
        var server: c.struct_server = .{};
        const head = &server.heads[0];
        head.server = &server;
        c.wl_list_init(&head.logical_outputs);
        entries[2] = .{ .version = 2, .data = head };
        try expect(c.scale_init(&server));
        bindings[1].?(null, &server, @intCast(version), 0);
        const get = entries[0].requests(c.struct_zxdg_output_manager_v1_interface).get_xdg_output.?;
        get(null, entries[0].handle(), 3, entries[2].handle());
        try expect(events[0] == 1 and events[1] == 1);
        try expect(events[2] == @intFromBool(version < 3) and output_done == @intFromBool(version == 3));
        try expect(events[3] == @intFromBool(version >= 2) and events[4] == events[3]);
        c.logical_outputs_update(head);
        try expect(events[0] == 2 and events[1] == 2);
        c.logical_outputs_remove(head);
        c.logical_outputs_update(head);
        try expect(entries[3].data == null and events[0] == 2);
        c.destroy_request(null, entries[3].handle());
        entries[2].data = null;
        get(null, entries[0].handle(), 3, entries[2].handle());
        try expect(events[0] == 2);
        c.destroy_request(null, entries[3].handle());
    }
}

var next_handle: usize = 3;
test "locked sessions hide new mappings and reuse never revives a closed handle" {
    globals = 0;
    next_handle = 3;
    events = @splat(0);
    var lock: c.struct_lock = .{};
    var server: c.struct_server = .{ .locker = &lock, .newest_window = 1 };
    c.wl_list_init(&server.surfaces);
    var title = "old".*;
    var surface: c.struct_surface = .{ .base = entries[2].handle(), .top = entries[1].handle(), .map_id = 1, .title = &title };
    c.wl_list_insert(&server.surfaces, &surface.link);
    try expect(c.foreign_init(&server));
    bindings[0].?(null, &server, 1, 0);
    c.foreign_sync(&server);
    try expect(next_handle == 3);
    server.locker = null;
    c.foreign_sync(&server);
    const old = entries[3].handle();
    try expect(c.foreign_handle_id(old) == 1 and events[4] == 1 and events[1] == 1);
    c.foreign_sync(&server);
    try expect(events[1] == 1);
    server.locker = &lock;
    title[0] = 'b';
    c.foreign_sync(&server);
    try expect(events[1] == 1);
    server.locker = null;
    c.foreign_sync(&server);
    try expect(events[1] == 2 and events[2] == 2 and events[3] == 1);
    server.newest_window = 2;
    surface.map_id = 2;
    c.foreign_sync(&server);
    try expect(events[0] == 1 and c.foreign_handle_id(old) == 0 and c.foreign_handle_id(entries[4].handle()) == 2);
    const sub = entries[0].requests(c.struct_ext_foreign_toplevel_list_v1_interface);
    sub.stop.?(null, entries[0].handle());
    sub.stop.?(null, entries[0].handle());
    server.newest_window = 3;
    surface.map_id = 3;
    c.foreign_sync(&server);
    try expect(next_handle == 5 and c.wl_list_empty(&server.handles) != 0);
    c.destroy_request(null, old);
    c.destroy_request(null, entries[4].handle());
    sub.destroy.?(null, entries[0].handle());
    try expect(c.wl_list_empty(&server.subscriptions) != 0);
}

const Surface = c.struct_surface;
export fn map_content(_: *Surface) void {}
export fn desktop_windows_changed(_: *c.struct_server) void {}
export fn desktop_changed(_: *c.struct_server) void {}
export fn repaint(_: *c.struct_server) void {}
export fn frame_time_ms() u32 {
    return 0;
}
export fn pointer_relative(_: *c.struct_seat, _: u64, _: f64, _: f64, _: f64, _: f64) void {}
export const seat_pointer_events: c.struct_wl_pointer_listener = .{};
export fn seat_cancel_buttons(_: *c.struct_seat) void {}

test "modal ownership rejects cycles, orders transients and restores focus" {
    globals = 0;
    errors = 0;
    var server: c.struct_server = .{ .focused_window = 1 };
    server.heads[0].box = .{ .width = 100, .height = 80 };
    c.wl_list_init(&server.popups);
    c.wl_list_init(&server.surfaces);
    const scene = c.rediwm_scene_create(null, null);
    defer c.rediwm_scene_destroy(scene);
    var buffer: c.struct_rediwm_buffer = .{ .image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 1, 1, null, 0).? };
    defer _ = c.pixman_image_unref(buffer.image);
    var windows: [3]Surface = @splat(.{});
    for (&windows, 0..) |*win, i| {
        win.server = &server;
        win.tree = c.rediwm_tree_create(&scene.*.tree);
        win.visual.buffer = &buffer;
        win.map_id = i + 1;
        win.base = entries[i + 1].handle();
        win.top = win.base;
        entries[i + 1].data = win;
        c.wl_list_insert(&server.surfaces, &win.link);
    }
    const parent = &windows[0];
    const dialog = &windows[1];
    const child = &windows[2];
    try expect(c.window_set_owner(dialog, parent));
    try expect(c.window_set_owner(child, dialog));
    c.window_parent(null, parent.top, child.top);
    try expect(errors == 1 and last_error == c.XDG_TOPLEVEL_ERROR_INVALID_PARENT and parent.owner == null);
    try expect(c.window_owner(child) == parent);
    parent.window.geometry = .{ .x = 70, .y = 10, .width = 80, .height = 60 };
    dialog.window.geometry = .{ .x = 2, .y = 1, .width = 30, .height = 20 };
    // Classic centers a dialog only while it holds its owner.
    server.head_count = 1;
    c.window_place_dialog(dialog);
    try expect(dialog.tree.*.node.x == 98 and dialog.tree.*.node.y == 39);
    dialog.modal = true;
    c.window_place_dialog(dialog);
    try expect(dialog.tree.*.node.x == 68 and dialog.tree.*.node.y == 29 and server.pending_focus == 2);
    dialog.modal = false;
    server.head_count = 0;
    c.window_raise(dialog);
    try expect(parent.tree.*.node.link.next == &dialog.tree.*.node.link);
    try expect(dialog.tree.*.node.link.next == &child.tree.*.node.link);
    try expect(c.init_dialogs(&server));
    bindings[0].?(null, &server, 1, 0);
    const get = entries[0].requests(c.struct_xdg_wm_dialog_v1_interface).get_xdg_dialog.?;
    get(null, entries[0].handle(), 4, dialog.top);
    get(null, entries[0].handle(), 5, dialog.top);
    try expect(errors == 2 and last_error == c.XDG_WM_DIALOG_V1_ERROR_ALREADY_USED);
    const requests = entries[4].requests(c.struct_xdg_dialog_v1_interface);
    requests.set_modal.?(null, dialog.dialog);
    child.modal = true;
    try expect(c.window_modal(parent) == child);
    parent.minimized = true;
    c.window_refresh(&server);
    try expect(c.window_modal(parent) == parent and !child.tree.*.node.enabled);
    parent.minimized = false;
    requests.destroy.?(null, dialog.dialog);
    try expect(!dialog.modal and dialog.dialog == null);
    server.focused_window = 2;
    c.window_unparent(dialog);
    try expect(child.owner == parent and dialog.owner == null and server.pending_focus == 1);
    try expect(child.tree.*.node.enabled);
}

test "the system bell reaches the desktop unless the session is locked" {
    globals = 0;
    const Heard = struct {
        var count: u32 = 0;
        fn ring(_: ?*anyopaque) callconv(.c) void {
            count += 1;
        }
    };
    const host: c.struct_desktop_host = .{ .system_bell = Heard.ring };
    var server: c.struct_server = .{};
    try expect(c.init_system_bell(&server));
    bindings[0].?(null, &server, 1, 0);
    const ring = entries[0].requests(c.struct_xdg_system_bell_v1_interface).ring.?;
    ring(null, entries[0].handle(), null);
    try expect(Heard.count == 0);
    server.desktop_input = &host;
    ring(null, entries[0].handle(), null);
    try expect(Heard.count == 1);
    var lock: u32 = 0;
    server.locker = @ptrCast(@alignCast(&lock));
    ring(null, entries[0].handle(), null);
    try expect(Heard.count == 1);
}

test "decoration objects are unique, validated and never outlive their toplevel" {
    globals = 0;
    errors = 0;
    var server: c.struct_server = .{};
    try expect(c.init_decorations(&server));
    var surface: c.struct_surface = .{ .server = &server, .top = entries[2].handle() };
    entries[2].data = &surface;
    bindings[0].?(null, &server, 1, 0);
    const get = entries[0].requests(c.struct_zxdg_decoration_manager_v1_interface).get_toplevel_decoration.?;
    var image: u32 = 0;
    surface.latest = @ptrCast(&image);
    get(null, entries[0].handle(), 1, surface.top);
    try expect(errors == 1 and last_error == c.ZXDG_TOPLEVEL_DECORATION_V1_ERROR_UNCONFIGURED_BUFFER and surface.decoration == null);
    surface.latest = null;
    get(null, entries[0].handle(), 1, surface.top);
    try expect(errors == 1 and surface.decoration == entries[1].handle());
    get(null, entries[0].handle(), 3, surface.top);
    try expect(errors == 2 and last_error == c.ZXDG_TOPLEVEL_DECORATION_V1_ERROR_ALREADY_CONSTRUCTED);
    const requests = entries[1].requests(c.struct_zxdg_toplevel_decoration_v1_interface);
    requests.set_mode.?(null, surface.decoration, 7);
    try expect(errors == 3 and last_error == c.ZXDG_TOPLEVEL_DECORATION_V1_ERROR_INVALID_MODE and surface.decoration_request == 0);
    requests.set_mode.?(null, surface.decoration, c.ZXDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE);
    try expect(surface.decoration_request == c.ZXDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE);
    requests.unset_mode.?(null, surface.decoration);
    try expect(surface.decoration_request == 0);
    c.window_requests.destroy.?(null, surface.top);
    try expect(errors == 4 and last_error == c.ZXDG_TOPLEVEL_DECORATION_V1_ERROR_ORPHANED and surface.top != null);
    requests.destroy.?(null, surface.decoration);
    try expect(errors == 4 and surface.decoration == null);
    entries[2] = .{};
}

// The actual xdg-dialog requests and window_focus configure path supply
// modal status and MRU rank, not a standalone imitation of that policy.
test "modal sibling resolution follows actual focus history before map order" {
    globals = 0;
    errors = 0;
    watch_toplevel = null;
    var server: c.struct_server = .{};
    server.heads[0].box = .{ .width = 100, .height = 80 };
    c.wl_list_init(&server.popups);
    c.wl_list_init(&server.surfaces);
    const scene = c.rediwm_scene_create(null, null);
    defer c.rediwm_scene_destroy(scene);
    var buffer: c.struct_rediwm_buffer = .{ .image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 1, 1, null, 0).? };
    defer _ = c.pixman_image_unref(buffer.image);
    var wins: [5]Surface = @splat(.{});
    for (&wins, 0..) |*win, i| {
        win.server = &server;
        win.root = win;
        win.tree = c.rediwm_tree_create(&scene.*.tree);
        win.visual.buffer = &buffer;
        win.map_id = i + 1;
        win.base = entries[i + 1].handle();
        win.role = win.base;
        win.top = win.base;
        entries[i + 1].data = win;
        c.wl_list_insert(&server.surfaces, &win.link);
    }
    defer {
        for (&wins, 0..) |*win, i| {
            c.wl_array_release(&win.serials);
            entries[i + 1] = .{};
        }
        entries[0] = .{};
        for (entries[6..9]) |*item| item.* = .{};
    }
    const owner = &wins[0];
    const older = &wins[1];
    const newer = &wins[2];
    const nested = &wins[3];
    const nonmodal = &wins[4];
    c.window_parent(null, older.top, owner.top);
    c.window_parent(null, newer.top, owner.top);
    c.window_parent(null, nested.top, older.top);
    c.window_parent(null, nonmodal.top, owner.top);
    try expect(errors == 0 and older.owner == owner and newer.owner == owner and nested.owner == older and nonmodal.owner == owner);
    try expect(c.init_dialogs(&server));
    bindings[0].?(null, &server, 1, 0);
    const get = entries[0].requests(c.struct_xdg_wm_dialog_v1_interface).get_xdg_dialog.?;
    for ([_]*Surface{ older, newer, nested }, 6..) |win, id| {
        get(null, entries[0].handle(), @intCast(id), win.top);
        entries[id].requests(c.struct_xdg_dialog_v1_interface).set_modal.?(null, win.dialog);
    }
    try expect(errors == 0 and c.window_modal(owner) == newer); // never-focused tie
    c.window_focus(&server, newer);
    c.window_focus(&server, older);
    try expect(older.focus_order > newer.focus_order);
    try expect(c.window_modal(owner) == nested);
    c.window_focus(&server, nested);
    try expect(c.window_modal(owner) == nested);
    c.window_focus(&server, newer);
    try expect(newer.focus_order > older.focus_order and c.window_modal(owner) == newer);
    // A high-ranked shelf/toolbox without modal authority never steals focus.
    c.window_focus(&server, nonmodal);
    try expect(nonmodal.focus_order > newer.focus_order and c.window_modal(owner) == newer);
    newer.minimized = true;
    try expect(c.window_modal(owner) == nested);
    newer.minimized = false;
    // A retired mapping must not win because of its stored recency.
    newer.map_id = 0;
    try expect(c.window_modal(owner) == nested);
    newer.map_id = 3;
    const requests = entries[7].requests(c.struct_xdg_dialog_v1_interface);
    requests.unset_modal.?(null, newer.dialog);
    try expect(c.window_modal(owner) == nested);
    requests.set_modal.?(null, newer.dialog);
    try expect(c.window_modal(owner) == newer);
    owner.minimized = true;
    try expect(c.window_modal(owner) == owner); // no effectively visible child
    owner.minimized = false;
    try expect(c.window_modal(owner) == newer);
}

var activations: usize = 0;
const fake_name = "00000000000000000000000000000001";
export fn native_activation_token(name: [*]u8, capacity: usize) bool {
    if (capacity != fake_name.len + 1) return false;
    @memcpy(name[0..fake_name.len], fake_name);
    name[fake_name.len] = 0;
    return true;
}
export fn seat_activate_window(_: *c.struct_seat, _: *Surface) void {
    activations += 1;
}

test "activation requires a focused serial and consumes even denied tokens" {
    var server: c.struct_server = .{ .focused_window = 42 };
    c.wl_list_init(&server.popups);
    var grab_surface: Surface = .{};
    grab_surface.popup.resource = entries[7].handle();
    entries[7].data = &grab_surface;
    defer entries[7] = .{};
    c.wl_list_insert(&server.popups, &grab_surface.popup.link);
    var seat: c.struct_seat = .{ .server = &server };
    var source: Surface = .{ .base = entries[1].handle(), .map_id = 42 };
    var target: Surface = .{ .server = &server, .base = entries[2].handle(), .map_id = 43, .top = entries[2].handle() };
    var buffer: c.struct_rediwm_buffer = .{ .image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 1, 1, null, 0).? };
    defer _ = c.pixman_image_unref(buffer.image);
    target.visual.buffer = &buffer;
    var lock: c.struct_lock = .{};
    const client: Client = @ptrCast(&server);
    const other: Client = @ptrCast(&seat);
    seat.focus = &source;
    source.root = &source;
    entries[1].data = &source;
    entries[1].resource.client = client;
    entries[2].data = &target;
    entries[5].data = &seat;
    globals = 0;
    now = 100;
    activations = 0;
    try expect(c.activation_init(&seat));
    bindings[0].?(client, &seat, 1, 0);
    const manager = entries[0].requests(c.struct_xdg_activation_v1_interface);
    const r = entries[0].handle();
    const Case = enum { wrong_client, missing_seat, wrong_serial, stale_focus, locked_issue, locked_target, grabbed, buttons, expired, allowed };
    for (std.meta.tags(Case), 1..) |scenario, index| {
        const serial: u32 = @intCast(index);
        errors = 0;
        c.remember_input(&seat, source.base, serial);
        manager.get_activation_token.?(client, r, 4);
        const token = entries[4].requests(c.struct_xdg_activation_token_v1_interface);
        const t = entries[4].handle();
        if (scenario != .missing_seat) token.set_serial.?(client, t, if (scenario == .wrong_serial) 456 else serial, entries[5].handle());
        token.set_surface.?(client, t, source.base);
        token.set_app_id.?(client, t, "advisory");
        if (scenario == .stale_focus) server.focused_window = 43;
        if (scenario == .locked_issue) server.locker = &lock;
        token.commit.?(if (scenario == .wrong_client) other else client, t);
        token.commit.?(client, t);
        try expect(errors == 1 and last_error == c.XDG_ACTIVATION_TOKEN_V1_ERROR_ALREADY_USED);
        token.destroy.?(client, t);
        server.focused_window = 42;
        server.locker = if (scenario == .locked_target) &lock else null;
        grab_surface.popup.grabbed = scenario == .grabbed;
        seat.buttons = @intFromBool(scenario == .buttons);
        if (scenario == .expired) now += 10_000_000_000;
        manager.activate.?(other, r, fake_name, target.base);
        server.locker = null;
        grab_surface.popup.grabbed = false;
        seat.buttons = 0;
        manager.activate.?(other, r, fake_name, target.base);
        try expect(activations == @intFromBool(scenario == .allowed));
        // A known token that may not activate asks for attention, once.
        try expect(target.attention == switch (scenario) {
            .locked_target, .expired, .allowed => false,
            else => true,
        });
        target.attention = false;
    }
    manager.destroy.?(client, r);
}

var removed_timers: usize = 0;
export fn wl_event_source_remove(_: ?*c.struct_wl_event_source) c_int {
    removed_timers += 1;
    return 0;
}
fn publish(_: [*c]c.struct_server) callconv(.c) bool {
    return true;
}

test "idle inhibition follows visibility and lock input stays private" {
    globals = 0;
    events = @splat(0);
    now = 10;
    removed_timers = 0;
    c.wl_list_init(&notifications);
    var lock: c.struct_lock = .{};
    var server: c.struct_server = .{ .publish = publish };
    var seat: c.struct_seat = .{ .server = &server };
    var surface: Surface = .{ .base = entries[4].handle(), .top = entries[4].handle() };
    surface.root = &surface;
    entries[4].data = &surface;
    entries[2].data = &seat;
    try expect(c.idle_init(&seat));
    bindings[0].?(null, &seat, 2, 0);
    bindings[1].?(null, &seat, 1, 1);
    const notifier = entries[0].requests(c.struct_ext_idle_notifier_v1_interface);
    const inhibit = entries[1].requests(c.struct_zwp_idle_inhibit_manager_v1_interface).create_inhibitor.?;
    notifier.get_idle_notification.?(null, entries[0].handle(), 3, 3, entries[2].handle());
    try expect(timeout == 3);
    now += 1_500_000;
    try expect(wake.?(wake_data) == 0 and timeout == 2 and events[0] == 0);
    now += 1_500_000;
    try expect(wake.?(wake_data) == 0 and events[0] == 1);
    server.locker = &lock;
    c.idle_activity(&seat);
    try expect(events[1] == 0);
    server.locker = null;
    inhibit(null, entries[1].handle(), 5, surface.base);
    try expect(!seat.inhibited);
    surface.visual.visible_outputs = 1;
    c.idle_sync(&seat);
    try expect(seat.inhibited and events[1] == 1 and timeout == 0);
    c.destroy_request(null, entries[3].handle());
    notifier.get_input_idle_notification.?(null, entries[0].handle(), 3, 0, entries[2].handle());
    try expect(timeout == 1 and wake.?(wake_data) == 0 and events[0] == 2);
    c.idle_activity(&seat);
    try expect(events[1] == 2);
    const link: *List = notifications.next;
    const listener: *c.struct_wl_listener = @fieldParentPtr("link", link);
    listener.notify.?(listener, null);
    try expect(!seat.inhibited and c.wl_list_empty(&notifications) != 0);
    c.destroy_request(null, entries[5].handle());
    c.destroy_request(null, entries[3].handle());
    try expect(removed_timers == 2 and c.wl_list_empty(&seat.inhibitors) != 0 and c.wl_list_empty(&seat.watches) != 0);
}

test {
    _ = @import("cursor.zig");
    _ = @import("touch.zig");
    _ = @import("color.zig");
    _ = @import("conversion.zig");
    _ = @import("text.zig");
    _ = @import("selection.zig");
    _ = @import("lock.zig");
    _ = @import("xdg_foreign.zig");
    _ = @import("security.zig");
    _ = @import("layer.zig");
    _ = @import("popup.zig");
    _ = @import("window.zig");
    _ = @import("output_geometry.zig");
    _ = @import("output_membership.zig");
    _ = @import("output_layout.zig");
    _ = @import("shortcuts_inhibit.zig");
    _ = @import("gestures.zig");
    _ = @import("hints.zig");
}

test "trusted shell activation tokens require active unlocked desktop focus" {
    var server: c.struct_server = .{};
    c.wl_list_init(&server.popups);
    var seat: c.struct_seat = .{ .server = &server, .active = true, .desktop_focus = true };
    server.seat = &seat;
    var name: [33]u8 = @splat(0);
    try expect(!c.desktop_activation_token(&server, &name, name.len - 1));
    try expect(c.desktop_activation_token(&server, &name, name.len));
    try expect(std.mem.eql(u8, std.mem.sliceTo(&name, 0), fake_name) and seat.activation.granted.next == 1);
    seat.desktop_focus = false;
    try expect(!c.desktop_activation_token(&server, &name, name.len));
    seat.desktop_focus = true;
    seat.buttons = 1;
    try expect(!c.desktop_activation_token(&server, &name, name.len));
    seat.buttons = 0;
    server.locker = @ptrCast(@alignCast(&server));
    try expect(!c.desktop_activation_token(&server, &name, name.len) and seat.activation.granted.next == 1);
}

test "notification activation grants one physical click token without desktop focus" {
    var server: c.struct_server = .{};
    c.wl_list_init(&server.popups);
    var seat: c.struct_seat = .{ .server = &server, .active = true };
    server.seat = &seat;
    var name: [33]u8 = @splat(0);
    try expect(!c.desktop_notification_activation_token(&server, &name, name.len));
    seat.notification_dispatch = true;
    try expect(!c.desktop_activation_token(&server, &name, name.len)); // Unchanged existing gate.
    try expect(c.desktop_notification_activation_token(&server, &name, name.len));
    try expect(!seat.notification_dispatch and seat.activation.granted.next == 1);
    try expect(!c.desktop_notification_activation_token(&server, &name, name.len));
    seat.notification_dispatch = true;
    seat.buttons = 1;
    try expect(!c.desktop_notification_activation_token(&server, &name, name.len));
    seat.buttons = 0;
    server.locker = @ptrCast(@alignCast(&server));
    try expect(!c.desktop_notification_activation_token(&server, &name, name.len));
    try expect(seat.activation.granted.next == 1);
}
