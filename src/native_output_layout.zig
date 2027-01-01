// Logical coordinates are shared by the scene, input and wl_output.
// Scanout regions stay packed horizontally regardless of logical placement.
const std = @import("std");
const c = @import("native_scene");
const isWindow = @import("native_surface_role.zig").isWindow;
const wl = @import("native_resource.zig");
const Row = @import("output/auto_row.zig");
const Server = c.struct_server;
const Head = c.struct_output_head;
const Mode = c.struct_output_mode;
const Box = c.struct_rediwm_snap;
// Bound the shared CPU and GL backing images independently of connector count.
const max_pixels = 2 * c.MAX_SIDE * c.MAX_SIDE;
const unit: u32 = c.SCALE_UNIT;

export fn output_name(mode: *Mode, index: c_uint) void {
    if (mode.name[0] == 0) _ = std.fmt.bufPrintSentinel(&mode.name, "NATIVE-{d}", .{index +% 1}, 0) catch unreachable;
}

fn sendMode(head: *Head, resource: wl.Resource) void {
    const server: *Server = head.server;
    const mode = &head.mode;
    const model: [*c]const u8 = if (server.backend != null) server.backend.*.model else "Headless";
    c.wl_output_send_geometry(resource, head.box.x, head.box.y, mode.physical_width, mode.physical_height, c.WL_OUTPUT_SUBPIXEL_UNKNOWN, "RediWM", model, @intCast(mode.transform));
    c.wl_output_send_mode(resource, c.WL_OUTPUT_MODE_CURRENT | c.WL_OUTPUT_MODE_PREFERRED, mode.width, mode.height, mode.refresh_mhz);
    const version = c.wl_resource_get_version(resource);
    if (version >= c.WL_OUTPUT_SCALE_SINCE_VERSION)
        c.wl_output_send_scale(resource, @intCast((@as(u64, mode.scale) + unit - 1) / unit));
    if (version >= c.WL_OUTPUT_DONE_SINCE_VERSION) c.wl_output_send_done(resource);
}

export fn output_resized(server: *Server) void {
    c.layer_arrange(server, true);
    c.lock_resize(server);
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| {
        if (surface.top != null and surface.phase != c.INITIAL and (surface.maximized or surface.fullscreen or surface.tile != 0))
            c.window_configure(surface);
        if (@hasDecl(c, "xwm_reconfigure")) if (surface.xwindow != null) c.xwm_reconfigure(surface);
    }
}

fn gone(resource: wl.Resource) callconv(.c) void {
    c.wl_list_remove(c.wl_resource_get_link(resource));
}

const requests: c.struct_wl_output_interface = .{ .release = wl.destroy_request };
fn bind(client: wl.Client, data: ?*anyopaque, version: u32, id: u32) callconv(.c) void {
    const head: *Head = @ptrCast(@alignCast(data.?));
    const server: *Server = head.server;
    const resource = wl.create_version(client, id, version, &c.wl_output_interface, &requests, head, gone);
    if (resource == null) return;
    c.wl_list_insert(&server.output_bindings, c.wl_resource_get_link(resource));
    if (version >= c.WL_OUTPUT_NAME_SINCE_VERSION) {
        c.wl_output_send_name(resource, &head.mode.name);
        const description: [*c]const u8 = if (server.backend != null) server.backend.*.description else "RediWM virtual output";
        c.wl_output_send_description(resource, description);
    }
    sendMode(head, resource);
    if (server.docks) |docks| docks.*.output_bound.?(head, resource);
    const bit = @as(u32, 1) << @intCast(head.index);
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| {
        if (surface.visual.outputs & bit != 0 and surface.base != null and c.wl_resource_get_client(surface.base) == client)
            c.wl_surface_send_enter(surface.base, resource);
    }
}

fn logicalExtent(pixels: i32, scale: u32) i32 {
    if (scale == 0) return pixels;
    return @intCast(@max(1, (@as(u64, @intCast(pixels)) * unit + scale / 2) / scale));
}

fn moved(value: i32, from: i32, to: i32) i32 {
    return c.rediwm_node_coordinate(@as(i64, value) - from + to);
}

// A floating window follows its connector or falls back to the primary.
fn relocate(server: *Server, modes: []const Mode, boxes: []const Box) void {
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| {
        if (surface.map_id == 0 or !isWindow(surface)) continue;
        const old = surface.visual.primary;
        if (old >= c.MAX_HEADS or server.heads[old].mode.identity == 0) continue;
        const previous = &server.heads[old];
        const next = for (modes, 0..) |mode, i| {
            if (mode.identity == previous.mode.identity) break i;
        } else 0;
        const destination = boxes[next];
        surface.visual.primary = @intCast(next);
        const box = c.window_bounds(surface);
        var x = @as(i64, box.x) - previous.box.x;
        var y = @as(i64, box.y) - previous.box.y;
        if (x >= destination.width or x + box.width <= 0) x = 0;
        if (y >= destination.height or y + box.height <= 0) y = 0;
        if (!surface.fullscreen and !surface.maximized and surface.tile == 0)
            c.rediwm_node_set_position(&surface.tree.*.node, c.rediwm_node_coordinate(x + destination.x - surface.window.geometry.x), c.rediwm_node_coordinate(y + destination.y - surface.window.geometry.y));
        const restore = &surface.restore;
        if (restore.width != 0 and c.rediwm_snap_contains(previous.box, @floatFromInt(restore.x), @floatFromInt(restore.y))) {
            restore.x = moved(restore.x, previous.box.x, destination.x);
            restore.y = moved(restore.y, previous.box.y, destination.y);
        }
    }
}

