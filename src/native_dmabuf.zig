// Linux DMA-BUF v4. Advertise the rendering device and only 2D-sampleable
// RGB layouts. The native path does not claim direct scanout.
const std = @import("std");
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const timeline = @import("native_timeline.zig");
const buffers = @import("native_dmabuf_buffer.zig");
const dmabuf_sync = @import("platform").dmabuf_sync;
const alloc = std.heap.c_allocator;
const Client = wl.Client;
const Resource = wl.Resource;
const Server = c.struct_server;

/// One entry of the linux-dmabuf format table.
const Pair = extern struct { format: u32, padding: u32 = 0, modifier: u64 };
comptime {
    std.debug.assert(@sizeOf(Pair) == 16);
}

pub const Formats = struct {
    gpu: *c.struct_graphics,
    reads: c.struct_wl_list = .{},
    timelines: ?*timeline.Manager = null,
    device: c.dev_t = 0,
    node: ?[*:0]const u8 = null,
    pairs: std.ArrayList(Pair) = .empty,
    indices: std.ArrayList(u16) = .empty,
    table: c_int = -1,

    // Before version 3 the client cannot name a modifier.
    pub fn supports(self: *const Formats, format: u32, modifier: ?u64) bool {
        for (self.pairs.items) |pair| {
            if (pair.format == format and (modifier == null or pair.modifier == modifier.?)) return true;
        }
        return false;
    }

    fn init(self: *Formats, server: *Server) bool {
        const path: [*:0]const u8 = c.gpu_enumerate(self.gpu, @ptrCast(self)) orelse return false;
        var info: c.struct_stat = undefined;
        if (c.stat(path, &info) != 0 or info.st_mode & c.S_IFMT != c.S_IFCHR) return false;
        self.device = info.st_rdev;
        self.node = path;
        if (self.pairs.items.len == 0) return false;
        self.table = shareTable(std.mem.sliceAsBytes(self.pairs.items)) orelse return false;
        if (c.wl_global_create(server.display, &c.zwp_linux_dmabuf_v1_interface, 4, self, bind) == null) return false;
        self.timelines = timeline.start(server, path);
        std.debug.print("native DMA-BUF: {s}, {d} RGB layouts\n", .{ path, self.pairs.items.len });
        return true;
    }
};

// Only the read-only description crosses the Wayland connection.
fn shareTable(bytes: []const u8) ?c_int {
    var name = ".native-formats-XXXXXX".*;
    const fd = c.mkstemp(&name);
    if (fd < 0) return null;
    const table = if (std.c.write(fd, bytes.ptr, bytes.len) == bytes.len) std.c.open(&name, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }) else -1;
    _ = std.c.close(fd);
    if (std.c.unlink(&name) == 0 and table >= 0) return table;
    if (table >= 0) _ = std.c.close(table);
    return null;
}

// Narrow initial recording contract: a single-plane linear XRGB target.
export fn dma_capture_device(graphics: ?*c.struct_graphics, device: *c.dev_t) bool {
    const formats = from(c.gpu_formats(graphics)) orelse return false;
    if (!formats.supports(c.DRM_FORMAT_XRGB8888, c.NATIVE_MOD_LINEAR)) return false;
    device.* = formats.device;
    return true;
}

fn arrayOf(bytes: []const u8) c.struct_wl_array {
    return .{ .data = @ptrCast(@constCast(bytes.ptr)), .size = bytes.len };
}

const feedback_requests: c.struct_zwp_linux_dmabuf_feedback_v1_interface = .{ .destroy = wl.destroy_request };

