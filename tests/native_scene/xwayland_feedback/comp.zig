const std = @import("std");
const c = @import("native_scene");
const Surface = c.struct_surface;
extern const wl_compositor_interface: c.struct_wl_interface;
extern const wl_output_interface: c.struct_wl_interface;
extern const wl_surface_interface: c.struct_wl_interface;
extern const wl_region_interface: c.struct_wl_interface;
extern const wl_callback_interface: c.struct_wl_interface;
extern const xwayland_shell_v1_interface: c.struct_wl_interface;
extern const xwayland_surface_v1_interface: c.struct_wl_interface;
extern fn wl_display_init_shm(*c.struct_wl_display) c_int;
const R = ?*c.struct_wl_resource;
const C = ?*c.struct_wl_client;

var server: c.struct_server = undefined;
var graphics: u64 align(16) = 0;
var pool: ?*c.struct_dma_formats = null;
var serials: [32]struct { s: ?*Surface = null, serial: u32 = 0 } = @splat(.{});
var count: usize = 0;
const layouts = [_]u64{ 0x020000044051ba01, 0x0200000440517901, 0x0200000000401901, 0x0200000000000901, 0 };

export fn gpu_formats(_: ?*c.struct_graphics) ?*c.struct_dma_formats {
    return pool;
}
export fn gpu_enumerate(_: ?*c.struct_graphics, t: *c.struct_dma_formats) ?[*:0]const u8 {
    for ([_]u32{ c.DRM_FORMAT_ARGB8888, c.DRM_FORMAT_XRGB8888 }) |f| for (layouts) |m| {
        _ = c.dma_offer(t, f, m);
    };
    return "/dev/null";
}
export fn gpu_import(_: ?*c.struct_graphics, _: *const c.struct_dma_layout, _: bool) ?*c.struct_gpu_image {
    return null;
}
export fn gpu_drop(_: ?*c.struct_gpu_image) void {}
export fn native_wake_fd() c_int {
    return -1;
}
export fn tree_resume(_: *c.struct_server) void {}
export fn drmGetCap(_: c_int, _: u64, _: *u64) c_int {
    return -1;
}
export fn drmSyncobjCreate(_: c_int, _: u32, _: *u32) c_int {
    return -1;
}
export fn drmSyncobjDestroy(_: c_int, _: u32) c_int {
    return -1;
}
export fn drmSyncobjFDToHandle(_: c_int, _: c_int, _: *u32) c_int {
    return -1;
}
export fn drmSyncobjEventfd(_: c_int, _: u32, _: u64, _: c_int, _: u32) c_int {
    return -1;
}
export fn drmSyncobjTimelineSignal(_: c_int, _: *const u32, _: *const u64, _: u32) c_int {
    return -1;
}

