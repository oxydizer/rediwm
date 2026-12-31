// Runs the nested backend against a model of its parent compositor. The parent
// maps the shared pools, applies only the reported damage and must end up with
// the frame that the backend meant to show. Expected hashes were recorded from
// nested.c and nested_dma.c at 49a3a2cd.
const std = @import("std");
const c = @import("native_scene");
const trace = @import("trace.zig");
const expect = std.testing.expect;
const Server = c.struct_server;
const Box = c.struct_rediwm_snap;
const Image = c.pixman_image_t;
const gpu = @hasDecl(c, "gpu_render");
const recorded: u64 = if (gpu) 11993826034911415145 else 2235660406274855533;

const calls = trace.Log(enum { session, backend, flush, dispatch, terminate, repaint, frames, callbacks, feedback, capture, lock, pacing, layout, seat, host, ready, commit, damage, cursor, request, event, state, finished });
const log = calls.log;
const Gpu = trace.Log(enum { formats, device, bo, bo_gone, exported, import, drop, render, ready });

var prng: std.Random.DefaultPrng = undefined;
fn chance(one_in: u32) bool {
    return !frame_proof and prng.random().uintLessThan(u32, one_in) == 0;
}
fn below(limit: u32) u32 {
    return prng.random().uintLessThan(u32, limit);
}

// The parent compositor.
const Shadow = struct {
    pixels: []const u32 = &.{},
    mapping: ?[]align(std.heap.page_size_min) u8 = null,
    width: usize = 0,
    height: usize = 0,
    bo: ?*Bo = null,
};
const View = struct { buffer: ?usize = null, attached: bool = false, damage: Box = .{} };
var shadows: [64]Shadow = undefined;
var views: [64]View = undefined;
var screen: [96 * 96]u32 = undefined;
var screen_width: usize = 0;
var globals: std.EnumSet(Global) = .empty;
var announced = false;
var synced = false;

const Global = enum { wl_compositor, wl_shm, xdg_wm_base, wp_viewporter, wp_fractional_scale_manager_v1, wp_presentation, wl_seat, zwp_text_input_manager_v3, wp_cursor_shape_manager_v1, zwp_linux_dmabuf_v1, wl_output };

fn is(index: usize, interface: *const c.struct_wl_interface) bool {
    return trace.proxies[index].alive and trace.proxies[index].interface == interface;
}
fn find(interface: *const c.struct_wl_interface) ?usize {
    // A random one of the live objects.
    const offset = below(trace.proxies.len);
    for (0..trace.proxies.len) |i| {
        const index = (i + offset) % trace.proxies.len;
        if (is(index, interface)) return index;
    }
    return null;
}
fn events(comptime T: type, index: usize) *const T {
    return trace.listener(T, index);
}
fn dataOf(index: usize) ?*anyopaque {
    return trace.proxies[index].data;
}
fn ints(arguments: [7]usize, comptime first: usize, comptime count: usize) [count]c_int {
    var values: [count]c_int = undefined;
    for (&values, arguments[first..][0..count]) |*value, argument| value.* = @bitCast(@as(u32, @truncate(argument)));
    return values;
}
fn objectOf(argument: usize) ?usize {
    return if (argument == 0) null else trace.indexOf(@ptrFromInt(argument));
}

fn observe(index: usize, opcode: u32, created: ?usize, arguments: [7]usize) void {
    const interface = trace.proxies[index].interface;
    if (interface == &c.wl_surface_interface) return surfaceRequest(index, opcode, arguments);
    if (interface == &c.wl_shm_interface and opcode == c.WL_SHM_CREATE_POOL) {
        const values = ints(arguments, 1, 2);
        const size: usize = @intCast(values[1]);
        const pixels = std.c.mmap(null, size, .{ .READ = true }, .{ .TYPE = .SHARED }, values[0], 0);
        if (pixels == std.c.MAP_FAILED) @panic("the parent cannot map the pool");
        const mapping = @as([*]align(std.heap.page_size_min) u8, @ptrCast(@alignCast(pixels)))[0..size];
        if (created) |i| shadows[i] = .{ .mapping = mapping } else _ = std.c.munmap(mapping.ptr, size);
    } else if (interface == &c.wl_shm_pool_interface) {
        if (opcode == c.WL_SHM_POOL_CREATE_BUFFER) {
            const values = ints(arguments, 1, 5);
            log(.request, .{ values[0], values[1], values[2], values[3], values[4] });
            const i = created orelse return;
            shadows[i] = shadows[index];
            shadows[index] = .{};
            shadows[i].pixels = @ptrCast(shadows[i].mapping.?);
            shadows[i].width = @intCast(values[1]);
            shadows[i].height = @intCast(values[2]);
        } else unmap(index);
    } else if (interface == &c.wl_buffer_interface) {
        unmap(index);
    } else if (interface == &c.wl_pointer_interface) {
        const serial = ints(arguments, 0, 1);
        const hotspot = ints(arguments, 2, 2);
        log(.cursor, .{ serial[0], objectOf(arguments[1]) orelse 0, hotspot[0], hotspot[1] });
    } else if (interface == &c.wp_viewport_interface and opcode == c.WP_VIEWPORT_SET_DESTINATION) {
        const size = ints(arguments, 0, 2);
        log(.request, .{ size[0], size[1] });
    } else if (interface == &c.wl_registry_interface) {
        log(.request, .{ints(arguments, 0, 1)[0]});
    } else if ((interface == &c.xdg_surface_interface and opcode == c.XDG_SURFACE_ACK_CONFIGURE) or
        (interface == &c.xdg_wm_base_interface and opcode == c.XDG_WM_BASE_PONG))
    {
        log(.request, .{ints(arguments, 0, 1)[0]});
    } else if (gpu) paramsRequest(index, opcode, arguments);
}

