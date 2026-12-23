// An update can be sampled by several submissions. Its feedback outlives
// the manager and client buffer, and resolves exactly once.
const std = @import("std");
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const alloc = std.heap.c_allocator;
const List = c.struct_wl_list;
const Resource = wl.Resource;
const Server = c.struct_server;

const Feedback = struct {
    resource: Resource,
    surface_destroy: c.struct_wl_listener = .{ .notify = surfaceDestroyed },
    samples: List = .{},

    fn discard(self: *Feedback) void {
        c.wp_presentation_feedback_send_discarded(self.resource);
        c.wl_resource_destroy(self.resource);
    }

    fn discardIfUnused(self: *Feedback) void {
        if (c.wl_list_empty(&self.samples) != 0) self.discard();
    }
};

const Sample = struct {
    submission: List = .{},
    update: List = .{},
    feedback: *Feedback,
    head: u32,

    fn drop(self: *Sample) void {
        c.wl_list_remove(&self.submission);
        c.wl_list_remove(&self.update);
        alloc.destroy(self);
    }
};

fn first(list: *List, comptime field: []const u8) ?*Sample {
    if (list.next == list) return null;
    const link: *List = list.next;
    return @fieldParentPtr(field, link);
}

fn gone(resource: Resource) callconv(.c) void {
    const feedback = wl.owner(Feedback, resource).?;
    while (first(&feedback.samples, "update")) |sample| sample.drop();
    c.wl_list_remove(&feedback.surface_destroy.link);
    c.wl_list_remove(c.wl_resource_get_link(resource));
    alloc.destroy(feedback);
}

fn surfaceDestroyed(listener: [*c]c.struct_wl_listener, _: ?*anyopaque) callconv(.c) void {
    const notification: *c.struct_wl_listener = listener;
    const feedback: *Feedback = @fieldParentPtr("surface_destroy", notification);
    feedback.discard();
}

fn request(client: wl.Client, manager: Resource, base: Resource, id: u32) callconv(.c) void {
    const surface = wl.owner(c.struct_surface, base).?;
    const feedback = alloc.create(Feedback) catch return c.wl_client_post_no_memory(client);
    const version: u32 = @intCast(c.wl_resource_get_version(manager));
    const resource = wl.create_version(client, id, version, &c.wp_presentation_feedback_interface, null, feedback, gone);
    if (resource == null) return alloc.destroy(feedback);
    feedback.* = .{ .resource = resource };
    c.wl_list_init(&feedback.samples);
    c.wl_resource_add_destroy_listener(base, &feedback.surface_destroy);
    c.wl_list_insert(surface.pending_feedback.prev, c.wl_resource_get_link(resource));
}

const requests: c.struct_wp_presentation_interface = .{ .destroy = wl.destroy_request, .feedback = request };
fn bind(client: wl.Client, data: ?*anyopaque, version: u32, id: u32) callconv(.c) void {
    const server: *Server = @ptrCast(@alignCast(data.?));
    const manager = wl.create_version(client, id, version, &c.wp_presentation_interface, &requests, server, null);
    if (manager != null) c.wp_presentation_send_clock_id(manager, server.presentation_clock);
}

pub export fn init_presentation(server: *Server, clock: u32) bool {
    server.presentation_available = true;
    server.presentation_clock = clock;
    return c.pacing_init(server) and c.wl_global_create(server.display, &c.wp_presentation_interface, 2, server, bind) != null;
}

// Superseding an update prevents new samples. Submissions already queued
// may still present it, so keep their references alive.
pub export fn discard_feedback(list: *List) void {
    while (list.next != list) {
        const link: *List = list.next;
        const feedback = wl.owner(Feedback, c.wl_resource_from_link(link)).?;
        c.wl_list_remove(link);
        c.wl_list_init(link);
        feedback.discardIfUnused();
    }
}

pub export fn discard_samples(list: *List, resubmitting: bool) void {
    while (first(list, "submission")) |sample| {
        const feedback = sample.feedback;
        sample.drop();
        if (resubmitting and c.wl_list_empty(c.wl_resource_get_link(feedback.resource)) == 0) continue;
        feedback.discardIfUnused();
    }
}

pub export fn sample_feedback(server: *Server, list: *List, head: u32) bool {
    c.wl_list_init(list);
    var cursor = server.surfaces.next;
    while (cursor != &server.surfaces) : (cursor = cursor.*.next) {
        const link: *List = cursor;
        const surface: *c.struct_surface = @fieldParentPtr("link", link);
        if (c.wl_list_empty(&surface.feedback) != 0) continue;
        if (surface.visual.visible_outputs == 0) {
            discard_feedback(&surface.feedback);
            continue;
        }
        if (c.pacing_head(&surface.visual) != head) continue;
        var item = surface.feedback.next;
        while (item != &surface.feedback) : (item = item.*.next) {
            const resource = c.wl_resource_from_link(item);
            const sample = alloc.create(Sample) catch {
                c.wl_resource_post_no_memory(resource);
                discard_samples(list, false);
                return false;
            };
            sample.* = .{ .head = head, .feedback = wl.owner(Feedback, resource).? };
            c.wl_list_insert(&sample.feedback.samples, &sample.update);
            c.wl_list_insert(list.prev, &sample.submission);
        }
    }
    return true;
}

pub export fn presented(server: *Server, list: *List, hi: u32, lo: u32, ns: u32, refresh: u32, seq_hi: u32, seq_lo: u32, flags: u32) void {
    while (first(list, "submission")) |sample| {
        const resource = sample.feedback.resource;
        var item = server.output_bindings.next;
        while (item != &server.output_bindings) : (item = item.*.next) {
            const output = c.wl_resource_from_link(item);
            if (wl.owner(c.struct_output_head, output) == &server.heads[sample.head] and
                c.wl_resource_get_client(output) == c.wl_resource_get_client(resource))
                c.wp_presentation_feedback_send_sync_output(resource, output);
        }
        // Preserve the backend's scanout flags. Destruction removes samples
        // from every submission, including the one we're traversing.
        c.wp_presentation_feedback_send_presented(resource, hi, lo, ns, refresh, seq_hi, seq_lo, flags);
        c.wl_resource_destroy(resource);
    }
}

pub export fn snapshot_presented(server: *Server) void {
    var list: List = undefined;
    if (!sample_feedback(server, &list, 0) or c.wl_list_empty(&list) != 0) return;
    const time = c.frame_time_ns();
    const seconds = time / std.time.ns_per_s;
    presented(server, &list, @truncate(seconds >> 32), @truncate(seconds), @intCast(time % std.time.ns_per_s), 0, 0, 0, 0);
}
