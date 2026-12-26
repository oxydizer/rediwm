// FIFO and presentation-clock constraints belong to a commit. Destroying
// the protocol object only releases the slot for a replacement object.
const std = @import("std");
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const Client = wl.Client;
const Resource = wl.Resource;
const Surface = c.struct_surface;
const Server = c.struct_server;
const second = std.time.ns_per_s;
const ms = std.time.ns_per_ms;

fn fifoOwner(resource: Resource) ?*Surface {
    const surface = wl.owner(Surface, resource);
    if (surface == null) c.wl_resource_post_error(resource, c.WP_FIFO_V1_ERROR_SURFACE_DESTROYED, "surface destroyed");
    return surface;
}

fn setBarrier(_: Client, resource: Resource) callconv(.c) void {
    if (fifoOwner(resource)) |surface| surface.pending_pacing.set = true;
}
fn waitBarrier(_: Client, resource: Resource) callconv(.c) void {
    if (fifoOwner(resource)) |surface| surface.pending_pacing.wait = true;
}
fn fifoGone(resource: Resource) callconv(.c) void {
    if (wl.owner(Surface, resource)) |surface| surface.fifo = null;
}

const fifo: c.struct_wp_fifo_v1_interface = .{
    .destroy = wl.destroy_request,
    .set_barrier = setBarrier,
    .wait_barrier = waitBarrier,
};
fn getFifo(client: Client, manager: Resource, id: u32, base: Resource) callconv(.c) void {
    const surface = wl.owner(Surface, base).?;
    if (surface.fifo != null)
        return c.wl_resource_post_error(manager, c.WP_FIFO_MANAGER_V1_ERROR_ALREADY_EXISTS, "duplicate FIFO");
    surface.fifo = wl.create_resource(client, id, &c.wp_fifo_v1_interface, &fifo, surface, fifoGone);
}

const fifo_manager: c.struct_wp_fifo_manager_v1_interface = .{ .destroy = wl.destroy_request, .get_fifo = getFifo };
fn bindFifo(client: Client, data: ?*anyopaque, _: u32, id: u32) callconv(.c) void {
    _ = wl.create_resource(client, id, &c.wp_fifo_manager_v1_interface, &fifo_manager, data, null);
}

fn timestamp(_: Client, resource: Resource, high: u32, low: u32, ns: u32) callconv(.c) void {
    const surface = wl.owner(Surface, resource) orelse
        return c.wl_resource_post_error(resource, c.WP_COMMIT_TIMER_V1_ERROR_SURFACE_DESTROYED, "surface destroyed");
    if (ns >= second)
        return c.wl_resource_post_error(resource, c.WP_COMMIT_TIMER_V1_ERROR_INVALID_TIMESTAMP, "nanoseconds out of range");
    if (surface.pending_pacing.timed)
        return c.wl_resource_post_error(resource, c.WP_COMMIT_TIMER_V1_ERROR_TIMESTAMP_EXISTS, "timestamp already set");
    const seconds = @as(u64, high) << 32 | low;
    surface.pending_pacing.timed = true;
    surface.pending_pacing.target = seconds *| second +| ns;
}

fn timerGone(resource: Resource) callconv(.c) void {
    if (wl.owner(Surface, resource)) |surface| surface.commit_timer = null;
}

const timer: c.struct_wp_commit_timer_v1_interface = .{ .destroy = wl.destroy_request, .set_timestamp = timestamp };
fn getTimer(client: Client, manager: Resource, id: u32, base: Resource) callconv(.c) void {
    const surface = wl.owner(Surface, base).?;
    if (surface.commit_timer != null)
        return c.wl_resource_post_error(manager, c.WP_COMMIT_TIMING_MANAGER_V1_ERROR_COMMIT_TIMER_EXISTS, "duplicate timer");
    surface.commit_timer = wl.create_resource(client, id, &c.wp_commit_timer_v1_interface, &timer, surface, timerGone);
}

