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

    fn handle(self: *Entry) R {
        return &self.resource;
    }

    fn requests(self: *Entry, comptime T: type) *const T {
        return @ptrCast(@alignCast(self.implementation.?));
    }
};
var entries: [8]Entry = @splat(.{});
var bindings: [8]c.wl_global_bind_func_t = @splat(null);
var globals: usize = 0;
var errors: usize = 0;
var last_error: u32 = 0;
var alpha: f32 = 0;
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
export fn wl_resource_create(_: Client, _: Interface, version: c_int, id: u32) R {
    if (id >= entries.len) return null;
    entries[id] = .{ .version = version };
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
export fn rediwm_buffer_set_alpha_multiplier(_: [*c]c.struct_rediwm_buffer, value: f32) void {
    alpha = value;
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
    try expect(surface.visual.mask != null and alpha == 128.0 / 255.0);
    c.destroy_request(null, surface.alpha_modifier);
    try expect(surface.alpha_modifier == null and surface.pending_opacity == 0xffffffff);
    c.apply_opacity(&surface, surface.pending_opacity);
    try expect(surface.visual.mask == null and alpha == 1);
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
