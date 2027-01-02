// Replays image-copy capture: sources, sessions, staging, presentation, locks
// and object loss. Copied pixels are part of the trace. The expected hash was
// recorded from the original capture.c at 49a3a2cd.
const std = @import("std");
const c = @import("native_scene");
const trace = @import("trace.zig");
const expect = std.testing.expect;
const Surface = c.struct_surface;
const Server = c.struct_server;
const Image = c.pixman_image_t;
const Resource = trace.Resource;
const recorded: u64 = 11414440990632133038;

const calls = trace.Log(enum { repaint, changed, compose, cursor, copied, submit, requested, state });
const log = calls.log;
const slots = &trace.slots;

// Resource slots.
const buffer_slot = 0;
const head_slot = 4;
const output_manager = 6;
const window_manager = 7;
const copy_manager = 8;
const source_slot = 9;
const session_slot = 13;
const frame_slot = 17;
const cursor_slot = 21;

const Shm = struct { width: i32, height: i32, stride: i32, format: u32, pixels: [64 * 64 * 4]u8 = @splat(0) };
var shm: [4]Shm = undefined;
var server: Server = undefined;
var heads: [2]c.struct_output_head = undefined;
var surfaces: [2]Surface = undefined;
var bounds: [2]c.struct_rediwm_snap = undefined;
var backend: c.struct_native_output = undefined;
var word: u64 align(16) = 0;
var foreign: u64 = 0;
var compose_fails = false;
var cursor_fails = false;
var ticket: u64 = 0;

export fn repaint(_: *Server) void {
    log(.repaint, .{});
}
export fn desktop_changed(_: *Server) void {
    log(.changed, .{});
}
export fn foreign_handle_id(_: Resource) u64 {
    return foreign;
}
export fn window_bounds(surface: *Surface) c.struct_rediwm_snap {
    return bounds[surface.map_id - 1];
}
fn fill(image: ?*Image, seed: u32) void {
    const count: usize = @intCast(@divExact(c.pixman_image_get_stride(image), 4) * c.pixman_image_get_height(image));
    for (c.pixman_image_get_data(image)[0..count], 0..) |*pixel, i| pixel.* = seed *% 0x01000193 +% @as(u32, @truncate(i));
}
export fn compose_window(surface: *Surface, image: ?*Image, box: c.struct_rediwm_snap) bool {
    log(.compose, .{ surface.map_id, box.x, box.y, box.width, box.height });
    fill(image, @intCast(surface.map_id));
    return !compose_fails;
}
fn paintCursor(_: [*c]Server, head: c_uint, window: [*c]Surface, image: ?*Image) callconv(.c) bool {
    log(.cursor, .{ head, window != null });
    c.pixman_image_get_data(image)[0] = 0xffffffff;
    return !cursor_fails;
}
fn publish(_: [*c]Server) callconv(.c) bool {
    return true;
}

// Shell-only acquisition fixtures. The protocol replay does not use these
// callbacks, so its recorded event stream remains unchanged.
var shot_timer: c.wl_event_loop_timer_func_t = null;
var shot_data: ?*anyopaque = null;
var timer_word: u64 align(16) = 0;
export fn wl_display_get_event_loop(_: ?*c.struct_wl_display) ?*c.struct_wl_event_loop {
    return @ptrCast(&timer_word);
}
export fn wl_event_loop_add_timer(_: ?*c.struct_wl_event_loop, callback: c.wl_event_loop_timer_func_t, data: ?*anyopaque) ?*c.struct_wl_event_source {
    shot_timer = callback;
    shot_data = data;
    return @ptrCast(&timer_word);
}
export fn wl_event_source_timer_update(_: ?*c.struct_wl_event_source, milliseconds: c_int) c_int {
    std.debug.assert(milliseconds == 3000);
    return 0;
}
export fn wl_event_source_remove(_: ?*c.struct_wl_event_source) c_int {
    shot_timer = null;
    shot_data = null;
    return 0;
}
export fn window_visible(surface: ?*Surface) bool {
    const live_surface = surface orelse return false;
    return live_surface.base != null and !live_surface.minimized;
}
export fn output_pixels(head: *const c.struct_output_head, logical: c.struct_rediwm_snap) c.struct_rediwm_snap {
    const sx = @divExact(head.pixels.width, head.box.width);
    const sy = @divExact(head.pixels.height, head.box.height);
    return .{ .x = head.pixels.x + (logical.x - head.box.x) * sx, .y = head.pixels.y + (logical.y - head.box.y) * sy, .width = logical.width * sx, .height = logical.height * sy };
}