fn unmap(index: usize) void {
    if (shadows[index].mapping) |mapping| _ = std.c.munmap(mapping.ptr, mapping.len);
    shadows[index] = .{};
}

fn surfaceRequest(index: usize, opcode: u32, arguments: [7]usize) void {
    const view = &views[index];
    switch (opcode) {
        c.WL_SURFACE_ATTACH => {
            view.* = .{ .attached = true, .buffer = objectOf(arguments[0]) };
            log(.request, .{view.buffer orelse 0});
        },
        c.WL_SURFACE_DAMAGE, c.WL_SURFACE_DAMAGE_BUFFER => {
            const values = ints(arguments, 0, 4);
            view.damage = .{ .x = values[0], .y = values[1], .width = values[2], .height = values[3] };
            log(.damage, .{ opcode, values[0], values[1], values[2], values[3] });
        },
        c.WL_SURFACE_COMMIT => {
            defer view.* = .{};
            const buffer = view.buffer orelse return log(.commit, .{ index, view.attached });
            const shadow = &shadows[buffer];
            const pixels = if (shadow.bo) |bo| bo.pixels[0 .. bo.width * bo.height] else shadow.pixels[0 .. shadow.width * shadow.height];
            log(.commit, .{ index, buffer, @as(u32, @truncate(std.hash.Wyhash.hash(1, std.mem.sliceAsBytes(pixels)))) });
            if (index == window()) showWindow(pixels, if (shadow.bo) |bo| bo.width else shadow.width, view.damage);
        },
        else => {},
    }
}

// Update the visible window from the damaged region only.
fn showWindow(pixels: []const u32, width: usize, damage: Box) void {
    const scale = server.heads[0].mode.scale;
    const denser = scale != 120 and trace.proxy_version < 4;
    if (screen_width != width or denser) {
        @memcpy(screen[0..pixels.len], pixels);
    } else {
        for (0..pixels.len) |i| {
            if (contains(damage, i % width, i / width)) screen[i] = pixels[i];
        }
    }
    screen_width = width;
    if (!std.mem.eql(u32, screen[0..pixels.len], pixels)) @panic("the reported damage misses a visible change");
    if (!gpu and !std.mem.eql(u32, pixels, output()[0..pixels.len])) @panic("the parent shows an outdated frame");
}

fn contains(box: Box, x: usize, y: usize) bool {
    return x >= box.x and y >= box.y and x < box.x + box.width and y < box.y + box.height;
}

fn window() usize {
    return if (server.seat.*.protocols.window) |surface| trace.indexOf(@ptrCast(surface)) else 0;
}

// Fake GBM and renderer, only for the DMA-BUF build.
const Bo = struct { width: usize, height: usize, modifier: u64, pixels: [96 * 96]u32 = @splat(0), image: bool = false };
var exported: ?*Bo = null;
var bos: usize = 0;
const renderer = struct {
    const Handle = ?*c.struct_gbm_bo;
    fn bo(handle: Handle) *Bo {
        return @ptrCast(@alignCast(handle.?));
    }
    fn formats(_: ?*c.struct_graphics) callconv(.c) ?*c.struct_dma_formats {
        Gpu.log(.formats, .{});
        return @ptrCast(&word);
    }
    fn node(_: ?*c.struct_dma_formats) callconv(.c) [*:0]const u8 {
        return "/dev/null";
    }
    fn device(fd: c_int) callconv(.c) ?*c.struct_gbm_device {
        Gpu.log(.device, .{fd >= 0});
        return @ptrCast(&word);
    }
    fn deviceGone(_: ?*c.struct_gbm_device) callconv(.c) void {}
    fn create(_: ?*c.struct_gbm_device, columns: u32, rows: u32, format: u32, modifiers: [*]const u64, count: c_uint, flags: u32) callconv(.c) Handle {
        Gpu.log(.bo, .{ columns, rows, format, count, flags });
        for (modifiers[0..count]) |offer| trace.mix("modifier", .{offer});
        if (chance(60)) return null;
        const self = std.heap.c_allocator.create(Bo) catch unreachable;
        self.* = .{ .width = columns, .height = rows, .modifier = modifiers[below(count)] };
        bos += 1;
        return @ptrCast(self);
    }
    fn gone(handle: Handle) callconv(.c) void {
        Gpu.log(.bo_gone, .{});
        bos -= 1;
        std.heap.c_allocator.destroy(bo(handle));
    }
    fn width(handle: Handle) callconv(.c) u32 {
        return @intCast(bo(handle).width);
    }
    fn height(handle: Handle) callconv(.c) u32 {
        return @intCast(bo(handle).height);
    }
    fn modifier(handle: Handle) callconv(.c) u64 {
        return bo(handle).modifier;
    }
    fn exportBo(handle: Handle, layout: *c.struct_dma_layout) callconv(.c) bool {
        Gpu.log(.exported, .{});
        if (chance(12)) return false;
        exported = bo(handle);
        layout.* = .{ .planes = 1 + below(2), .modifier = exported.?.modifier };
        for (0..layout.planes) |i| {
            layout.fd[i] = std.c.dup(2);
            layout.offset[i] = @intCast(i * 64);
            layout.stride[i] = @intCast(exported.?.width * 4);
        }
        return true;
    }
    fn close(layout: *c.struct_dma_layout) callconv(.c) void {
        for (layout.fd[0..layout.planes]) |fd| _ = std.c.close(fd);
        layout.planes = 0;
    }
    fn import(_: ?*c.struct_graphics, layout: *const c.struct_dma_layout, target: bool) callconv(.c) ?*c.struct_gpu_image {
        Gpu.log(.import, .{ layout.planes, target });
        if (chance(3)) return null;
        return @ptrCast(exported.?);
    }
    fn drop(image: ?*c.struct_gpu_image) callconv(.c) void {
        Gpu.log(.drop, .{image != null});
    }
    fn render(_: *Server, image: ?*c.struct_gpu_image, head: c_uint, repair: Box, white: f32) callconv(.c) bool {
        Gpu.log(.render, .{ head, repair.x, repair.y, repair.width, repair.height, white });
        if (chance(200)) return false;
        const target: *Bo = @ptrCast(@alignCast(image.?));
        copy(&target.pixels, repair, target.width);
        const area = server.damage;
        copy(&target.pixels, area, target.width);
        server.gpu_pending = chance(3);
        return true;
    }
    fn materialize(_: ?*Image) callconv(.c) bool {
        return true;
    }
};
comptime {
    if (gpu) for (.{
        .{ "gpu_formats", "formats" },           .{ "dma_node", "node" },                        .{ "gbm_create_device", "device" },
        .{ "gbm_device_destroy", "deviceGone" }, .{ "gbm_bo_create_with_modifiers2", "create" }, .{ "gbm_bo_destroy", "gone" },
        .{ "gbm_bo_get_width", "width" },        .{ "gbm_bo_get_height", "height" },             .{ "gbm_bo_get_modifier", "modifier" },
        .{ "dma_export", "exportBo" },           .{ "dma_close", "close" },                      .{ "gpu_import", "import" },
        .{ "gpu_drop", "drop" },                 .{ "gpu_render", "render" },                    .{ "gpu_materialize", "materialize" },
    }) |pair| @export(&@field(renderer, pair[1]), .{ .name = pair[0] });
}