const timing_manager: c.struct_wp_commit_timing_manager_v1_interface = .{ .destroy = wl.destroy_request, .get_timer = getTimer };
fn bindTiming(client: Client, data: ?*anyopaque, _: u32, id: u32) callconv(.c) void {
    _ = wl.create_resource(client, id, &c.wp_commit_timing_manager_v1_interface, &timing_manager, data, null);
}

fn wake(data: ?*anyopaque) callconv(.c) c_int {
    const server: *Server = @ptrCast(@alignCast(data.?));
    server.pacing_deadline = 0;
    c.tree_resume(server);
    return 0;
}

pub export fn pacing_init(server: *Server) bool {
    server.pacing_timer = c.wl_event_loop_add_timer(c.wl_display_get_event_loop(server.display), wake, server);
    return server.pacing_timer != null and
        c.wl_global_create(server.display, &c.wp_fifo_manager_v1_interface, 1, server, bindFifo) != null and
        (server.presentation_clock != c.CLOCK_MONOTONIC or
            c.wl_global_create(server.display, &c.wp_commit_timing_manager_v1_interface, 1, server, bindTiming) != null);
}

pub export fn pacing_schedule(server: *Server, deadline: u64) void {
    if (server.pacing_timer == null or deadline == server.pacing_deadline) return;
    const now = c.frame_time_ns();
    const delay = if (deadline > now) (deadline - now - 1) / ms + 1 else 1;
    const timeout: c_int = if (deadline == 0) 0 else @intCast(@min(delay, std.math.maxInt(c_int)));
    if (c.wl_event_source_timer_update(server.pacing_timer, timeout) != 0) {
        server.failed = 1;
        c.wl_display_terminate(server.display);
    }
    server.pacing_deadline = deadline;
}

pub export fn pacing_arm(surface: *Surface) void {
    surface.server.*.barrier_serial +%= 1;
    surface.barrier = surface.server.*.barrier_serial;
    surface.armed_ns = c.frame_time_ns();
}

fn barrierDelay(surface: *Surface) u64 {
    const server: *Server = surface.server;
    if (surface.visual.visible_outputs == 0 or server.head_count == 0) return 50 * ms;
    const rate = server.heads[c.pacing_head(&surface.visual)].mode.refresh_mhz;
    const period: u64 = if (rate > 0) second * 1000 / @as(u64, @intCast(rate)) else second / 60;
    // Snapshots have no hardware latch. Allow a real backend two refreshes.
    return if (server.backend != null) 2 * period else period;
}

pub export fn pacing_target(update: *c.struct_update, now: u64) u64 {
    const target = update.pacing.target;
    if (!update.pacing.wait) return target;
    const surface: *Surface = update.owner;
    if (surface.barrier == 0) return target;
    const late = surface.armed_ns +% barrierDelay(surface);
    if (late > now) return @max(late, target);
    surface.barrier = 0;
    return target;
}

const Barriers = struct {
    head: u32,
    sentinel: *c.struct_wl_list,
    cursor: [*c]c.struct_wl_list,

    fn init(server: *Server, head: u32) Barriers {
        return .{ .head = head, .sentinel = &server.surfaces, .cursor = server.surfaces.next };
    }

    fn next(self: *Barriers) ?*Surface {
        while (self.cursor != self.sentinel) {
            const link: *c.struct_wl_list = self.cursor;
            self.cursor = link.next;
            const surface: *Surface = @fieldParentPtr("link", link);
            if (surface.barrier != 0 and surface.visual.visible_outputs != 0 and
                c.pacing_head(&surface.visual) == self.head) return surface;
        }
        return null;
    }
};

pub export fn pacing_ticket(server: *Server, head: u32) u64 {
    var barriers = Barriers.init(server, head);
    return if (barriers.next() != null) server.barrier_serial else 0;
}

pub export fn pacing_latched(server: *Server, head: u32, serial: u64) void {
    if (serial == 0) return;
    var barriers = Barriers.init(server, head);
    while (barriers.next()) |surface| {
        if (surface.barrier > serial) continue;
        surface.barrier = 0;
        // Resume outside the DRM or parent feedback callback.
        if (server.pacing_deadline != 0) pacing_schedule(server, 1);
    }
}