fn shmOf(buffer: ?*c.struct_wl_shm_buffer) *Shm {
    return @ptrCast(@alignCast(buffer.?));
}
export fn wl_shm_buffer_get(resource: Resource) ?*c.struct_wl_shm_buffer {
    // The last buffer stands for one that is not shared memory.
    const i = trace.number(resource);
    return if (i == 3) null else @ptrCast(&shm[i]);
}
export fn wl_shm_buffer_get_width(buffer: ?*c.struct_wl_shm_buffer) i32 {
    return shmOf(buffer).width;
}
export fn wl_shm_buffer_get_height(buffer: ?*c.struct_wl_shm_buffer) i32 {
    return shmOf(buffer).height;
}
export fn wl_shm_buffer_get_stride(buffer: ?*c.struct_wl_shm_buffer) i32 {
    return shmOf(buffer).stride;
}
export fn wl_shm_buffer_get_format(buffer: ?*c.struct_wl_shm_buffer) u32 {
    return shmOf(buffer).format;
}
export fn wl_shm_buffer_get_data(buffer: ?*c.struct_wl_shm_buffer) ?*anyopaque {
    return &shmOf(buffer).pixels;
}
export fn wl_shm_buffer_begin_access(_: ?*c.struct_wl_shm_buffer) void {}
export fn wl_shm_buffer_end_access(buffer: ?*c.struct_wl_shm_buffer) void {
    const digest = std.hash.Wyhash.hash(0, &shmOf(buffer).pixels);
    log(.copied, .{@as(u32, @truncate(digest))});
}
export fn wl_resource_set_user_data(resource: Resource, data: ?*anyopaque) void {
    slots[trace.number(resource)].data = data;
}

fn eventArguments(slot: usize, opcode: u32) usize {
    const interface = slots[slot].interface;
    if (interface == &c.ext_image_copy_capture_session_v1_interface) return switch (opcode) {
        c.EXT_IMAGE_COPY_CAPTURE_SESSION_V1_BUFFER_SIZE => 2,
        c.EXT_IMAGE_COPY_CAPTURE_SESSION_V1_SHM_FORMAT => 1,
        else => 0,
    };
    return switch (opcode) {
        c.EXT_IMAGE_COPY_CAPTURE_FRAME_V1_DAMAGE => 4,
        c.EXT_IMAGE_COPY_CAPTURE_FRAME_V1_PRESENTATION_TIME => 3,
        c.EXT_IMAGE_COPY_CAPTURE_FRAME_V1_FAILED, c.EXT_IMAGE_COPY_CAPTURE_FRAME_V1_TRANSFORM => 1,
        else => 0,
    };
}

fn live(slot: usize) bool {
    return slots[slot].requests != null;
}

fn setup() !void {
    trace.reset();
    trace.event_arguments = eventArguments;
    backend = .{ .paint_cursor = paintCursor };
    server = .{ .publish = publish, .desktop_input = @ptrCast(@alignCast(&word)), .backend = &backend, .presentation_available = true };
    server.output = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 96, 48, null, 0);
    fill(server.output, 77);
    c.wl_list_init(&server.captures);
    c.wl_list_init(&server.surfaces);
    for (&heads, 0..) |*head, i| {
        head.* = .{ .index = @intCast(i), .global = @ptrCast(&word), .pixels = .{ .x = @intCast(i * 48), .width = 48, .height = 48 } };
        slots[head_slot + i].data = head;
    }
    for (&surfaces, &bounds, 0..) |*surface, *box, i| {
        surface.* = .{ .server = &server, .root = surface, .top = @ptrCast(@alignCast(&word)), .map_id = i + 1 };
        surface.visual.primary = @intCast(i);
        box.* = .{ .x = 5, .y = 6, .width = 20, .height = @intCast(10 + i) };
        c.wl_list_insert(&server.surfaces, &surface.link);
    }
    for (&shm) |*buffer| buffer.* = .{ .width = 48, .height = 48, .stride = 192, .format = c.WL_SHM_FORMAT_XRGB8888 };
    server.presentation_available = false;
    try expect(c.capture_init(&server) and trace.wire.count(.global) == 0);
    server.presentation_available = true;
    try expect(c.capture_init(&server));
    trace.bindGlobal(&c.ext_output_image_capture_source_manager_v1_interface, null, &server, 1, output_manager);
    trace.bindGlobal(&c.ext_foreign_toplevel_image_capture_source_manager_v1_interface, null, &server, 1, window_manager);
    trace.bindGlobal(&c.ext_image_copy_capture_manager_v1_interface, null, &server, 1, copy_manager);
}