fn paramsRequest(index: usize, opcode: u32, arguments: [7]usize) void {
    if (trace.proxies[index].interface != &c.zwp_linux_buffer_params_v1_interface) return;
    if (opcode == c.ZWP_LINUX_BUFFER_PARAMS_V1_ADD) {
        // The descriptor number is not part of the behavior.
        const values = ints(arguments, 1, 5);
        log(.request, .{ values[0], values[1], values[2], values[3], values[4] });
    } else if (opcode == c.ZWP_LINUX_BUFFER_PARAMS_V1_CREATE) {
        const values = ints(arguments, 0, 4);
        log(.request, .{ values[0], values[1], values[2], values[3] });
        shadows[index].bo = exported;
    }
}

// The server around the backend.
var word: u64 align(16) = 0;
var server: *Server = undefined;
var seat: c.struct_seat = undefined;
var target_surface: c.struct_surface = undefined;
var content: [96 * 96]u32 = undefined;
var pending: Box = .{};
var dispatcher: c.wl_event_loop_fd_func_t = null;
var dispatcher_data: ?*anyopaque = null;
var wants_callbacks = false;
var feedback_link: c.struct_wl_list = undefined;
var wants_feedback = false;
var capture_ticket: u64 = 0;
var lock_epoch: u64 = 0;
var barrier: u64 = 0;
var flush_error: ?std.c.E = null;
var dispatch_fails = false;
var frame_proof = false;
var receipts_submitted: u64 = 0;
var receipts_presented: u64 = 0;
var animation_ticks: u64 = 0;

export fn desktop_animation_presented(_: *Server, head: c_uint) void {
    if (head != 0) @panic("unexpected nested animation output");
    animation_ticks += 1;
}
var last_receipt: u64 = 0;
fn receiptSubmit(_: ?*anyopaque, head: c_uint) callconv(.c) u64 {
    expect(head == 0) catch unreachable;
    receipts_submitted += 1;
    return receipts_submitted;
}
fn receiptPresented(_: ?*anyopaque, ticket: u64, head: c_uint) callconv(.c) void {
    expect(head == 0 and ticket > last_receipt) catch unreachable;
    receipts_presented += 1;
    last_receipt = ticket;
}
const receipt_host: c.struct_desktop_host = .{
    .frame_wait_submitted = receiptSubmit,
    .frame_wait_presented = receiptPresented,
};

fn output() []u32 {
    const image = server.output;
    return c.pixman_image_get_data(image)[0..@intCast(c.pixman_image_get_width(image) * c.pixman_image_get_height(image))];
}
fn copy(destination: []u32, box: Box, width: usize) void {
    const height: usize = @intCast(c.pixman_image_get_height(server.output));
    for (0..height) |y| for (0..width) |x| {
        if (contains(box, x, y)) destination[y * width + x] = content[y * width + x];
    };
}