fn feedback(client: Client, manager: Resource, id: u32) callconv(.c) void {
    const formats = wl.owner(Formats, manager).?;
    const resource = wl.create_version(client, id, @intCast(c.wl_resource_get_version(manager)), &c.zwp_linux_dmabuf_feedback_v1_interface, &feedback_requests, null, null);
    if (resource == null) return;
    var device = arrayOf(std.mem.asBytes(&formats.device));
    var indices = arrayOf(std.mem.sliceAsBytes(formats.indices.items));
    c.zwp_linux_dmabuf_feedback_v1_send_format_table(resource, formats.table, @intCast(formats.pairs.items.len * @sizeOf(Pair)));
    c.zwp_linux_dmabuf_feedback_v1_send_main_device(resource, &device);
    c.zwp_linux_dmabuf_feedback_v1_send_tranche_target_device(resource, &device);
    c.zwp_linux_dmabuf_feedback_v1_send_tranche_flags(resource, 0);
    c.zwp_linux_dmabuf_feedback_v1_send_tranche_formats(resource, &indices);
    c.zwp_linux_dmabuf_feedback_v1_send_tranche_done(resource);
    c.zwp_linux_dmabuf_feedback_v1_send_done(resource);
}

// One render device, with the same sampling capabilities for every surface.
fn surfaceFeedback(client: Client, manager: Resource, id: u32, _: Resource) callconv(.c) void {
    feedback(client, manager, id);
}

const manager_requests: c.struct_zwp_linux_dmabuf_v1_interface = .{
    .destroy = wl.destroy_request,
    .create_params = buffers.createParams,
    .get_default_feedback = feedback,
    .get_surface_feedback = surfaceFeedback,
};

fn bind(client: Client, data: ?*anyopaque, version: u32, id: u32) callconv(.c) void {
    const formats: *Formats = @ptrCast(@alignCast(data.?));
    const manager = wl.create_version(client, id, version, &c.zwp_linux_dmabuf_v1_interface, &manager_requests, formats, null);
    if (manager == null or version >= 4) return;
    var previous: u32 = 0;
    for (formats.pairs.items) |pair| {
        if (version >= 3) {
            c.zwp_linux_dmabuf_v1_send_modifier(manager, pair.format, @intCast(pair.modifier >> 32), @truncate(pair.modifier));
        } else if (pair.format != previous) c.zwp_linux_dmabuf_v1_send_format(manager, pair.format);
        previous = pair.format;
    }
}

fn from(handle: ?*c.struct_dma_formats) ?*Formats {
    return @ptrCast(@alignCast(handle));
}

export fn dma_node(handle: ?*c.struct_dma_formats) ?[*:0]const u8 {
    const formats = from(handle) orelse return null;
    return formats.node;
}

export fn dma_offer(handle: *c.struct_dma_formats, format: u32, modifier: u64) bool {
    const formats = from(handle).?;
    if (formats.supports(format, modifier)) return true;
    const index = std.math.cast(u16, formats.pairs.items.len) orelse return false;
    formats.pairs.append(alloc, .{ .format = format, .modifier = modifier }) catch return false;
    formats.indices.append(alloc, index) catch return false;
    return true;
}

// Keep imported images and their client release points alive until
// sampling finishes. The parent or display waits on the target's write
// fence. A driver without sync-file support uses a synchronous finish.
const PendingReads = struct {
    server: *Server,
    link: c.struct_wl_list = .{},
    source: *c.struct_wl_event_source,
    fence: c_int,
    images: []*c.pixman_image_t,
    /// The output's frame waits for this fence.
    publishes: bool,

    fn retire(self: *PendingReads, mask: u32) void {
        _ = c.wl_event_source_remove(self.source);
        c.wl_list_remove(&self.link);
        _ = std.c.close(self.fence);
        const server = self.server;
        if (self.publishes and server.gpu_ready != null and server.publish != null and server.failed == 0) {
            server.gpu_pending = false;
            if (mask & c.WL_EVENT_READABLE != 0) {
                server.gpu_ready.?(server);
            } else {
                server.failed = 1;
                c.wl_display_terminate(server.display);
            }
        }
        for (self.images) |image| _ = c.pixman_image_unref(image);
        alloc.free(self.images);
        alloc.destroy(self);
    }
};

fn retireReads(_: c_int, mask: u32, data: ?*anyopaque) callconv(.c) c_int {
    const reads: *PendingReads = @ptrCast(@alignCast(data.?));
    reads.retire(mask);
    return 0;
}