fn source(random: std.Random) void {
    const id = source_slot + random.uintLessThan(usize, 4);
    if (live(id)) return trace.wl_resource_destroy(&slots[id].resource);
    if (random.boolean()) {
        const head = head_slot + random.uintLessThan(usize, 2);
        return slots[output_manager].as(c.struct_ext_output_image_capture_source_manager_v1_interface).create_source.?(null, &slots[output_manager].resource, @intCast(id), &slots[head].resource);
    }
    foreign = 1 + random.uintLessThan(u64, 3);
    slots[window_manager].as(c.struct_ext_foreign_toplevel_image_capture_source_manager_v1_interface).create_source.?(null, &slots[window_manager].resource, @intCast(id), null);
}

fn session(random: std.Random) void {
    const id = session_slot + random.uintLessThan(usize, 4);
    if (live(id)) {
        if (random.uintLessThan(u32, 3) == 0) trace.wl_resource_destroy(&slots[id].resource);
        return;
    }
    const manager = slots[copy_manager].as(c.struct_ext_image_copy_capture_manager_v1_interface);
    if (random.uintLessThan(u32, 8) == 0) {
        if (live(cursor_slot)) return trace.wl_resource_destroy(&slots[cursor_slot].resource);
        manager.create_pointer_cursor_session.?(null, &slots[copy_manager].resource, cursor_slot, null, null);
        const requests = slots[cursor_slot].as(c.struct_ext_image_copy_capture_cursor_session_v1_interface);
        for (0..2) |_| requests.get_capture_session.?(null, &slots[cursor_slot].resource, @intCast(id));
        return;
    }
    const from = source_slot + random.uintLessThan(usize, 4);
    if (!live(from)) return;
    const options: u32 = if (random.uintLessThan(u32, 8) == 0) 2 else random.int(u1);
    manager.create_session.?(null, &slots[copy_manager].resource, @intCast(id), &slots[from].resource, options);
}

fn fitBuffer(random: std.Random, i: usize) void {
    const window = random.uintLessThan(u32, 3) != 0;
    const box = if (window) bounds[random.uintLessThan(usize, 2)] else heads[0].pixels;
    const width: i32 = @intCast(box.width);
    if (width > 60 or box.height > 60) return;
    shm[i] = .{
        .width = width,
        .height = @intCast(box.height),
        .stride = width * 4 + @as(i32, if (random.uintLessThan(u32, 9) == 0) -4 else @as(i32, random.int(u2)) * 4),
        .format = if (window) c.WL_SHM_FORMAT_ARGB8888 else c.WL_SHM_FORMAT_XRGB8888,
    };
}

fn frame(random: std.Random) void {
    const i = random.uintLessThan(usize, 4);
    const id = frame_slot + i;
    if (!live(id)) {
        if (live(session_slot + i))
            slots[session_slot + i].as(c.struct_ext_image_copy_capture_session_v1_interface).create_frame.?(null, &slots[session_slot + i].resource, @intCast(id));
        return;
    }
    const requests = slots[id].as(c.struct_ext_image_copy_capture_frame_v1_interface);
    const resource = &slots[id].resource;
    switch (random.uintLessThan(u32, 9)) {
        0, 1 => trace.wl_resource_destroy(resource),
        2 => if (live(session_slot + i))
            slots[session_slot + i].as(c.struct_ext_image_copy_capture_session_v1_interface).create_frame.?(null, &slots[session_slot + i].resource, @intCast(id)),
        3 => requests.damage_buffer.?(null, resource, random.int(i2), 0, random.int(i3), 4),
        4, 5 => {
            const buffer = random.uintLessThan(usize, 4);
            requests.attach_buffer.?(null, resource, &slots[buffer].resource);
        },
        else => requests.capture.?(null, resource),
    }
}