export fn wl_display_connect(name: [*:0]const u8) ?*c.struct_wl_display {
    log(.backend, .{std.mem.span(name).len});
    trace.proxies[0].alive = true;
    trace.proxies[0].interface = &c.wl_display_interface;
    return @ptrCast(&trace.proxies[0]);
}
export fn wl_display_disconnect(_: ?*c.struct_wl_display) void {
    trace.proxies[0].alive = false;
}
export fn wl_display_get_fd(_: ?*c.struct_wl_display) c_int {
    return 77;
}
export fn wl_display_get_event_loop(_: ?*c.struct_wl_display) ?*c.struct_wl_event_loop {
    return null;
}
export fn wl_event_loop_add_fd(_: ?*c.struct_wl_event_loop, fd: c_int, mask: u32, handler: c.wl_event_loop_fd_func_t, data: ?*anyopaque) ?*c.struct_wl_event_source {
    log(.backend, .{ fd, mask });
    dispatcher = handler;
    dispatcher_data = data;
    return @ptrCast(&word);
}
export fn wl_event_source_fd_update(_: ?*c.struct_wl_event_source, mask: u32) c_int {
    log(.flush, .{mask});
    return 0;
}
export fn wl_event_source_remove(_: ?*c.struct_wl_event_source) c_int {
    log(.backend, .{});
    return 0;
}
export fn wl_display_flush(_: ?*c.struct_wl_display) c_int {
    const number = flush_error orelse return 0;
    flush_error = null;
    std.c._errno().* = @intCast(@backingInt(number));
    return -1;
}
export fn wl_display_dispatch(_: ?*c.struct_wl_display) c_int {
    log(.dispatch, .{});
    if (dispatch_fails) return -1;
    parentEvents();
    return 0;
}
export fn wl_display_terminate(_: ?*c.struct_wl_display) void {
    log(.terminate, .{});
}
export fn desktop_session_failed(data: ?*anyopaque) void {
    const failed: *Server = @ptrCast(@alignCast(data.?));
    failed.failed = 1;
    wl_display_terminate(null);
}

export fn seat_init(target: *Server) bool {
    target.seat = &seat;
    return true;
}
export fn seat_finish(_: *c.struct_seat) void {
    log(.seat, .{0});
}
export fn seat_desktop_ready(_: *c.struct_seat) void {
    log(.seat, .{1});
}
export fn seat_remove_parent(_: *c.struct_seat, name: u32) void {
    log(.seat, .{name});
}
export fn seat_bind_parent(_: *c.struct_seat, _: ?*c.struct_wl_registry, name: u32, version: u32) void {
    log(.seat, .{ name, version });
}
export fn pointer_bind(_: *c.struct_seat, _: ?*c.struct_wl_registry, name: u32, _: [*:0]const u8) void {
    log(.seat, .{ 2, name });
}
export fn text_bind_parent(_: *c.struct_seat, _: ?*c.struct_wl_registry, name: u32) void {
    log(.seat, .{ 3, name });
}
export fn cursor_bind(_: *c.struct_cursor, _: ?*c.struct_wl_registry, name: u32) void {
    log(.seat, .{ 4, name });
}
export fn init_presentation(_: *Server, clock: u32) bool {
    log(.feedback, .{clock});
    return clock != 9;
}
export fn capture_requested(_: *Server, _: c_uint) bool {
    return capture_ticket != 0;
}
export fn capture_submit(_: *Server, _: c_uint) u64 {
    defer capture_ticket = 0;
    return capture_ticket;
}
export fn capture_presented(_: *Server, ticket: u64, hi: u32, lo: u32, ns: u32) void {
    log(.capture, .{ ticket, hi, lo, ns });
}
export fn capture_discarded(_: *Server, ticket: u64) void {
    log(.capture, .{ticket});
}
export fn lock_ticket(_: *Server) u64 {
    return lock_epoch;
}
export fn lock_presented(_: *Server, epoch: u64) void {
    log(.lock, .{epoch});
    if (epoch == lock_epoch) lock_epoch = 0;
}
export fn pacing_ticket(_: *Server, _: c_uint) u64 {
    return barrier;
}
export fn pacing_latched(_: *Server, head: c_uint, serial: u64) void {
    log(.pacing, .{ head, serial });
    if (serial == barrier) barrier = 0;
}
export fn sample_feedback(_: *Server, list: *c.struct_wl_list, _: c_uint) bool {
    c.wl_list_init(list);
    log(.feedback, .{wants_feedback});
    if (wants_feedback) c.wl_list_insert(list, &feedback_link);
    if (wants_feedback) c.wl_list_init(&target_surface.feedback);
    wants_feedback = false;
    return !chance(400);
}
export fn discard_samples(list: *c.struct_wl_list, resubmitting: bool) void {
    log(.feedback, .{ c.wl_list_empty(list) != 0, resubmitting });
    c.wl_list_init(list);
}
export fn presented(_: *Server, list: *c.struct_wl_list, hi: u32, lo: u32, ns: u32, refresh: u32, seq_hi: u32, seq_lo: u32, flags: u32) void {
    log(.feedback, .{ hi, lo, ns, refresh, seq_hi, seq_lo, flags });
    c.wl_list_init(list);
}
export fn complete_frames(_: *Server, head: c_uint, shown: bool) void {
    log(.frames, .{ head, shown });
}
export fn submit_frames(target: *Server, head: c_uint) void {
    log(.frames, .{head});
    target.frame_pending = 0;
    wants_callbacks = false;
}
export fn schedule_callbacks(target: *Server) void {
    log(.callbacks, .{});
    if (target.publish == null or target.failed != 0 or target.render_idle != null or !wants_callbacks or target.frame_pending != 0) return;
    target.frame_pending = 1;
    if (!target.request_frame.?(target)) desktop_session_failed(target);
}