fn nop() callconv(.c) void {}
fn destroy(_: C, r: R) callconv(.c) void {
    c.wl_resource_destroy(r);
}
fn frame(client: C, _: R, id: u32) callconv(.c) void {
    _ = c.wl_resource_create(client, &wl_callback_interface, 1, id);
}
// Every request slot; the ones that make objects are real.
var region_impl = [_]*const anyopaque{ @ptrCast(&destroy), @ptrCast(&nop), @ptrCast(&nop) };
var surface_impl = [_]*const anyopaque{ @ptrCast(&destroy), @ptrCast(&nop), @ptrCast(&nop), @ptrCast(&frame), @ptrCast(&nop), @ptrCast(&nop), @ptrCast(&nop), @ptrCast(&nop), @ptrCast(&nop), @ptrCast(&nop), @ptrCast(&nop) };
fn gone(r: R) callconv(.c) void {
    for (serials[0..count]) |*e| if (e.s == @as(?*Surface, @ptrCast(@alignCast(c.wl_resource_get_user_data(r))))) {
        e.s = null;
    };
}
fn createSurface(client: C, m: R, id: u32) callconv(.c) void {
    const s = std.heap.c_allocator.create(Surface) catch unreachable;
    s.* = .{ .server = &server };
    s.base = c.wl_resource_create(client, &wl_surface_interface, c.wl_resource_get_version(m), id);
    c.wl_resource_set_implementation(s.base, @ptrCast(&surface_impl), s, gone);
}
fn createRegion(client: C, _: R, id: u32) callconv(.c) void {
    const r = c.wl_resource_create(client, &wl_region_interface, 1, id);
    c.wl_resource_set_implementation(r, @ptrCast(&region_impl), null, null);
}
var compositor_impl = [_]*const anyopaque{ @ptrCast(&createSurface), @ptrCast(&createRegion) };
fn setSerial(_: C, r: R, lo: u32, _: u32) callconv(.c) void {
    serials[count] = .{ .s = @ptrCast(@alignCast(c.wl_resource_get_user_data(r))), .serial = lo };
    count += 1;
}
var xsurface_impl = [_]*const anyopaque{ @ptrCast(&setSerial), @ptrCast(&destroy) };
fn getX(client: C, _: R, id: u32, surface: R) callconv(.c) void {
    const r = c.wl_resource_create(client, &xwayland_surface_v1_interface, 1, id);
    c.wl_resource_set_implementation(r, @ptrCast(&xsurface_impl), c.wl_resource_get_user_data(surface), null);
}
var shell_impl = [_]*const anyopaque{ @ptrCast(&destroy), @ptrCast(&getX) };
fn bindC(client: C, _: ?*anyopaque, v: u32, id: u32) callconv(.c) void {
    c.wl_resource_set_implementation(c.wl_resource_create(client, &wl_compositor_interface, @intCast(v), id), @ptrCast(&compositor_impl), null, null);
}
fn bindS(client: C, _: ?*anyopaque, v: u32, id: u32) callconv(.c) void {
    c.wl_resource_set_implementation(c.wl_resource_create(client, &xwayland_shell_v1_interface, @intCast(v), id), @ptrCast(&shell_impl), null, null);
}
fn bindO(client: C, _: ?*anyopaque, v: u32, id: u32) callconv(.c) void {
    const r = c.wl_resource_create(client, &wl_output_interface, @intCast(v), id);
    c.wl_resource_set_implementation(r, null, null, null);
    c.wl_resource_post_event(r, 0, @as(i32, 0), @as(i32, 0), @as(i32, 300), @as(i32, 200), @as(i32, 0), "a", "b", @as(i32, 0));
    c.wl_resource_post_event(r, 1, @as(u32, 3), @as(i32, 640), @as(i32, 480), @as(i32, 60000));
    c.wl_resource_post_event(r, 2);
}

var line: [64]u8 = undefined;
fn input(_: c_int, _: u32, data: ?*anyopaque) callconv(.c) c_int {
    const n = std.c.read(0, &line, line.len);
    if (n <= 0) {
        c.wl_display_terminate(@ptrCast(data));
        return 0;
    }
    const text = std.mem.trimEnd(u8, line[0..@intCast(n)], "\n");
    if (std.mem.startsWith(u8, text, "full ")) {
        const serial = std.fmt.parseInt(u32, text[5..], 10) catch 0;
        for (serials[0..count]) |e| if (e.serial == serial and e.s != null) {
            const s = e.s.?;
            s.map_id = 7;
            s.root = s;
            s.fullscreen = true;
            s.xwindow = @ptrCast(s); // only tested for null
            server.focused_window = 7;
        };
    } else server.heads[0].mode.identity +%= 1; // the mode went: withdrawn
    c.dma_scanout_refresh(&server);
    std.debug.print("ok\n", .{});
    return 0;
}

pub fn main() !void {
    const display = c.wl_display_create().?;
    server = .{ .display = display, .graphics = @ptrCast(&graphics), .head_count = 1 };
    server.heads[0].mode.identity = 1;
    _ = wl_display_init_shm(display);
    _ = c.wl_global_create(display, &wl_compositor_interface, 4, null, bindC);
    _ = c.wl_global_create(display, &wl_output_interface, 2, null, bindO);
    _ = c.wl_global_create(display, &xwayland_shell_v1_interface, 1, null, bindS);
    pool = c.dma_start(&server, @ptrCast(&graphics));
    var zero: c.struct_stat = undefined;
    _ = c.stat("/dev/zero", &zero);
    var shown: [2 * (layouts.len - 1)]c.struct_dma_format = undefined;
    for (layouts[1..], 0..) |m, i| {
        shown[2 * i] = .{ .format = c.DRM_FORMAT_XRGB8888, .modifier = m };
        shown[2 * i + 1] = .{ .format = c.DRM_FORMAT_ARGB8888, .modifier = m };
    }
    c.dma_scanout_offer(&server, 0, zero.st_rdev, &shown, shown.len);
    const loop = c.wl_display_get_event_loop(display);
    _ = c.wl_event_loop_add_fd(loop, 0, c.WL_EVENT_READABLE, input, display);
    const fd = try std.fmt.parseInt(c_int, std.mem.span(std.c.getenv("SERVER_FD").?), 10);
    _ = c.wl_client_create(display, fd);
    c.wl_display_run(display);
}