fn environment(random: std.Random) void {
    const i = random.uintLessThan(usize, 2);
    switch (random.uintLessThan(u32, 14)) {
        0 => server.locker = &server.guard,
        1 => server.capture_suspended = true,
        2 => server.publish = null,
        3 => heads[i].global = if (heads[i].global == null) @ptrCast(&word) else null,
        4 => bounds[i].width = if (random.uintLessThan(u32, 5) == 0) 5000 else 10 + random.uintLessThan(u31, 30),
        5 => surfaces[i].root = if (random.uintLessThan(u32, 4) != 0) &surfaces[i] else null,
        6 => backend.paint_cursor = if (random.uintLessThan(u32, 3) == 0) null else paintCursor,
        7 => compose_fails = random.uintLessThan(u32, 4) == 0,
        8 => cursor_fails = random.uintLessThan(u32, 4) == 0,
        9 => surfaces[i].visual.primary = random.int(u1),
        else => {
            server.locker = null;
            server.capture_suspended = false;
            server.publish = publish;
        },
    }
}

// A backend that disappears after a cursor session starts is out of scope.
fn cursorSafe() void {
    if (backend.paint_cursor != null) return;
    if (c.desktop_capturing(&server)) backend.paint_cursor = paintCursor;
}

fn step(random: std.Random) void {
    const head: c_uint = random.int(u1);
    switch (random.uintLessThan(u32, 20)) {
        0, 1 => source(random),
        2, 3 => session(random),
        4...9 => frame(random),
        10 => fitBuffer(random, random.uintLessThan(usize, 4)),
        11 => if (random.uintLessThan(u32, 3) == 0) slots[buffer_slot + random.uintLessThan(usize, 4)].destroyed(),
        12, 13 => {
            log(.requested, .{ c.capture_requested(&server, 0), c.capture_requested(&server, 1) });
            const staged = c.capture_submit(&server, head);
            log(.submit, .{staged});
            if (staged != 0) ticket = staged;
        },
        14, 15 => c.capture_presented(&server, ticket, 1, random.int(u16), 3),
        16 => c.capture_discarded(&server, ticket),
        17 => c.capture_sync(&server),
        18 => if (random.uintLessThan(u32, 40) == 0) c.desktop_stop_capture(&server),
        else => environment(random),
    }
    cursorSafe();
}

test "capture sessions replay the recorded events and pixels" {
    try setup();
    var prng = std.Random.DefaultPrng.init(541);
    for (0..60_000) |_| {
        step(prng.random());
        log(.state, .{ c.desktop_capturing(&server), server.capture_ticket, server.capture_epoch });
    }
    for (source_slot..cursor_slot + 1) |id| if (live(id)) trace.wl_resource_destroy(&slots[id].resource);
    try expect(!c.desktop_capturing(&server));
    try expect(c.pixman_image_unref(server.output) != 0);
    try calls.expectComplete();
    try std.testing.expectEqual(recorded, trace.hash);
}

const CaptureResult = struct {
    count: usize = 0,
    id: u64 = 0,
    ticket: u64 = 0,
    width: u32 = 0,
    height: u32 = 0,
    first: ?u32 = null,
    last: ?u32 = null,

    fn receive(raw: ?*anyopaque, id: u64, presented_ticket: u64, pixels: [*c]u32, width: u32, height: u32) callconv(.c) void {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        self.* = .{ .count = self.count + 1, .id = id, .ticket = presented_ticket, .width = width, .height = height };
        if (pixels != null) {
            const owned = pixels[0 .. @as(usize, width) * height];
            self.first = owned[0];
            self.last = owned[owned.len - 1];
            std.heap.c_allocator.free(owned);
        }
    }
};

