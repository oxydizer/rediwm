// Linux DMA-BUF v4: keep the complete renderer table as a fallback, and
// suggest a proven primary-plane layout for an eligible fullscreen surface.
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

// Only the format/modifier pairs in the immutable renderer table may be
// referenced by a preferred tranche. At most as many layouts as DRM exposes
// in a bounded IN_FORMATS inventory are retained for this live head.
const ScanoutOffer = struct {
    identity: u64 = 0,
    device: c.dev_t = 0,
    count: usize = 0,
    indices: [256]u16 = @splat(0),

    fn equal(a: *const ScanoutOffer, b: *const ScanoutOffer) bool {
        // If a different head offers the same parameters no reallocation helps.
        if (a.count == 0 and b.count == 0) return true;
        return a.device == b.device and std.mem.eql(u16, a.indices[0..a.count], b.indices[0..b.count]);
    }
};

pub const Formats = struct {
    gpu: *c.struct_graphics,
    server: *Server,
    reads: c.struct_wl_list = .{},
    feedbacks: c.struct_wl_list = .{},
    scanout: [c.MAX_HEADS]ScanoutOffer = @splat(.{}),
    trace_feedback: bool = false,
    traced_feedbacks: u8 = 0,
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

fn sendTable(formats: *Formats, resource: Resource) void {
    // A complete immutable table once, before any indexed tranches.
    c.zwp_linux_dmabuf_feedback_v1_send_format_table(resource, formats.table, @intCast(formats.pairs.items.len * @sizeOf(Pair)));
}

fn sendParameters(formats: *Formats, resource: Resource, offer: *const ScanoutOffer) void {
    var device = arrayOf(std.mem.asBytes(&formats.device));
    c.zwp_linux_dmabuf_feedback_v1_send_main_device(resource, &device);
    if (offer.count != 0) {
        var target = arrayOf(std.mem.asBytes(&offer.device));
        var preferred = arrayOf(std.mem.sliceAsBytes(offer.indices[0..offer.count]));
        c.zwp_linux_dmabuf_feedback_v1_send_tranche_target_device(resource, &target);
        c.zwp_linux_dmabuf_feedback_v1_send_tranche_flags(resource, c.ZWP_LINUX_DMABUF_FEEDBACK_V1_TRANCHE_FLAGS_SCANOUT);
        c.zwp_linux_dmabuf_feedback_v1_send_tranche_formats(resource, &preferred);
        c.zwp_linux_dmabuf_feedback_v1_send_tranche_done(resource);
    }
    var indices = arrayOf(std.mem.sliceAsBytes(formats.indices.items));
    c.zwp_linux_dmabuf_feedback_v1_send_tranche_target_device(resource, &device);
    c.zwp_linux_dmabuf_feedback_v1_send_tranche_flags(resource, 0);
    c.zwp_linux_dmabuf_feedback_v1_send_tranche_formats(resource, &indices);
    c.zwp_linux_dmabuf_feedback_v1_send_tranche_done(resource);
    c.zwp_linux_dmabuf_feedback_v1_send_done(resource);
}

fn feedback(client: Client, manager: Resource, id: u32) callconv(.c) void {
    const formats = wl.owner(Formats, manager).?;
    const resource = wl.create_version(client, id, @intCast(c.wl_resource_get_version(manager)), &c.zwp_linux_dmabuf_feedback_v1_interface, &feedback_requests, null, null);
    if (resource == null) return;
    sendTable(formats, resource);
    sendParameters(formats, resource, &.{});
}

const SurfaceFeedback = struct {
    link: c.struct_wl_list = .{},
    destroyed: c.struct_wl_listener = .{ .notify = surfaceGone },
    surface: ?*c.struct_surface,
    resource: Resource = null,
    formats: *Formats,
    last: ScanoutOffer = .{},
    last_map_id: u64 = 0,

    fn desired(self: *const SurfaceFeedback) ScanoutOffer {
        const surface = self.surface orelse return .{};
        const server: *Server = surface.server;
        // This is an allocation preference, not an admission decision.
        // Never require current buffer geometry, opacity, format, or DMA
        // importability, or the client could never allocate a better buffer.
        if (server.locker != null or server.guard_view != null or server.capture_suspended or server.failed != 0 or
            c.gpu_formats(server.graphics) == null or
            surface.base == null or surface.map_id == 0 or surface.root != surface or surface.owner != null or
            !surface.fullscreen or surface.minimized or surface.tab_hidden or
            !@import("native_surface_role.zig").isWindow(surface) or !@import("native_workspace.zig").visible(surface)) return .{};
        // Initial promotion follows keyboard focus. Once advertised, keep
        // the same preference through temporarily lost focus (e.g. menus)
        // while this root remains structurally eligible. Real scanout still
        // requires every existing draw/opacity/geometry/capture/cursor guard.
        if (server.focused_window != surface.map_id and (self.last.count == 0 or self.last_map_id != surface.map_id)) return .{};
        const index = if (surface.fullscreen_head != null) blk: {
            for (server.heads[0..server.head_count], 0..) |*head, i| {
                if (head == surface.fullscreen_head) break :blk i;
            }
            return .{}; // output_remove_head clears explicit anchors before reuse
        } else surface.visual.primary;
        if (index >= server.head_count or index >= self.formats.scanout.len) return .{};
        const head = &server.heads[index];
        const offer = &self.formats.scanout[index];
        if (offer.identity == 0 or offer.identity != head.mode.identity) return .{};
        return offer.*;
    }

    fn refresh(self: *SurfaceFeedback, first: bool) void {
        if (self.surface == null) return;
        const wanted = self.desired();
        self.last_map_id = self.surface.?.map_id;
        if (!first and wanted.equal(&self.last)) return;
        if ((wanted.count != 0 or self.last.count != 0) and self.formats.trace_feedback and self.formats.traced_feedbacks < 128) {
            self.formats.traced_feedbacks += 1;
            const surface = self.surface.?;
            var layouts: [256 * 17]u8 = undefined;
            var length: usize = 0;
            for (wanted.indices[0..wanted.count]) |index| {
                const part = std.fmt.bufPrint(layouts[length..], " {x:0>16}", .{self.formats.pairs.items[index].modifier}) catch break;
                length += part.len;
            }
            const server: *Server = surface.server;
            const xwayland = server.xwayland != null and c.wl_resource_get_client(self.resource) == server.xwayland;
            std.debug.print("clint-scanout-feedback root={d} preferred={d} device={d} main_device={d} serial={d} wl_surface={d} feedback={d} xwayland={} modifiers=[{s}]\n", .{
                surface.map_id, wanted.count, wanted.device, self.formats.device, surface.xserial,
                if (surface.base != null) c.wl_resource_get_id(surface.base) else 0,
                c.wl_resource_get_id(self.resource), xwayland, layouts[0..length],
            });
        }
        self.last = wanted;
        sendParameters(self.formats, self.resource, &self.last);
    }
};

fn surfaceGone(listener: [*c]c.struct_wl_listener, _: ?*anyopaque) callconv(.c) void {
    const entry: *SurfaceFeedback = @fieldParentPtr("destroyed", @as(*c.struct_wl_listener, listener));
    // Wayland sends the destroy signal before freeing the surface. An
    // orphaned feedback object stays inert until its own destructor runs.
    c.wl_list_remove(&entry.destroyed.link);
    entry.surface = null;
}

fn feedbackGone(resource: Resource) callconv(.c) void {
    const entry = wl.owner(SurfaceFeedback, resource).?;
    if (entry.surface != null) c.wl_list_remove(&entry.destroyed.link);
    c.wl_list_remove(&entry.link);
    alloc.destroy(entry);
}

fn surfaceFeedback(client: Client, manager: Resource, id: u32, target: Resource) callconv(.c) void {
    const formats = wl.owner(Formats, manager).?;
    const surface = wl.owner(c.struct_surface, target) orelse return feedback(client, manager, id);
    const entry = alloc.create(SurfaceFeedback) catch return c.wl_client_post_no_memory(client);
    entry.* = .{ .surface = surface, .formats = formats };
    entry.resource = wl.create_version(client, id, @intCast(c.wl_resource_get_version(manager)), &c.zwp_linux_dmabuf_feedback_v1_interface, &feedback_requests, entry, feedbackGone);
    if (entry.resource == null) {
        alloc.destroy(entry);
        return;
    }
    c.wl_list_insert(&formats.feedbacks, &entry.link);
    c.wl_resource_add_destroy_listener(target, &entry.destroyed);
    sendTable(formats, entry.resource);
    entry.refresh(true);
}

// The KMS adapter supplies the exact XRGB8888 modifier set of the active
// primary plane once for this controller lifetime. Intersect against actual
// renderer table indices; implicit/invalid modifiers cannot enter this hint.
export fn dma_scanout_offer(server: *Server, head: c_uint, device: c.dev_t, modifiers: [*]const u64, count: usize) void {
    const formats = from(server.dma_feedback) orelse return;
    if (head >= formats.scanout.len) return;
    var offer: ScanoutOffer = .{};
    if (c.gpu_formats(server.graphics) != null and head < server.head_count and device != 0 and count <= offer.indices.len) {
        offer.identity = server.heads[head].mode.identity;
        offer.device = device;
        for (formats.pairs.items, 0..) |pair, i| {
            if (pair.format != c.DRM_FORMAT_XRGB8888 or pair.modifier == c.NATIVE_MOD_INVALID or
                std.mem.indexOfScalar(u64, modifiers[0..count], pair.modifier) == null) continue;
            if (offer.count == offer.indices.len) {
                offer = .{};
                break;
            }
            offer.indices[offer.count] = @intCast(i);
            offer.count += 1;
        }
    }
    formats.scanout[head] = offer;
    refreshFeedbacks(formats);
}

export fn dma_scanout_remove(server: *Server, head: c_uint) void {
    const formats = from(server.dma_feedback) orelse return;
    if (head >= formats.scanout.len) return;
    formats.scanout[head] = .{};
    refreshFeedbacks(formats);
}

export fn dma_scanout_clear(server: *Server) void {
    const formats = from(server.dma_feedback) orelse return;
    formats.scanout = @splat(.{});
    refreshFeedbacks(formats);
}

// Called after the native KMS scene publication. All selection uses current
// surface and output authority; retained objects never hold a head pointer.
export fn dma_scanout_refresh(server: *Server) void {
    const formats = from(server.dma_feedback) orelse return;
    if (c.gpu_formats(server.graphics) == null) formats.scanout = @splat(.{});
    refreshFeedbacks(formats);
}

fn refreshFeedbacks(formats: *Formats) void {
    var entries = wl.Iterator(SurfaceFeedback, "link").init(&formats.feedbacks);
    while (entries.next()) |entry| entry.refresh(false);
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
    if (formats.server.dma_feedback == handle) formats.server.dma_feedback = null;
    // The caller has drained the device before destroying its context.
    var pending = wl.Iterator(PendingReads, "link").init(&formats.reads);
    while (pending.next()) |reads| reads.retire(0);
    // Normal shutdown destroys clients first; this also covers partial init.
    var feedbacks = wl.Iterator(SurfaceFeedback, "link").init(&formats.feedbacks);
    while (feedbacks.next()) |entry| c.wl_resource_destroy(entry.resource);
    if (formats.timelines) |timelines| timeline.finish(timelines);
    if (formats.table >= 0) _ = std.c.close(formats.table);
    formats.pairs.deinit(alloc);
    formats.indices.deinit(alloc);
    alloc.destroy(formats);
}

export fn dma_start(server: *Server, gpu: *c.struct_graphics) ?*c.struct_dma_formats {
    const formats = alloc.create(Formats) catch return null;
    formats.* = .{ .gpu = gpu, .server = server };
    c.wl_list_init(&formats.reads);
    c.wl_list_init(&formats.feedbacks);
    if (std.c.getenv("REDIWM_NATIVE_SCANOUT_TRACE")) |trace|
        formats.trace_feedback = std.mem.eql(u8, std.mem.span(trace), "1");
    if (formats.init(server)) {
        const handle: *c.struct_dma_formats = @ptrCast(formats);
        server.dma_feedback = handle;
        return handle;
    }
    dma_finish(@ptrCast(formats));
    return null;
}