// The desktop paints one logical raster including gaps. Bound it separately
// from the packed physical framebuffer before allocating either one.
fn arrange(modes: []const Mode, pixels: []const Box, boxes: []Box) ?Box {
    var row: Row = .{};
    for (modes, pixels, boxes) |mode, pixel, *box| {
        box.* = .{ .x = mode.x, .y = mode.y, .width = logicalExtent(pixel.width, mode.scale), .height = logicalExtent(pixel.height, mode.scale) };
        if (mode.positioned) row.include(box.x, box.y, box.width);
    }
    for (modes, boxes) |mode, *box| {
        if (!mode.positioned) box.x, box.y = row.take(box.width);
    }
    var left: i64 = boxes[0].x;
    var top: i64 = boxes[0].y;
    var right = left;
    var bottom = top;
    for (boxes) |box| {
        left = @min(left, box.x);
        top = @min(top, box.y);
        right = @max(right, @as(i64, box.x) + box.width);
        bottom = @max(bottom, @as(i64, box.y) + box.height);
    }
    // Input coordinates must fit Wayland's signed 24.8 fixed-point format.
    const low = std.math.minInt(i32) / 256;
    const high = std.math.maxInt(i32) / 256;
    if (left < low or top < low or right > high or bottom > high or
        right - left > @divTrunc(max_pixels, bottom - top)) return null;
    return .{ .x = @intCast(left), .y = @intCast(top), .width = @intCast(right - left), .height = @intCast(bottom - top) };
}

fn truncate(server: *Server, count: usize) void {
    while (server.head_count > count) {
        server.head_count -= 1;
        c.output_remove_head(&server.heads[server.head_count]);
    }
}

export fn output_layout(server: *Server, requested: [*c]const Mode, count: c_uint) bool {
    if (count > c.MAX_HEADS) return false;
    if (count == 0) {
        server.capture_layout_revision +%= 1;
        truncate(server, 0);
        return true;
    }
    const modes = requested[0..count];
    var pixels: [c.MAX_HEADS]Box = undefined;
    var width: i32 = 0;
    var height: i32 = 0;
    for (modes, pixels[0..count]) |mode, *pixel| {
        if (mode.width < 1 or mode.height < 1 or mode.width > c.MAX_SIDE or mode.height > c.MAX_SIDE) return false;
        // Compose upright. Only the last copy into a DRM buffer uses the
        // connector's native orientation. Odd Wayland transforms swap axes.
        if (mode.transform > c.WL_OUTPUT_TRANSFORM_FLIPPED_270) return false;
        const swap = mode.transform & 1 != 0;
        pixel.* = .{ .x = width, .width = if (swap) mode.height else mode.width, .height = if (swap) mode.width else mode.height };
        width += pixel.width;
        height = @max(height, pixel.height);
    }
    if (width > @divTrunc(max_pixels, height)) return false;
    var boxes: [c.MAX_HEADS]Box = undefined;
    const bounds = arrange(modes, pixels[0..count], boxes[0..count]) orelse return false;
    if (server.output == null or width != c.pixman_image_get_width(server.output) or height != c.pixman_image_get_height(server.output)) {
        const image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, width, height, null, 0) orelse return false;
        if (server.output != null) _ = c.pixman_image_unref(server.output);
        server.output = image;
    }
    // A one-shot screenshot is pinned to the layout selected by the user.
    // Retire it if any head slot/geometry is replaced before presentation.
    server.capture_layout_revision +%= 1;
    if (modes[0].identity != 0) relocate(server, modes, boxes[0..count]);
    truncate(server, count);
    server.logical = bounds;
    server.full_repaint = true;
    for (server.heads[0..count], modes, 0..) |*head, mode, i| {
        if (head.global != null and head.mode.identity != mode.identity) c.output_remove_head(head);
        head.server = server;
        head.index = @intCast(i);
        head.mode = mode;
        output_name(&head.mode, head.index);
        if (head.mode.scale == 0) head.mode.scale = unit;
        head.pixels = pixels[i];
        head.box = boxes[i];
        if (head.global != null) continue;
        c.wl_list_init(&head.logical_outputs);
        c.wl_list_init(&head.color_outputs);
        head.global = c.wl_global_create(server.display, &c.wl_output_interface, 4, head, bind) orelse return false;
    }
    server.head_count = count;
    if (@hasDecl(c, "xwm_refresh_scale")) c.xwm_refresh_scale(server);
    for (server.heads[0..count]) |*head| c.logical_outputs_update(head);
    const bindings = &server.output_bindings;
    var link = bindings.next;
    while (link != bindings) : (link = link.*.next) {
        const resource = c.wl_resource_from_link(link);
        if (wl.owner(Head, resource)) |head| sendMode(head, resource);
    }
    @import("native_state_note.zig").changed(server);
    if (server.outputs_changed) |tell| tell(server);
    return true;
}