fn setupShot() !void {
    backend = .{ .paint_cursor = paintCursor };
    server = .{ .publish = publish, .desktop_input = @ptrCast(@alignCast(&word)), .backend = &backend, .presentation_available = true };
    server.output = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 96, 48, null, 0) orelse return error.OutOfMemory;
    fill(server.output, 77);
    c.wl_list_init(&server.captures);
    c.wl_list_init(&server.surfaces);
    server.head_count = 2;
    server.capture_layout_revision = 9;
    for (0..2) |i| server.heads[i] = .{ .index = @intCast(i), .global = @ptrCast(&word), .pixels = .{ .x = @intCast(i * 48), .width = 48, .height = 48 } };
    server.heads[0].box = .{ .width = 48, .height = 48 };
    server.heads[1].box = .{ .x = -24, .y = 5, .width = 24, .height = 24 };
    for (&surfaces, &bounds, 0..) |*surface, *box, i| {
        surface.* = .{ .server = &server, .root = surface, .top = @ptrCast(@alignCast(&word)), .map_id = i + 1, .base = &slots[head_slot + i].resource };
        surface.visual.primary = @intCast(i);
        surface.visual.outputs = @as(u32, 1) << @intCast(i);
        box.* = .{ .x = 5, .y = 6, .width = 20, .height = @intCast(10 + i) };
        c.wl_list_insert(&server.surfaces, &surface.link);
    }
}

test "native screenshot publishes only the selected head region after presentation" {
    try setupShot();
    defer _ = c.pixman_image_unref(server.output);
    defer c.desktop_capture_cancel(&server, 0);
    var outputs: [2]c.struct_desktop_capture_output = undefined;
    try std.testing.expectEqual(@as(usize, 2), c.desktop_capture_outputs(&server, &outputs, outputs.len));
    try std.testing.expectEqual(@as(i32, -24), outputs[1].x);
    try std.testing.expectEqual(@as(i32, 48), outputs[1].pixel_width);
    var result: CaptureResult = .{};
    var request: c.struct_desktop_capture_request = .{ .id = 7, .layout_revision = 9, .head = 1, .x = 2, .y = 3, .width = 4, .height = 5 };
    try expect(c.desktop_capture_request(&server, &request, &result, CaptureResult.receive));
    try expect(!c.desktop_capture_request(&server, &request, &result, CaptureResult.receive));
    try expect(!c.desktop_capturing(&server)); // a screenshot is not a recording
    try expect(!c.capture_requested(&server, 0) and c.capture_requested(&server, 1));
    try std.testing.expectEqual(@as(u64, 0), c.capture_submit(&server, 0));
    const expected_first = c.pixman_image_get_data(server.output)[6 * 96 + 52];
    const expected_last = c.pixman_image_get_data(server.output)[15 * 96 + 59];
    const staged = c.capture_submit(&server, 1);
    try expect(staged != 0 and !c.capture_requested(&server, 1));
    try std.testing.expectEqual(@as(usize, 0), result.count);
    c.capture_presented(&server, staged + 1, 0, 0, 0);
    try std.testing.expectEqual(@as(usize, 0), result.count);
    fill(server.output, 99); // later rendered frame must not replace staged pixels
    c.capture_presented(&server, staged, 0, 0, 0);
    try std.testing.expectEqual(staged, result.ticket);
    try std.testing.expectEqual(@as(usize, 1), result.count);
    try std.testing.expectEqual(@as(u64, 7), result.id);
    try std.testing.expectEqual(@as(u32, 8), result.width);
    try std.testing.expectEqual(@as(u32, 10), result.height);
    try std.testing.expectEqual(expected_first, result.first.?);
    try std.testing.expectEqual(expected_last, result.last.?);
    try expect(shot_timer == null);
    c.capture_presented(&server, staged, 0, 0, 0);
    try std.testing.expectEqual(@as(usize, 1), result.count);
    request.x = 23;
    try expect(!c.desktop_capture_request(&server, &request, &result, CaptureResult.receive));
    request.x = 2;
    request.layout_revision = 8;
    try expect(!c.desktop_capture_request(&server, &request, &result, CaptureResult.receive));
}