fn holdDrawReads(server: *Server, formats: *Formats, fence: c_int) !void {
    const count = server.draws.size / @sizeOf(c.struct_scene_draw);
    const draws = if (count == 0) &.{} else @as([*]const c.struct_scene_draw, @ptrCast(@alignCast(server.draws.data)))[0..count];
    var images: std.ArrayList(*c.pixman_image_t) = try .initCapacity(alloc, count);
    errdefer images.deinit(alloc);
    for (draws) |draw| {
        const image = draw.view.*.buffer.*.image;
        const texture: *const c.struct_texture = @ptrCast(@alignCast(c.pixman_image_get_destroy_data(image) orelse continue));
        if (texture.buffer != null) images.appendAssumeCapacity(image.?);
    }
    const held = try images.toOwnedSlice(alloc);
    errdefer alloc.free(held);
    try holdReads(server, formats, fence, held, true);
}

// Takes ownership of the slice on success; references are acquired before
// returning to the event loop, and released only by the fence callback.
fn holdReads(server: *Server, formats: *Formats, fence: c_int, held: []*c.pixman_image_t, publishes: bool) !void {
    const reads = try alloc.create(PendingReads);
    errdefer alloc.destroy(reads);
    const source = c.wl_event_loop_add_fd(c.wl_display_get_event_loop(server.display), fence, c.WL_EVENT_READABLE, retireReads, reads) orelse return error.NoEventSource;
    reads.* = .{ .server = server, .source = source, .fence = fence, .images = held, .publishes = publishes };
    for (held) |image| _ = c.pixman_image_ref(image);
    if (publishes and server.gpu_ready != null) server.gpu_pending = true;
    c.wl_list_insert(&formats.reads, &reads.link);
}

// Takes ownership of the fence, on failure too.
export fn dma_publish(server: *Server, target: c_int, fence: c_int) bool {
    if (fence < 0) return false;
    const formats = from(c.gpu_formats(server.graphics));
    if (formats != null and dmabuf_sync.importFence(target, fence, true)) {
        if (holdDrawReads(server, formats.?, fence)) return true else |_| {}
    }
    _ = std.c.close(fence);
    return false;
}

// GLES passes may sample views absent from server.draws (lifted-window
// and reconstructed-background passes). Keep the actual pass inputs alive,
// not a second enumeration of the published scene.
export fn dma_publish_sampled(server: *Server, target: c_int, fence: c_int, sampled: [*]const *c.pixman_image_t, count: usize) bool {
    if (fence < 0) return false;
    const formats = from(c.gpu_formats(server.graphics));
    if (formats != null and dmabuf_sync.importFence(target, fence, true)) {
        if (alloc.dupe(*c.pixman_image_t, sampled[0..count])) |held| {
            if (holdReads(server, formats.?, fence, held, true)) return true else |_| alloc.free(held);
        } else |_| {}
    }
    _ = std.c.close(fence);
    return false;
}

export fn dma_hold_sampled(server: *Server, fence: c_int, sampled: [*]const *c.pixman_image_t, count: usize) bool {
    if (fence < 0) return false;
    if (from(c.gpu_formats(server.graphics))) |formats| {
        if (alloc.dupe(*c.pixman_image_t, sampled[0..count])) |held| {
            if (holdReads(server, formats, fence, held, false)) return true else |_| alloc.free(held);
        } else |_| {}
    }
    _ = std.c.close(fence);
    return false;
}

export fn dma_finish(handle: ?*c.struct_dma_formats) void {
    const formats = from(handle) orelse return;
    // The caller has drained the device before destroying its context.
    var pending = wl.Iterator(PendingReads, "link").init(&formats.reads);
    while (pending.next()) |reads| reads.retire(0);
    if (formats.timelines) |timelines| timeline.finish(timelines);
    if (formats.table >= 0) _ = std.c.close(formats.table);
    formats.pairs.deinit(alloc);
    formats.indices.deinit(alloc);
    alloc.destroy(formats);
}

export fn dma_start(server: *Server, gpu: *c.struct_graphics) ?*c.struct_dma_formats {
    const formats = alloc.create(Formats) catch return null;
    formats.* = .{ .gpu = gpu };
    c.wl_list_init(&formats.reads);
    if (formats.init(server)) return @ptrCast(formats);
    dma_finish(@ptrCast(formats));
    return null;
}
