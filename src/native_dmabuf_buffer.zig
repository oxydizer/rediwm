// Client DMA-BUFs: collecting planes, importing them, and the attachments
// that keep an import alive after its wl_buffer is gone.
const std = @import("std");
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const timeline = @import("native_timeline.zig");
const Formats = @import("native_dmabuf.zig").Formats;
const alloc = std.heap.c_allocator;
const Client = wl.Client;
const Resource = wl.Resource;
const Layout = c.struct_dma_layout;
const Texture = c.struct_texture;
const Image = c.pixman_image_t;
const planes = c.DMA_PLANES;
const int_max = std.math.maxInt(c_int);
const no_planes: Layout = .{ .fd = @splat(-1) };

const Buffer = struct {
    resource: Resource = null,
    image: *c.struct_gpu_image,
    layout: Layout,
    format: c.pixman_format_code_t,
    inverted: bool,
    capture_target: ?*c.struct_gpu_image = null,
    attachments: usize = 0,
    implicit_release: bool = false,

    fn disposeIfUnused(self: *Buffer) void {
        if (self.resource != null or self.attachments != 0) return;
        if (self.capture_target) |target| c.gpu_drop(target);
        c.gpu_drop(self.image);
        dma_close(&self.layout);
        alloc.destroy(self);
    }
};

const Params = struct { formats: *Formats, layout: Layout = no_planes, used: bool = false };

// Its address identifies our buffers. Identical constants may be merged, and
// every wl_buffer table looks the same, so this one has to be a variable.
var buffer_requests: c.struct_wl_buffer_interface = .{ .destroy = wl.destroy_request };

fn bufferGone(resource: Resource) callconv(.c) void {
    const buffer = wl.owner(Buffer, resource).?;
    buffer.resource = null;
    buffer.disposeIfUnused();
}

fn releaseImage(_: ?*Image, data: ?*anyopaque) callconv(.c) void {
    const texture: *Texture = @ptrCast(@alignCast(data.?));
    const buffer: *Buffer = @ptrCast(@alignCast(texture.buffer.?));
    if (texture.wait) |wait| @as(*timeline.Wait, @ptrCast(@alignCast(wait))).finish();
    alloc.destroy(texture);
    // Output rendering has completed all texture reads before a replacement
    // can drop the last reference. A destroyed wl_buffer gets no event.
    buffer.attachments -= 1;
    if (buffer.attachments == 0 and buffer.resource != null and buffer.implicit_release) {
        c.wl_buffer_send_release(buffer.resource);
        buffer.implicit_release = false;
    }
    buffer.disposeIfUnused();
}

export fn dma_resource(resource: Resource) bool {
    return c.wl_resource_instance_of(resource, &c.wl_buffer_interface, &buffer_requests) != 0;
}

// The recorder allocates full-sized, linear, non-inverted RGB buffers.
// Never turn an attached scene buffer into a writable capture target.
export fn dma_capture_target(graphics: ?*c.struct_graphics, resource: Resource, width: c_int, height: c_int) ?*c.struct_gpu_image {
    if (resource == null or !dma_resource(resource)) return null;
    const buffer = wl.owner(Buffer, resource) orelse return null;
    const layout = &buffer.layout;
    if (buffer.attachments != 0 or buffer.inverted or layout.width != width or layout.height != height or
        layout.planes != 1 or layout.format != c.DRM_FORMAT_XRGB8888 or layout.modifier != c.NATIVE_MOD_LINEAR) return null;
    if (buffer.capture_target == null) buffer.capture_target = c.gpu_import(graphics, layout, true);
    return buffer.capture_target;
}

// The placeholder image carries the texture. Its pixels stay unwritten until
// software rendering asks for them.
export fn dma_acquire(client: Client, surface: *c.struct_surface) ?*Image {
    const buffer = wl.owner(Buffer, surface.pending).?;
    const texture = alloc.create(Texture) catch {
        c.wl_client_post_no_memory(client);
        return null;
    };
    const image = c.pixman_image_create_bits_no_clear(buffer.format, buffer.layout.width, buffer.layout.height, null, 0) orelse {
        alloc.destroy(texture);
        c.wl_client_post_no_memory(client);
        return null;
    };
    const wait = timeline.attach(surface) catch {
        _ = c.pixman_image_unref(image);
        alloc.destroy(texture);
        c.wl_client_post_implementation_error(client, "cannot wait for DMA-BUF acquire point");
        return null;
    };
    if (wait == null) buffer.implicit_release = true;
    texture.* = .{ .buffer = @ptrCast(buffer), .image = buffer.image, .inverted = buffer.inverted, .wait = @ptrCast(wait) };
    buffer.attachments += 1;
    c.pixman_image_set_destroy_function(image, releaseImage, texture);
    return image;
}