test "native screenshot retries discarded isolated frames and retires stale sources" {
    try setupShot();
    defer _ = c.pixman_image_unref(server.output);
    defer c.desktop_capture_cancel(&server, 0);
    var result: CaptureResult = .{};
    compose_fails = false;
    var request: c.struct_desktop_capture_request = .{ .id = 11, .layout_revision = 9, .window = 1 };
    try expect(c.desktop_capture_request(&server, &request, &result, CaptureResult.receive));
    const dropped = c.capture_submit(&server, 0);
    try expect(dropped != 0);
    c.capture_discarded(&server, dropped);
    try expect(c.capture_requested(&server, 0));
    const staged = c.capture_submit(&server, 0);
    try expect(staged > dropped);
    c.capture_presented(&server, dropped, 0, 0, 0);
    try std.testing.expectEqual(@as(usize, 0), result.count);
    c.capture_presented(&server, staged, 0, 0, 0);
    try std.testing.expectEqual(@as(usize, 1), result.count);
    try std.testing.expectEqual(@as(u32, 20), result.width);
    try std.testing.expectEqual(@as(u32, 10), result.height);
    try std.testing.expectEqual(@as(u32, 0x01000193), result.first.?);

    request.id = 12;
    try expect(c.desktop_capture_request(&server, &request, &result, CaptureResult.receive));
    const hidden = c.capture_submit(&server, 0);
    surfaces[0].minimized = true;
    c.capture_presented(&server, hidden, 0, 0, 0);
    try std.testing.expectEqual(@as(usize, 2), result.count);
    try expect(result.first == null and !c.capture_requested(&server, 0));
    try expect(!c.desktop_capture_request(&server, &request, &result, CaptureResult.receive));
    surfaces[0].minimized = false;
    request.id = 13;
    try expect(c.desktop_capture_request(&server, &request, &result, CaptureResult.receive));
    const locked = c.capture_submit(&server, 0);
    server.locker = &server.guard;
    c.desktop_stop_capture(&server);
    c.capture_presented(&server, locked, 0, 0, 0);
    try std.testing.expectEqual(@as(usize, 3), result.count);
    try expect(result.first == null and !c.desktop_capture_request(&server, &request, &result, CaptureResult.receive));
    server.locker = null;
    request.id = 14;
    try expect(c.desktop_capture_request(&server, &request, &result, CaptureResult.receive));
    server.capture_layout_revision += 1;
    c.capture_sync(&server);
    try std.testing.expectEqual(@as(usize, 4), result.count);
    try expect(result.first == null);
    request.layout_revision = server.capture_layout_revision;
    request.id = 15;
    try expect(c.desktop_capture_request(&server, &request, &result, CaptureResult.receive));
    _ = shot_timer.?(shot_data);
    try std.testing.expectEqual(@as(usize, 5), result.count);
    try expect(result.first == null and shot_timer == null);
}

test "managed recorder resolves exact upright pixels, stable window identifier and stale layout" {
    try setupShot();
    defer _ = c.pixman_image_unref(server.output);
    server.heads[1].mode.name[0..7].* = "SECOND!"[0..7].*;
    server.generation = 0x1234;
    var request: c.struct_desktop_capture_request = .{ .layout_revision = 9, .head = 1, .x = 2, .y = 3, .width = 4, .height = 5 };
    var resolved: c.struct_desktop_recording_source = undefined;
    try expect(c.desktop_recording_source(&server, &request, &resolved));
    try expect(!resolved.window and resolved.head == 1);
    try std.testing.expectEqualStrings("SECOND!", std.mem.sliceTo(&resolved.identifier, 0));
    try expect(resolved.x == 4 and resolved.y == 6 and resolved.width == 8 and resolved.height == 10);
    request.x = 23;
    try expect(!c.desktop_recording_source(&server, &request, &resolved));
    request = .{ .layout_revision = 9, .head = 1 };
    try expect(c.desktop_recording_source(&server, &request, &resolved));
    try expect(resolved.width == 0 and resolved.height == 0);
    request = .{ .layout_revision = 9, .head = 1, .window = 1 };
    try expect(c.desktop_recording_source(&server, &request, &resolved));
    try expect(resolved.window and resolved.head == 0);
    try std.testing.expectEqualStrings("00000000000012340000000000000001", std.mem.sliceTo(&resolved.identifier, 0));
    surfaces[0].minimized = true;
    try expect(!c.desktop_recording_source(&server, &request, &resolved));
    surfaces[0].minimized = false;
    server.capture_layout_revision += 1;
    try expect(!c.desktop_recording_source(&server, &request, &resolved));
    request.layout_revision = server.capture_layout_revision;
    server.locker = &server.guard;
    try expect(!c.desktop_recording_source(&server, &request, &resolved));
    try expect(c.desktop_recording_client_create(&server, -1) == null);
}

