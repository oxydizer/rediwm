// A child may change the cursor only for its own current pointer focus.
// Forward shapes using the parent's enter serial, never the child's.
const std = @import("std");
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const Client = wl.Client;
const Resource = wl.Resource;
const Cursor = c.struct_cursor;
const Surface = c.struct_surface;
const alloc = std.heap.c_allocator;
const default_shape = c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_DEFAULT;
const trace = @import("native_cursor_trace.zig");

fn imageReady(cursor: *const Cursor) bool {
    return cursor.image != null and cursor.image.*.visual.buffer != null and cursor.image.*.visual.buffer.*.image != null;
}

fn traceState(cursor: *const Cursor, comptime site: []const u8, previous_image: bool, previous_hidden: bool) void {
    if (!cursor.local or !trace.active()) return;
    trace.record(site, "revision={d} focus={d} old_client_image={d} client_image={d} image_ready={d} old_hidden={d} hidden={d} hotspot={d},{d}", .{
        cursor.revision,                  @intFromBool(cursor.client != null), @intFromBool(previous_image), @intFromBool(cursor.image != null),
        @intFromBool(imageReady(cursor)), @intFromBool(previous_hidden),       @intFromBool(cursor.hidden),  cursor.x,
        cursor.y,
    });
}

fn detach(cursor: *Cursor) void {
    if (cursor.image == null) return;
    cursor.image.*.cursor_commit = null;
    c.wl_list_remove(&cursor.destroyed.link);
    cursor.image = null;
}

fn shape(cursor: *Cursor, value: u32) void {
    detach(cursor);
    cursor.shape = value;
    cursor.hidden = false;
    if (!cursor.inside or cursor.device == null or cursor.server.*.publish == null) return;
    c.wp_cursor_shape_device_v1_set_shape(cursor.device, cursor.parent_serial, value);
    c.nested_flush(cursor.server);
}

// Called only for a real compositor-owned pointer target. Never replace
// a client's authorized shape or image with a server-side resize cue.
pub export fn cursor_compositor_shape(cursor: *Cursor, value: u32) void {
    if (cursor.client != null) return;
    if (cursor.shape == value and cursor.image == null and !cursor.hidden) return;
    shape(cursor, value);
    if (cursor.local) refresh(cursor);
}

pub export fn cursor_focus(cursor: *Cursor, target: ?*Surface, serial: u32) void {
    const previous_image = cursor.image != null;
    const previous_hidden = cursor.hidden;
    cursor.client = if (target) |surface| c.wl_resource_get_client(surface.base) else null;
    cursor.child_serial = serial;
    shape(cursor, default_shape);
    traceState(cursor, "focus", previous_image, previous_hidden);
}

fn destroyed(listener: [*c]c.struct_wl_listener, _: ?*anyopaque) callconv(.c) void {
    const ptr: *c.struct_wl_listener = listener;
    const cursor: *Cursor = @fieldParentPtr("destroyed", ptr);
    const previous_image = cursor.image != null;
    const previous_hidden = cursor.hidden;
    shape(cursor, default_shape);
    traceState(cursor, "destroyed", previous_image, previous_hidden);
    if (cursor.local) @import("native_repaint_origin.zig").emit(cursor.server, .cursor_destroyed);
}

fn refresh(cursor: *Cursor) void {
    if (cursor.local) @import("native_repaint_origin.zig").emit(cursor.server, .cursor_refresh) else c.nested_cursor(cursor);
}

fn committed(surface: [*c]Surface, dx: i32, dy: i32) callconv(.c) void {
    const cursor = &surface.*.server.*.seat.*.cursor;
    cursor.revision +%= 1;
    cursor.x = c.rediwm_node_coordinate(@as(i64, cursor.x) - dx);
    cursor.y = c.rediwm_node_coordinate(@as(i64, cursor.y) - dy);
    traceState(cursor, "image_commit", cursor.image != null, cursor.hidden);
    refresh(cursor);
}

fn authorized(cursor: *Cursor, client: Client, serial: u32) bool {
    return (cursor.pointer != null or cursor.local) and cursor.inside and client == cursor.client and serial == cursor.child_serial;
}

pub export fn cursor_set(client: Client, pointer: Resource, serial: u32, resource: Resource, x: i32, y: i32) void {
    const seat = wl.owner(c.struct_seat, pointer).?;
    const cursor = &seat.cursor;
    if (!authorized(cursor, client, serial)) return;
    const surface = if (resource == null) null else wl.owner(Surface, resource);
    if (surface) |s| {
        if (s.role != null or s.lock_role or s.drag_role or s.constructed or s.was_child)
            return c.wl_resource_post_error(pointer, c.WL_POINTER_ERROR_ROLE, "surface already has a role");
    }
    const previous_image = cursor.image != null;
    const previous_hidden = cursor.hidden;
    const same_surface = surface != null and cursor.image == @as([*c]Surface, surface);
    detach(cursor);
    cursor.revision +%= 1;
    cursor.hidden = surface == null;
    cursor.x = x;
    cursor.y = y;
    if (surface) |s| {
        s.cursor_role = true;
        s.cursor_commit = committed;
        cursor.image = s;
        cursor.destroyed.notify = destroyed;
        c.wl_resource_add_destroy_listener(resource, &cursor.destroyed);
        c.schedule_callbacks(s.server);
    }
    if (cursor.local and trace.active()) trace.record("surface_request", "same_surface={d}", .{@intFromBool(same_surface)});
    traceState(cursor, "set_cursor", previous_image, previous_hidden);
    refresh(cursor);
}