export fn dma_scanout(pixels: *Image) ?*const Layout {
    const texture: *const Texture = @ptrCast(@alignCast(c.pixman_image_get_destroy_data(pixels) orelse return null));
    const buffer: *const Buffer = @ptrCast(@alignCast(texture.buffer orelse return null));
    return if (texture.inverted) null else &buffer.layout;
}

pub export fn dma_close(layout: *Layout) void {
    for (&layout.fd) |*fd| {
        if (fd.* >= 0) _ = std.c.close(fd.*);
        fd.* = -1;
    }
}

export fn dma_export(bo: *c.struct_gbm_bo, layout: *Layout) bool {
    layout.* = no_planes;
    layout.width = @bitCast(c.gbm_bo_get_width(bo));
    layout.height = @bitCast(c.gbm_bo_get_height(bo));
    layout.format = c.gbm_bo_get_format(bo);
    layout.modifier = c.gbm_bo_get_modifier(bo);
    layout.planes = @bitCast(c.gbm_bo_get_plane_count(bo));
    if (layout.planes == 0 or layout.planes > planes or layout.modifier == c.NATIVE_MOD_INVALID) return false;
    for (0..layout.planes) |i| {
        const plane: c_int = @intCast(i);
        layout.fd[i] = c.gbm_bo_get_fd_for_plane(bo, plane);
        if (layout.fd[i] < 0) {
            dma_close(layout);
            return false;
        }
        layout.offset[i] = c.gbm_bo_get_offset(bo, plane);
        layout.stride[i] = c.gbm_bo_get_stride_for_plane(bo, plane);
    }
    return true;
}

fn paramsGone(resource: Resource) callconv(.c) void {
    const params = wl.owner(Params, resource).?;
    dma_close(&params.layout);
    alloc.destroy(params);
}

const Refusal = struct { c_uint, [*:0]const u8 };

fn refuseCode(code: anytype, message: [*:0]const u8) Refusal {
    return .{ @intCast(code), message };
}

fn post(resource: Resource, refusal: Refusal) void {
    c.wl_resource_post_error(resource, refusal[0], refusal[1]);
}

fn refusePlane(params: *const Params, index: u32, offset: u32, stride: u32, modifier: u64) ?Refusal {
    if (params.used) return refuseCode(c.ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_ALREADY_USED, "params used");
    if (index >= planes) return refuseCode(c.ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_PLANE_IDX, "invalid plane");
    if (params.layout.fd[index] >= 0) return refuseCode(c.ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_PLANE_SET, "duplicate plane");
    if (params.layout.planes != 0 and modifier != params.layout.modifier) return refuseCode(c.ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_INVALID_FORMAT, "mixed modifiers");
    if (offset > int_max or stride == 0 or stride > int_max) return refuseCode(c.ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_OUT_OF_BOUNDS, "invalid plane layout");
    return null;
}

fn addPlane(_: Client, resource: Resource, fd: i32, index: u32, offset: u32, stride: u32, high: u32, low: u32) callconv(.c) void {
    const params = wl.owner(Params, resource).?;
    const modifier = if (c.wl_resource_get_version(resource) < 3) c.NATIVE_MOD_INVALID else @as(u64, high) << 32 | low;
    if (refusePlane(params, index, offset, stride, modifier)) |refusal| {
        post(resource, refusal);
        _ = std.c.close(fd);
        return;
    }
    const layout = &params.layout;
    layout.fd[index] = fd;
    layout.offset[index] = offset;
    layout.stride[index] = stride;
    layout.modifier = modifier;
    layout.planes += 1;
}