export fn full_frame(target: *const Server) Box {
    return .{ .width = c.pixman_image_get_width(target.output), .height = c.pixman_image_get_height(target.output) };
}
export fn damage_include(bounds: *Box, box: Box) void {
    if (box.width == 0) return;
    if (bounds.width == 0) {
        bounds.* = box;
        return;
    }
    const x = @min(bounds.x, box.x);
    const y = @min(bounds.y, box.y);
    const right = @max(bounds.x + bounds.width, box.x + box.width);
    const bottom = @max(bounds.y + bounds.height, box.y + box.height);
    bounds.* = .{ .x = x, .y = y, .width = right - x, .height = bottom - y };
}
// The exact difference, searched only where the caller expects one.
export fn output_damage(previous: [*]const u32, image: ?*Image, box: Box, dirty: Box) Box {
    var found: Box = .{};
    const width: usize = @intCast(box.width);
    const current = c.pixman_image_get_data(image);
    for (0..@intCast(box.width * box.height)) |i| {
        if (previous[i] == current[i] or !contains(dirty, i % width, i / width)) continue;
        damage_include(&found, .{ .x = @intCast(i % width), .y = @intCast(i / width), .width = 1, .height = 1 });
    }
    return found;
}
export fn output_layout(target: *Server, mode: *const c.struct_output_mode, count: c_uint) bool {
    log(.layout, .{ mode.width, mode.height, mode.scale, count });
    if (chance(150)) return false;
    _ = c.pixman_image_unref(target.output);
    target.output = c.pixman_image_create_bits(c.PIXMAN_x8r8g8b8, mode.width, mode.height, null, 0);
    target.heads[0].mode = mode.*;
    target.logical = .{ .width = @intCast(@divTrunc(@as(u32, @intCast(mode.width)) * 120 + mode.scale / 2, mode.scale)), .height = @intCast(@divTrunc(@as(u32, @intCast(mode.height)) * 120 + mode.scale / 2, mode.scale)) };
    target.full_repaint = true;
    return true;
}
export fn output_resized(target: *Server) void {
    log(.layout, .{});
    target.full_repaint = true;
}
export fn desktop_configure(_: *Server, adapter: ?*const c.struct_desktop_host) bool {
    log(.host, .{adapter != null});
    return !chance(300);
}
export fn ready(_: *Server) void {
    log(.ready, .{});
}
export fn rediwm_buffer_size(buffer: *const c.struct_rediwm_buffer, width: *c_int, height: *c_int) void {
    width.* = c.pixman_image_get_width(buffer.image);
    height.* = c.pixman_image_get_height(buffer.image);
}

// The frame path of the server core, without scene layout.
export fn repaint(target: *Server) void {
    log(.repaint, .{});
    if (target.failed != 0 or target.publish == null) return;
    if (target.batch_frames and chance(3)) {
        target.render_idle = @ptrCast(&word);
        return;
    }
    render();
}
fn render() void {
    server.render_idle = null;
    if (server.defer_render.?(server)) return;
    if (server.failed != 0) return;
    server.damage = if (server.full_repaint or server.locker != null) full_frame(server) else pending;
    server.full_repaint = false;
    pending = .{};
    const direct = if (server.render_direct) |draw| draw(server) else false;
    log(.damage, .{ direct, server.damage.x, server.damage.y, server.damage.width, server.damage.height });
    if (!direct) copy(output(), server.damage, @intCast(c.pixman_image_get_width(server.output)));
    if (!server.publish.?(server)) desktop_session_failed(server) else schedule_callbacks(server);
}

const host_functions = struct {
    fn bind(_: ?*anyopaque, _: ?*anyopaque, name: u32, _: [*c]const u8, version: u32) callconv(.c) void {
        log(.host, .{ name, version });
    }
    fn attach(_: ?*anyopaque, surface: ?*anyopaque) callconv(.c) void {
        log(.host, .{ surface != null, 1 });
    }
    fn unbind(_: ?*anyopaque) callconv(.c) void {
        log(.host, .{});
    }
};
const host: c.struct_desktop_host = .{ .bind = host_functions.bind, .attach = host_functions.attach, .unbind = host_functions.unbind };

// Deliver what a parent could send now.
fn parentEvents() void {
    if (!announced) {
        announced = true;
        const registry = find(&c.wl_registry_interface).?;
        for (std.enums.values(Global), 1..) |name, id| if (globals.contains(name)) {
            for (0..1 + below(2)) |_| events(c.struct_wl_registry_listener, registry).global.?(dataOf(registry), trace.proxy(c.struct_wl_registry, registry), @intCast(id), @tagName(name), 1 + below(6));
        };
        return;
    }
    if (!synced) {
        synced = true;
        return callback(find(&c.wl_callback_interface).?);
    }
    for (0..1 + below(3)) |_| if (server.failed == 0) parentEvent();
}

fn callback(index: usize) void {
    events(c.struct_wl_callback_listener, index).done.?(dataOf(index), trace.proxy(c.struct_wl_callback, index), 5);
}