const Device = struct {
    cursor: ?*Cursor,
    listener: c.struct_wl_listener = .{ .notify = pointerDestroyed },

    fn pointerDestroyed(listener: [*c]c.struct_wl_listener, _: ?*anyopaque) callconv(.c) void {
        const ptr: *c.struct_wl_listener = listener;
        const self: *Device = @fieldParentPtr("listener", ptr);
        c.wl_list_remove(&ptr.link);
        self.cursor = null;
    }
    fn gone(resource: Resource) callconv(.c) void {
        const self = wl.owner(Device, resource).?;
        if (self.cursor != null) c.wl_list_remove(&self.listener.link);
        alloc.destroy(self);
    }
};

fn setShape(client: Client, resource: Resource, serial: u32, value: u32) callconv(.c) void {
    const cursor = wl.owner(Device, resource).?.cursor orelse return;
    if (!authorized(cursor, client, serial)) return;
    if (value < default_shape or value > c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_ZOOM_OUT)
        return c.wl_resource_post_error(resource, c.WP_CURSOR_SHAPE_DEVICE_V1_ERROR_INVALID_SHAPE, "invalid shape");
    const same = cursor.shape == value and cursor.image == null and !cursor.hidden;
    const previous_image = cursor.image != null;
    const previous_hidden = cursor.hidden;
    shape(cursor, value);
    if (cursor.local and trace.active()) trace.record("shape_request", "shape={d}", .{value});
    traceState(cursor, "set_shape", previous_image, previous_hidden);
    if (cursor.local and !same) @import("native_repaint_origin.zig").emit(cursor.server, .cursor_set_shape);
}

const device_requests: c.struct_wp_cursor_shape_device_v1_interface = .{ .destroy = wl.destroy_request, .set_shape = setShape };
fn getPointer(client: Client, manager: Resource, id: u32, pointer: Resource) callconv(.c) void {
    const device = alloc.create(Device) catch return c.wl_client_post_no_memory(client);
    device.* = .{ .cursor = wl.owner(Cursor, manager) };
    if (wl.create_resource(client, id, &c.wp_cursor_shape_device_v1_interface, &device_requests, device, Device.gone) == null)
        return alloc.destroy(device);
    c.wl_resource_add_destroy_listener(pointer, &device.listener);
}

// This seat advertises no tablet global.
const manager_requests: c.struct_wp_cursor_shape_manager_v1_interface = .{ .destroy = wl.destroy_request, .get_pointer = getPointer };
fn bind(client: Client, data: ?*anyopaque, _: u32, id: u32) callconv(.c) void {
    _ = wl.create_resource(client, id, &c.wp_cursor_shape_manager_v1_interface, &manager_requests, data, null);
}

fn expose(cursor: *Cursor) bool {
    return c.wl_global_create(cursor.server.*.display, &c.wp_cursor_shape_manager_v1_interface, 1, cursor, bind) != null;
}

/// Once for a managed seat, which draws the shape itself (`direct_input_cursor`).
pub export fn cursor_local_init(cursor: *Cursor) bool {
    cursor.shape = default_shape;
    return expose(cursor);
}

pub export fn cursor_pointer(cursor: *Cursor, pointer: ?*c.struct_wl_pointer) void {
    if (cursor.device != null) c.wp_cursor_shape_device_v1_destroy(cursor.device);
    cursor.pointer = pointer;
    cursor.device = if (pointer != null and cursor.manager != null) c.wp_cursor_shape_manager_v1_get_pointer(cursor.manager, pointer) else null;
}

pub export fn cursor_bind(cursor: *Cursor, registry: ?*c.struct_wl_registry, name: u32) void {
    if (cursor.manager != null) return;
    cursor.manager = @ptrCast(c.wl_registry_bind(registry, name, &c.wp_cursor_shape_manager_v1_interface, 1) orelse return);
    cursor_pointer(cursor, cursor.pointer);
    if (!expose(cursor)) {
        cursor.server.*.failed = 1;
        c.wl_display_terminate(cursor.server.*.display);
    }
}

pub export fn cursor_finish(cursor: *Cursor) void {
    detach(cursor);
    cursor_pointer(cursor, null);
    if (cursor.manager != null) c.wp_cursor_shape_manager_v1_destroy(cursor.manager);
}