// The same output session sends successive frames, with a cursor, a nonzero
// atlas offset and a delayed presentation. Reuse must not leak old pixels or
// publish the newly rendered scene instead of the staged submission.
test "successive output capture frames overwrite staging and retain presentation isolation" {
    trace.reset();
    trace.event_arguments = eventArguments;
    try setupShot();
    defer _ = c.pixman_image_unref(server.output);
    defer for (source_slot..frame_slot + 1) |id| {
        if (live(id)) trace.wl_resource_destroy(&slots[id].resource);
    };
    cursor_fails = false;
    try expect(c.capture_init(&server));
    trace.bindGlobal(&c.ext_output_image_capture_source_manager_v1_interface, null, &server, 1, output_manager);
    trace.bindGlobal(&c.ext_image_copy_capture_manager_v1_interface, null, &server, 1, copy_manager);
    slots[head_slot + 1].data = &server.heads[1];
    slots[output_manager].as(c.struct_ext_output_image_capture_source_manager_v1_interface).create_source.?(null, &slots[output_manager].resource, source_slot, &slots[head_slot + 1].resource);
    slots[copy_manager].as(c.struct_ext_image_copy_capture_manager_v1_interface).create_session.?(null, &slots[copy_manager].resource, session_slot, &slots[source_slot].resource, 1);
    try expect(c.desktop_capturing(&server));
    for (0..3) |i| {
        const seed: u32 = @intCast(70 + i);
        fill(server.output, seed);
        shm[0] = .{ .width = 48, .height = 48, .stride = 196, .format = c.WL_SHM_FORMAT_XRGB8888 };
        slots[session_slot].as(c.struct_ext_image_copy_capture_session_v1_interface).create_frame.?(null, &slots[session_slot].resource, frame_slot);
        const frame_resource = &slots[frame_slot];
        const requests = frame_resource.as(c.struct_ext_image_copy_capture_frame_v1_interface);
        requests.attach_buffer.?(null, &frame_resource.resource, &slots[buffer_slot].resource);
        requests.capture.?(null, &frame_resource.resource);
        const staged = c.capture_submit(&server, 1);
        try expect(staged != 0);
        try std.testing.expectEqual(@as(u8, 0), shm[0].pixels[0]);
        fill(server.output, 99);
        if (i == 2) {
            server.locker = &server.guard;
            c.desktop_stop_capture(&server);
        }
        c.capture_presented(&server, staged, 0, 0, 0);
        if (i != 2) {
            for (0..48) |y| {
                for (0..48) |x| {
                    const expected: u32 = if (x == 0 and y == 0) 0xffffffff else seed *% 0x01000193 +% @as(u32, @intCast(y * 96 + x + 48));
                    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&expected), shm[0].pixels[y * 196 + x * 4 ..][0..4]);
                }
                try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, shm[0].pixels[y * 196 + 192 ..][0..4]);
            }
        } else {
            try expect(!c.desktop_capturing(&server));
            for (shm[0].pixels) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
            // A late flip after unlock must not revive the cancelled ticket.
            server.locker = null;
            fill(server.output, 100);
            c.capture_presented(&server, staged, 0, 0, 1);
            for (shm[0].pixels) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
        }
        trace.wl_resource_destroy(&frame_resource.resource);
    }
}

// The GPU path borrows the owned scanout until its matching presentation.
// A fake recorder capability and GPU backend allow the same protocol
// fixture to prove that discard, buffer loss and lock cannot write pixels.
var gpu_marker: c.struct_wl_listener = .{};
var gpu_client_word: u64 align(16) = 0;
var gpu_source_word: u64 align(16) = 0;
var gpu_copies: usize = 0;
var gpu_copy_fails = false;

export fn wl_client_get_destroy_listener(client: ?*c.struct_wl_client, _: c.wl_notify_func_t) [*c]c.struct_wl_listener {
    return if (client == @as(?*c.struct_wl_client, @ptrCast(&gpu_client_word))) &gpu_marker else null;
}