fn parentEvent() void {
    const kind = below(24);
    log(.event, .{kind});
    switch (kind) {
        0...6 => if (find(&c.wl_callback_interface)) |index| callback(index),
        7...11 => if (find(&c.wl_buffer_interface)) |index| {
            events(c.struct_wl_buffer_listener, index).release.?(dataOf(index), trace.proxy(c.struct_wl_buffer, index));
        },
        12, 13 => configure(),
        14 => if (find(&c.wp_fractional_scale_v1_interface)) |index| {
            events(c.struct_wp_fractional_scale_v1_listener, index).preferred_scale.?(dataOf(index), trace.proxy(c.struct_wp_fractional_scale_v1, index), 90 + 30 * below(6));
        },
        15...17 => if (find(&c.wp_presentation_feedback_interface)) |index| {
            const target = trace.proxy(c.struct_wp_presentation_feedback, index);
            const listener = events(c.struct_wp_presentation_feedback_listener, index);
            if (chance(8)) listener.sync_output.?(dataOf(index), target, null);
            if (chance(3)) listener.discarded.?(dataOf(index), target) else listener.presented.?(dataOf(index), target, 1, 2, 3, 4, 5, 6, below(16));
        },
        18 => if (find(&c.xdg_wm_base_interface)) |index| {
            events(c.struct_xdg_wm_base_listener, index).ping.?(dataOf(index), trace.proxy(c.struct_xdg_wm_base, index), below(100));
        },
        19 => if (find(&c.wp_presentation_interface)) |index| {
            events(c.struct_wp_presentation_listener, index).clock_id.?(dataOf(index), trace.proxy(c.struct_wp_presentation, index), if (chance(60)) 9 else 1);
        },
        20 => if (find(&c.wl_registry_interface)) |index| {
            events(c.struct_wl_registry_listener, index).global_remove.?(dataOf(index), trace.proxy(c.struct_wl_registry, index), below(12));
        },
        21 => if (chance(150)) if (find(&c.xdg_toplevel_interface)) |index| {
            events(c.struct_xdg_toplevel_listener, index).close.?(dataOf(index), trace.proxy(c.struct_xdg_toplevel, index));
        },
        else => if (gpu) dmabufEvent(),
    }
}

fn configure() void {
    const top = find(&c.xdg_toplevel_interface) orelse return;
    const role = find(&c.xdg_surface_interface) orelse return;
    const width: i32 = if (chance(200)) 40_000 else @intCast(below(5) * 8);
    if (chance(2)) events(c.struct_xdg_toplevel_listener, top).configure.?(dataOf(top), trace.proxy(c.struct_xdg_toplevel, top), width, @intCast(below(4) * 9), null);
    events(c.struct_xdg_surface_listener, role).configure.?(dataOf(role), trace.proxy(c.struct_xdg_surface, role), below(1000));
}

fn dmabufEvent() void {
    if (find(&c.zwp_linux_buffer_params_v1_interface)) |index| {
        const params = trace.proxy(c.struct_zwp_linux_buffer_params_v1, index);
        const listener = events(c.struct_zwp_linux_buffer_params_v1_listener, index);
        if (chance(60)) return listener.failed.?(dataOf(index), params);
        const buffer = trace.create(&c.wl_buffer_interface).?;
        shadows[buffer] = .{ .bo = shadows[index].bo };
        return listener.created.?(dataOf(index), params, trace.proxy(c.struct_wl_buffer, buffer));
    }
    const index = find(&c.zwp_linux_dmabuf_v1_interface) orelse return;
    const manager = trace.proxy(c.struct_zwp_linux_dmabuf_v1, index);
    const listener = events(c.struct_zwp_linux_dmabuf_v1_listener, index);
    listener.format.?(dataOf(index), manager, c.DRM_FORMAT_XRGB8888);
    listener.modifier.?(dataOf(index), manager, if (chance(4)) c.DRM_FORMAT_ARGB8888 else c.DRM_FORMAT_XRGB8888, 0x0200_0000, below(5));
    listener.modifier.?(dataOf(index), manager, c.DRM_FORMAT_XRGB8888, 0x00ff_ffff, 0xffff_ffff);
}

fn paint() void {
    const width = c.pixman_image_get_width(server.output);
    const height = c.pixman_image_get_height(server.output);
    const x: i32 = @intCast(below(@intCast(width)));
    const y: i32 = @intCast(below(@intCast(height)));
    const box: Box = .{ .x = x, .y = y, .width = 1 + @as(i32, @intCast(below(@intCast(width - x)))), .height = 1 + @as(i32, @intCast(below(@intCast(height - y)))) };
    // Some damage changes nothing.
    if (!chance(5)) {
        const color = below(6) * 0x112233;
        for (0..@intCast(width * height)) |i| {
            if (contains(box, i % @as(usize, @intCast(width)), i / @as(usize, @intCast(width)))) content[i] = color;
        }
    }
    damage_include(&pending, box);
    repaint(server);
}

fn cursorStep(cursor: *c.struct_cursor, images: []const ?*Image, buffer: *c.struct_rediwm_buffer) void {
    cursor.inside = !chance(6);
    cursor.parent_serial = below(50);
    cursor.x = @intCast(below(9));
    buffer.image = images[below(@intCast(images.len))];
    target_surface.visual.buffer = buffer;
    target_surface.visual.mask = if (chance(3)) images[1] else null;
    cursor.image = if (chance(5)) null else &target_surface;
    c.nested_cursor(cursor);
}

