// A timeline point belongs to an attachment, not the wl_buffer. The client
// can destroy its timeline proxies immediately after setting the points.
const std = @import("std");
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const alloc = std.heap.c_allocator;
const Client = wl.Client;
const Resource = wl.Resource;
const Surface = c.struct_surface;
const Server = c.struct_server;

extern fn native_wake_fd() c_int;

pub const Manager = struct { fd: c_int };

const Timeline = struct {
    fd: c_int,
    handle: u32 = 0,
    references: usize = 1,

    fn unref(self: *Timeline) void {
        self.references -= 1;
        if (self.references != 0) return;
        _ = c.drmSyncobjDestroy(self.fd, self.handle);
        alloc.destroy(self);
    }
};

const Point = struct {
    timeline: ?*Timeline = null,
    value: u64 = 0,

    fn clear(self: *Point) void {
        if (self.timeline) |timeline| timeline.unref();
        self.timeline = null;
    }
};

const SyncSurface = struct {
    surface: ?*Surface = null,
    destroyed: c.struct_wl_listener = .{},
    resource: Resource = null,
    acquire: Point = .{},
    release: Point = .{},

    fn detach(self: *SyncSurface) void {
        const surface = self.surface orelse return;
        surface.sync = null;
        self.surface = null;
        c.wl_list_remove(&self.destroyed.link);
        self.acquire.clear();
        self.release.clear();
    }
};

pub const Wait = struct {
    server: *Server,
    acquire: Point = .{},
    release: Point = .{},
    wake: c_int,
    source: ?*c.struct_wl_event_source = null,

    fn cancel(self: *Wait) void {
        if (self.source) |source| _ = c.wl_event_source_remove(source);
        if (self.wake >= 0) _ = std.c.close(self.wake);
        self.source = null;
        self.wake = -1;
        self.acquire.clear();
    }

    // Every read of the attachment has completed.
    pub fn finish(self: *Wait) void {
        self.cancel();
        const timeline = self.release.timeline.?;
        if (c.drmSyncobjTimelineSignal(timeline.fd, &timeline.handle, &self.release.value, 1) != 0) {
            std.debug.print("native DRM release point failed\n", .{});
            fail(self.server);
        }
        timeline.unref();
        alloc.destroy(self);
    }
};

fn fail(server: *Server) void {
    server.failed = 1;
    c.wl_display_terminate(server.display);
}

fn timelineGone(resource: Resource) callconv(.c) void {
    wl.owner(Timeline, resource).?.unref();
}

const timeline_requests: c.struct_wp_linux_drm_syncobj_timeline_v1_interface = .{ .destroy = wl.destroy_request };

fn importTimeline(client: Client, resource: Resource, id: u32, fd: i32) callconv(.c) void {
    defer _ = std.c.close(fd);
    const manager = wl.owner(Manager, resource).?;
    const timeline = alloc.create(Timeline) catch return c.wl_client_post_no_memory(client);
    timeline.* = .{ .fd = manager.fd };
    if (c.drmSyncobjFDToHandle(manager.fd, fd, &timeline.handle) != 0) {
        alloc.destroy(timeline);
        return c.wl_resource_post_error(resource, c.WP_LINUX_DRM_SYNCOBJ_MANAGER_V1_ERROR_INVALID_TIMELINE, "cannot import timeline");
    }
    if (wl.create_resource(client, id, &c.wp_linux_drm_syncobj_timeline_v1_interface, &timeline_requests, timeline, timelineGone) == null) timeline.unref();
}

fn setPoint(resource: Resource, proxy: Resource, high: u32, low: u32, comptime which: []const u8) void {
    const sync = wl.owner(SyncSurface, resource).?;
    if (sync.surface == null)
        return c.wl_resource_post_error(resource, c.WP_LINUX_DRM_SYNCOBJ_SURFACE_V1_ERROR_NO_SURFACE, "surface destroyed");
    const timeline = wl.owner(Timeline, proxy).?;
    timeline.references += 1;
    const point = &@field(sync, which);
    point.clear();
    point.* = .{ .timeline = timeline, .value = @as(u64, high) << 32 | low };
}

fn setAcquire(_: Client, resource: Resource, proxy: Resource, high: u32, low: u32) callconv(.c) void {
    setPoint(resource, proxy, high, low, "acquire");
}

fn setRelease(_: Client, resource: Resource, proxy: Resource, high: u32, low: u32) callconv(.c) void {
    setPoint(resource, proxy, high, low, "release");
}

fn surfaceGone(listener: [*c]c.struct_wl_listener, _: ?*anyopaque) callconv(.c) void {
    const destroyed: *c.struct_wl_listener = listener;
    const sync: *SyncSurface = @fieldParentPtr("destroyed", destroyed);
    sync.detach();
}

fn syncGone(resource: Resource) callconv(.c) void {
    const sync = wl.owner(SyncSurface, resource).?;
    sync.detach();
    alloc.destroy(sync);
}

const surface_requests: c.struct_wp_linux_drm_syncobj_surface_v1_interface = .{
    .destroy = wl.destroy_request,
    .set_acquire_point = setAcquire,
    .set_release_point = setRelease,
};

fn getSurface(client: Client, manager: Resource, id: u32, base: Resource) callconv(.c) void {
    const surface = wl.owner(Surface, base).?;
    if (surface.sync != null)
        return c.wl_resource_post_error(manager, c.WP_LINUX_DRM_SYNCOBJ_MANAGER_V1_ERROR_SURFACE_EXISTS, "surface already has explicit synchronization");
    const sync = alloc.create(SyncSurface) catch return c.wl_client_post_no_memory(client);
    sync.* = .{};
    sync.resource = wl.create_resource(client, id, &c.wp_linux_drm_syncobj_surface_v1_interface, &surface_requests, sync, syncGone);
    if (sync.resource == null) return alloc.destroy(sync);
    sync.surface = surface;
    surface.sync = @ptrCast(sync);
    sync.destroyed.notify = surfaceGone;
    c.wl_resource_add_destroy_listener(base, &sync.destroyed);
}