fn gpuOffer(_: [*c]Server, head: c_uint, _: Resource) callconv(.c) bool {
    return head == 1;
}
fn gpuValid(_: [*c]Server, head: c_uint, buffer: Resource, width: c_int, height: c_int) callconv(.c) bool {
    return head == 1 and trace.number(buffer) == buffer_slot + 3 and width == 48 and height == 48;
}
fn gpuCopy(_: [*c]Server, head: c_uint, buffer: Resource, scanout_image: ?*c.struct_gpu_image, cursor: ?*Image, box: c.struct_rediwm_snap, width: c_int, height: c_int) callconv(.c) bool {
    std.debug.assert(head == 1 and trace.number(buffer) == buffer_slot + 3);
    std.debug.assert(scanout_image == @as(?*c.struct_gpu_image, @ptrCast(&gpu_source_word)));
    std.debug.assert(width == 48 and height == 48 and box.x == -1 and box.y == 3);
    std.debug.assert(c.pixman_image_get_data(cursor)[0] == 0x7f123456);
    gpu_copies += 1;
    return !gpu_copy_fails;
}

test "managed GPU capture uses the matching presented source only and retires on lock" {
    trace.reset();
    trace.event_arguments = eventArguments;
    try setupShot();
    defer _ = c.pixman_image_unref(server.output);
    defer for (source_slot..frame_slot + 1) |id| {
        if (live(id)) trace.wl_resource_destroy(&slots[id].resource);
    };
    server.capture_gpu_offer = gpuOffer;
    server.capture_gpu_valid = gpuValid;
    server.capture_gpu_copy = gpuCopy;
    gpu_copies = 0;
    gpu_copy_fails = false;
    try expect(c.capture_init(&server));
    trace.bindGlobal(&c.ext_output_image_capture_source_manager_v1_interface, null, &server, 1, output_manager);
    trace.bindGlobal(&c.ext_image_copy_capture_manager_v1_interface, null, &server, 1, copy_manager);
    slots[head_slot + 1].data = &server.heads[1];
    const client: ?*c.struct_wl_client = @ptrCast(&gpu_client_word);
    slots[output_manager].as(c.struct_ext_output_image_capture_source_manager_v1_interface).create_source.?(client, &slots[output_manager].resource, source_slot, &slots[head_slot + 1].resource);
    slots[copy_manager].as(c.struct_ext_image_copy_capture_manager_v1_interface).create_session.?(client, &slots[copy_manager].resource, session_slot, &slots[source_slot].resource, 1);
    for (0..3) |i| {
        slots[session_slot].as(c.struct_ext_image_copy_capture_session_v1_interface).create_frame.?(client, &slots[session_slot].resource, frame_slot);
        const frame_resource = &slots[frame_slot];
        const requests = frame_resource.as(c.struct_ext_image_copy_capture_frame_v1_interface);
        requests.attach_buffer.?(client, &frame_resource.resource, &slots[buffer_slot + 3].resource);
        requests.capture.?(client, &frame_resource.resource);
        try expect(c.capture_requested(&server, 1) and c.capture_needs_gpu(&server, 1) and !c.capture_needs_cpu(&server, 1));
        const cursor = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 2, 2, null, 0) orelse return error.OutOfMemory;
        c.pixman_image_get_data(cursor)[0] = 0x7f123456;
        const scanout_image: ?*c.struct_gpu_image = @ptrCast(&gpu_source_word);
        const box: c.struct_rediwm_snap = .{ .x = -1, .y = 3, .width = 2, .height = 2 };
        var staged = c.capture_submit_gpu(&server, 1, scanout_image, cursor, box);
        try expect(staged != 0);
        try std.testing.expectEqual(@as(usize, i), gpu_copies);
        if (i == 0) {
            c.capture_discarded(&server, staged);
            c.capture_presented(&server, staged, 0, 0, 0);
            try std.testing.expectEqual(@as(usize, 0), gpu_copies);
            try expect(c.capture_needs_gpu(&server, 1));
            staged = c.capture_submit_gpu(&server, 1, scanout_image, cursor, box);
        }
        _ = c.pixman_image_unref(cursor);
        if (i == 1) gpu_copy_fails = true;
        if (i == 2) {
            server.locker = &server.guard;
            c.desktop_stop_capture(&server);
        }
        c.capture_presented(&server, staged, 0, 0, 0);
        try std.testing.expectEqual(@as(usize, @min(i + 1, 2)), gpu_copies);
        trace.wl_resource_destroy(&frame_resource.resource);
    }
    try expect(!c.desktop_capturing(&server));
}