fn shortLinearPlane(layout: *const Layout, width: u64, height: u64) bool {
    const row = width * 4;
    const end = layout.offset[0] + (height - 1) * layout.stride[0] + row;
    if (layout.stride[0] < row) return true;
    var info: c.struct_stat = undefined;
    return c.fstat(layout.fd[0], &info) == 0 and info.st_size > 0 and end > @as(u64, @intCast(info.st_size));
}

fn refuseBuffer(params: *const Params, legacy: bool, width: i32, height: i32, format: u32) ?Refusal {
    const layout = &params.layout;
    if (width <= 0 or height <= 0) return refuseCode(c.ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_INVALID_DIMENSIONS, "empty buffer");
    if (layout.planes == 0 or layout.fd[0] < 0) return refuseCode(c.ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_INCOMPLETE, "missing first plane");
    for (layout.fd[0..layout.planes]) |fd| if (fd < 0) return refuseCode(c.ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_INCOMPLETE, "missing plane");
    if (!params.formats.supports(format, if (legacy) null else layout.modifier)) return refuseCode(c.ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_INVALID_FORMAT, "unsupported layout");
    if (layout.modifier == c.NATIVE_MOD_LINEAR and fits(width, height) and shortLinearPlane(layout, @intCast(width), @intCast(height)))
        return refuseCode(c.ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_OUT_OF_BOUNDS, "short linear plane");
    return null;
}

fn fits(width: i32, height: i32) bool {
    return width <= c.MAX_SIDE and height <= c.MAX_SIDE;
}

fn createImmediate(client: Client, resource: Resource, id: u32, width: i32, height: i32, format: u32, flags: u32) callconv(.c) void {
    const params = wl.owner(Params, resource).?;
    if (params.used) return post(resource, refuseCode(c.ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_ALREADY_USED, "params used"));
    params.used = true;
    if (refuseBuffer(params, c.wl_resource_get_version(resource) < 3, width, height, format)) |refusal| return post(resource, refusal);

    const layout = &params.layout;
    layout.width = width;
    layout.height = height;
    layout.format = format;
    const invert: u32 = c.ZWP_LINUX_BUFFER_PARAMS_V1_FLAGS_Y_INVERT;
    const imported: ?*c.struct_gpu_image = if (fits(width, height) and flags & ~invert == 0) c.gpu_import(params.formats.gpu, layout, false) else null;
    const image = imported orelse {
        dma_close(layout);
        if (id == 0) return c.zwp_linux_buffer_params_v1_send_failed(resource);
        return post(resource, refuseCode(c.ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_INVALID_WL_BUFFER, "GPU import failed"));
    };
    const buffer = alloc.create(Buffer) catch {
        c.gpu_drop(image);
        dma_close(layout);
        return c.wl_client_post_no_memory(client);
    };
    const solid = format == c.DRM_FORMAT_XRGB8888 or format == c.DRM_FORMAT_XBGR8888;
    buffer.* = .{
        .image = image,
        .layout = layout.*,
        .inverted = flags & invert != 0,
        .format = if (solid) c.PIXMAN_x8r8g8b8 else c.PIXMAN_a8r8g8b8,
    };
    // The buffer now owns the plane descriptors.
    layout.fd = @splat(-1);
    buffer.resource = wl.create_resource(client, id, &c.wl_buffer_interface, &buffer_requests, buffer, bufferGone);
    if (buffer.resource == null) return buffer.disposeIfUnused();
    if (id == 0) c.zwp_linux_buffer_params_v1_send_created(resource, buffer.resource);
}

fn create(client: Client, resource: Resource, width: i32, height: i32, format: u32, flags: u32) callconv(.c) void {
    createImmediate(client, resource, 0, width, height, format, flags);
}

const params_requests: c.struct_zwp_linux_buffer_params_v1_interface = .{
    .destroy = wl.destroy_request,
    .add = addPlane,
    .create = create,
    .create_immed = createImmediate,
};

pub fn createParams(client: Client, manager: Resource, id: u32) callconv(.c) void {
    const params = alloc.create(Params) catch return c.wl_client_post_no_memory(client);
    params.* = .{ .formats = wl.owner(Formats, manager).? };
    const resource = wl.create_version(client, id, @intCast(c.wl_resource_get_version(manager)), &c.zwp_linux_buffer_params_v1_interface, &params_requests, params, paramsGone);
    if (resource == null) alloc.destroy(params);
}