fn stateStep() void {
    switch (below(16)) {
        0...2 => wants_callbacks = true,
        3, 4 => if (!wants_feedback) {
            wants_feedback = true;
            c.wl_list_insert(&target_surface.feedback, &feedback_link);
        },
        5 => capture_ticket = 1 + below(90),
        6 => lock_epoch = 1 + below(5),
        7 => barrier = 1 + below(90),
        8 => server.locker = if (server.locker == null) @ptrCast(&word) else null,
        9 => seat.grab.target = if (chance(2)) &target_surface else null,
        10 => seat.transfer = if (chance(2)) @ptrCast(&word) else null,
        11 => seat.desktop_grab = chance(2),
        12 => flush_error = if (chance(60)) .PIPE else .AGAIN,
        13 => dispatch_fails = chance(150),
        else => c.schedule_callbacks(server),
    }
}

// Do not let a parent tick, a discarded buffer or a changed output satisfy
// the observer; only a distinct actual commit carries its receipt.
fn frameProof(state: *Server) !void {
    state.desktop_input = &receipt_host;
    state.head_count = 1;
    state.capture_layout_revision = 1;
    parentEvents(); // globals
    parentEvents(); // registry sync
    const role = find(&c.xdg_surface_interface) orelse return error.NoRole;
    events(c.struct_xdg_surface_listener, role).configure.?(dataOf(role), trace.proxy(c.struct_xdg_surface, role), 10);
    if (state.failed != 0 or receipts_submitted != 1 or receipts_presented != 0) {
        std.debug.print("initial state failed={} submitted={} presented={}\n", .{ state.failed, receipts_submitted, receipts_presented });
        return error.InitialCommit;
    }
    try expect(state.request_frame.?(state));
    const before_tick = animation_ticks;
    if (find(&c.wl_callback_interface)) |tick| callback(tick);
    // An animation tick cannot satisfy a wait for a presented frame.
    try expect(animation_ticks == before_tick + 1);
    try expect(receipts_presented == 0);
    var index = find(&c.wp_presentation_feedback_interface) orelse return error.NoFeedback;
    events(c.struct_wp_presentation_feedback_listener, index).presented.?(dataOf(index), trace.proxy(c.struct_wp_presentation_feedback, index), 0, 1, 0, 0, 0, 1, 0);
    try expect(receipts_presented == 1 and last_receipt == 1);

    // Produce two visibly different, naturally requested commits.
    for (0..2) |i| {
        const buffer = find(&c.wl_buffer_interface) orelse return error.NoBuffer;
        events(c.struct_wl_buffer_listener, buffer).release.?(dataOf(buffer), trace.proxy(c.struct_wl_buffer, buffer));
        content[0] +%= 1;
        pending = .{ .width = 1, .height = 1 };
        repaint(state);
        if (state.failed != 0 or receipts_submitted != i + 2 or receipts_presented != 1) {
            std.debug.print("commit {} failed={} submitted={} presented={}\n", .{ i, state.failed, receipts_submitted, receipts_presented });
            return error.LaterCommit;
        }
        index = find(&c.wp_presentation_feedback_interface) orelse return error.NoFeedback;
        const listener = events(c.struct_wp_presentation_feedback_listener, index);
        const feedback = trace.proxy(c.struct_wp_presentation_feedback, index);
        if (i == 0) listener.discarded.?(dataOf(index), feedback) else {
            state.capture_layout_revision += 1;
            listener.presented.?(dataOf(index), feedback, 0, 2, 0, 0, 0, 2, 0);
        }
        try expect(receipts_presented == 1);
    }
}

export fn run_server(name: [*:0]const u8, backend: *const c.struct_native_output) c_int {
    log(.session, .{ std.mem.span(name).len, std.mem.span(backend.model).len });
    var state: Server = .{ .backend = backend, .full_repaint = true };
    server = &state;
    seat = .{ .server = server };
    seat.cursor.server = server;
    target_surface = .{ .server = server };
    for ([_]*c.struct_wl_list{ &state.surfaces, &target_surface.feedback }) |list| c.wl_list_init(list);
    c.wl_list_insert(&state.surfaces, &target_surface.link);
    state.output = c.pixman_image_create_bits(c.PIXMAN_x8r8g8b8, 32, 24, null, 0);
    state.logical = .{ .width = 32, .height = 24 };
    state.heads[0].mode = .{ .width = 32, .height = 24, .scale = 120 };
    @memset(&content, 0x336699);
    var buffer: c.struct_rediwm_buffer = .{};
    const images = [_]?*Image{ null, c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 6, 5, null, 0), c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 9, 7, null, 0) };
    for (images[1..], 1..) |image, i| @memset(c.pixman_image_get_data(image)[0..30], @intCast(0x40201008 * i));
    seat.cursor.pointer = trace.proxy(c.struct_wl_pointer, trace.create(&c.wl_pointer_interface).?);
    const pointer = trace.indexOf(@ptrCast(seat.cursor.pointer));

    const started = backend.start.?(server);
    log(.backend, .{started});
    if (started and frame_proof) frameProof(&state) catch |err| {
        std.debug.print("frame receipt fixture: {t}\n", .{err});
        state.failed = 1;
    } else if (started) for (0..2500) |step| {
        if (state.failed != 0) break;
        if (step == 400 and chance(3)) trace.refused = refusable[below(refusable.len)];
        switch (below(12)) {
            0...4 => _ = dispatcher.?(77, if (chance(300)) c.WL_EVENT_HANGUP else if (chance(8)) c.WL_EVENT_WRITABLE else c.WL_EVENT_READABLE, dispatcher_data),
            5...7 => if (seat.protocols.window != null) paint(),
            8 => if (seat.protocols.window != null) cursorStep(&seat.cursor, &images, &buffer),
            9 => if (state.render_idle != null) render(),
            10 => if (state.gpu_pending) {
                Gpu.log(.ready, .{});
                state.gpu_pending = false;
                state.gpu_ready.?(server);
            },
            else => stateStep(),
        }
        log(.state, .{ state.failed, state.frame_pending, state.gpu_pending, state.damage.x, state.damage.width, state.full_repaint, state.batch_frames });
    };
    trace.refused = null;
    state.publish = null;
    backend.finish.?(server);
    log(.finished, .{state.failed});
    trace.proxies[pointer].alive = false;
    for (images[1..]) |image| _ = c.pixman_image_unref(image);
    _ = c.pixman_image_unref(state.output);
    return state.failed;
}
const refusable = [_]*const c.struct_wl_interface{ &c.wl_callback_interface, &c.wl_shm_pool_interface, &c.wl_buffer_interface, &c.wp_presentation_feedback_interface };