const manager_requests: c.struct_wp_linux_drm_syncobj_manager_v1_interface = .{
    .destroy = wl.destroy_request,
    .get_surface = getSurface,
    .import_timeline = importTimeline,
};

fn bind(client: Client, data: ?*anyopaque, _: u32, id: u32) callconv(.c) void {
    _ = wl.create_resource(client, id, &c.wp_linux_drm_syncobj_manager_v1_interface, &manager_requests, data, null);
}

fn syncOf(surface: *const Surface) ?*SyncSurface {
    return @ptrCast(@alignCast(surface.sync));
}

export fn timeline_validate(surface: *Surface) bool {
    const sync = syncOf(surface) orelse return true;
    const acquire = sync.acquire;
    const release = sync.release;
    const code, const message: [*:0]const u8 = if (surface.pending == null) missing: {
        if (acquire.timeline == null and release.timeline == null) return true;
        break :missing .{ c.WP_LINUX_DRM_SYNCOBJ_SURFACE_V1_ERROR_NO_BUFFER, "missing buffer" };
    } else if (!c.dma_resource(surface.pending))
        .{ c.WP_LINUX_DRM_SYNCOBJ_SURFACE_V1_ERROR_UNSUPPORTED_BUFFER, "expected DMA-BUF" }
    else if (acquire.timeline == null)
        .{ c.WP_LINUX_DRM_SYNCOBJ_SURFACE_V1_ERROR_NO_ACQUIRE_POINT, "missing acquire" }
    else if (release.timeline == null)
        .{ c.WP_LINUX_DRM_SYNCOBJ_SURFACE_V1_ERROR_NO_RELEASE_POINT, "missing release" }
    else if (acquire.timeline == release.timeline and acquire.value >= release.value)
        .{ c.WP_LINUX_DRM_SYNCOBJ_SURFACE_V1_ERROR_CONFLICTING_POINTS, "unordered points" }
    else
        return true;
    c.wl_resource_post_error(sync.resource, @intCast(code), message);
    return false;
}

fn acquired(_: c_int, mask: u32, data: ?*anyopaque) callconv(.c) c_int {
    const wait: *Wait = @ptrCast(@alignCast(data.?));
    const server = wait.server;
    if (mask & c.WL_EVENT_READABLE == 0) {
        fail(server);
        return 0;
    }
    wait.cancel();
    c.tree_resume(server);
    return 0;
}

fn sampleReady(image: ?*c.pixman_image_t) callconv(.c) bool {
    const texture: *c.struct_texture = @ptrCast(@alignCast(c.pixman_image_get_destroy_data(image) orelse return true));
    const wait: *Wait = @ptrCast(@alignCast(texture.wait orelse return true));
    return wait.source == null;
}

// Moves the pending points into a wait. Null means implicit synchronization.
pub fn attach(surface: *Surface) error{CannotWait}!?*Wait {
    const sync = syncOf(surface) orelse return null;
    const wait = alloc.create(Wait) catch return error.CannotWait;
    wait.* = .{ .server = surface.server, .wake = native_wake_fd() };
    const timeline = sync.acquire.timeline.?;
    if (wait.wake >= 0 and c.drmSyncobjEventfd(timeline.fd, timeline.handle, sync.acquire.value, wait.wake, 0) == 0)
        wait.source = c.wl_event_loop_add_fd(c.wl_display_get_event_loop(wait.server.display), wait.wake, c.WL_EVENT_READABLE, acquired, wait);
    if (wait.source == null) {
        wait.cancel();
        alloc.destroy(wait);
        return error.CannotWait;
    }
    wait.acquire = sync.acquire;
    wait.release = sync.release;
    sync.acquire = .{};
    sync.release = .{};
    return wait;
}

pub fn finish(manager: *Manager) void {
    _ = std.c.close(manager.fd);
    alloc.destroy(manager);
}

// Waiting on a point needs the eventfd ioctl, which older kernels lack.
fn canWait(fd: c_int) bool {
    var cap: u64 = 0;
    var handle: u32 = undefined;
    if (c.drmGetCap(fd, c.DRM_CAP_SYNCOBJ_TIMELINE, &cap) != 0 or cap == 0 or c.drmSyncobjCreate(fd, 0, &handle) != 0) return false;
    defer _ = c.drmSyncobjDestroy(fd, handle);
    const wake = native_wake_fd();
    if (wake < 0) return false;
    defer _ = std.c.close(wake);
    var probe: u64 = 1;
    return c.drmSyncobjEventfd(fd, handle, probe, wake, 0) == 0 and c.drmSyncobjTimelineSignal(fd, &handle, &probe, 1) == 0;
}

pub fn start(server: *Server, node: [*:0]const u8) ?*Manager {
    const fd = std.c.open(node, .{ .ACCMODE = .RDWR, .CLOEXEC = true });
    if (fd < 0) return null;
    const manager = (if (canWait(fd)) alloc.create(Manager) catch null else null) orelse {
        _ = std.c.close(fd);
        return null;
    };
    manager.* = .{ .fd = fd };
    if (c.wl_global_create(server.display, &c.wp_linux_drm_syncobj_manager_v1_interface, 1, manager, bind) == null) {
        finish(manager);
        return null;
    }
    server.sample_ready = sampleReady;
    return manager;
}