extern fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern fn unsetenv(name: [*:0]const u8) c_int;

fn nextDescriptor() c_int {
    const fd = std.c.dup(2);
    _ = std.c.close(fd);
    return fd;
}

test "nested sessions show the same frames on their parent as the recording" {
    var directory: [64:0]u8 = @splat(0);
    _ = try std.fmt.bufPrintSentinel(&directory, "/tmp/native-nested-test-{d}", .{std.c.getpid()}, 0);
    try expect(std.c.mkdir(&directory, 0o700) == 0 and std.c.chdir(&directory) == 0);
    try expect(c.mknod("parent", c.S_IFSOCK | 0o600, 0) == 0);
    try expect(std.c.mkdir("folder", 0o700) == 0);
    trace.reset();
    trace.instances = true;
    trace.observe = observe;
    prng = .init(541);
    const descriptor = nextDescriptor();

    for ([_][*:0]const u8{ "", "a/b", "native-t" }) |parent| try expect(c.run_nested(parent, "native-t", null) == 2);
    try expect(setenv("WAYLAND_SOCKET", "3", 1) == 0);
    try expect(c.run_nested("parent", "native-t", null) == 2);
    try expect(unsetenv("WAYLAND_SOCKET") == 0);

    for (0..60) |session| {
        announced = false;
        synced = false;
        dispatch_fails = false;
        flush_error = null;
        wants_callbacks = false;
        wants_feedback = false;
        capture_ticket = 0;
        lock_epoch = 0;
        barrier = 0;
        screen_width = 0;
        pending = .{};
        shadows = @splat(.{});
        views = @splat(.{});
        trace.proxy_version = if (chance(3)) 3 else 4;
        globals = .full;
        if (chance(4)) globals.remove(.wp_viewporter);
        if (chance(12)) globals.remove(std.enums.values(Global)[below(3)]);
        const parent: [*:0]const u8 = if (session == 7) "missing" else if (session == 8) "folder" else "parent";
        // A parent without presentation time never reports a frame.
        _ = c.run_nested(parent, "native-t", if (chance(2)) &host else null);
        for (trace.proxies, 0..) |object, i| if (object.alive) {
            std.debug.print("session {d} leaks object {d}: {s}\n", .{ session, i, object.interface.?.name });
            return error.LeakedObject;
        };
        try expect(bos == 0 and nextDescriptor() == descriptor);
    }
    // Every temporary file was unlinked at once.
    try expect(std.c.unlink("parent") == 0 and std.c.rmdir("folder") == 0);
    try expect(std.c.chdir("/") == 0 and std.c.rmdir(&directory) == 0);
    try calls.expectComplete();
    if (gpu) try Gpu.expectComplete();
    try std.testing.expectEqual(recorded, trace.hash);
}

test "nested observation requires actual presentation and rejects discard and replacement" {
    if (gpu) return error.SkipZigTest;
    var directory: [64:0]u8 = @splat(0);
    _ = try std.fmt.bufPrintSentinel(&directory, "/tmp/native-receipt-test-{d}", .{std.c.getpid()}, 0);
    try expect(std.c.mkdir(&directory, 0o700) == 0 and std.c.chdir(&directory) == 0);
    try expect(c.mknod("parent", c.S_IFSOCK | 0o600, 0) == 0);
    defer {
        _ = std.c.unlink("parent");
        _ = std.c.chdir("/");
        _ = std.c.rmdir(&directory);
    }
    trace.reset();
    trace.instances = true;
    trace.observe = observe;
    prng = .init(541);
    announced = false;
    synced = false;
    dispatch_fails = false;
    flush_error = null;
    wants_callbacks = false;
    wants_feedback = false;
    capture_ticket = 0;
    lock_epoch = 0;
    barrier = 0;
    screen_width = 0;
    pending = .{};
    shadows = @splat(.{});
    views = @splat(.{});
    trace.proxy_version = 4;
    globals = .full;
    frame_proof = true;
    defer frame_proof = false;
    receipts_submitted = 0;
    receipts_presented = 0;
    last_receipt = 0;
    try expect(c.run_nested("parent", "native-t", null) == 0);
    try expect(receipts_submitted == 3 and receipts_presented == 1);
    for (trace.proxies) |object| try expect(!object.alive);
}
