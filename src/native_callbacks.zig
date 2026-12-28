// Frame callbacks. They leave with the buffer they were committed for, and
// complete once that buffer has been presented.
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const Server = c.struct_server;
const Surface = c.struct_surface;
const List = c.struct_wl_list;

fn gone(resource: wl.Resource) callconv(.c) void {
    c.wl_list_remove(c.wl_resource_get_link(resource));
}

pub fn request(client: wl.Client, resource: wl.Resource, id: u32) callconv(.c) void {
    const surface = wl.owner(Surface, resource).?;
    const callback = wl.create_resource(client, id, &c.wl_callback_interface, null, null, gone);
    if (callback != null) c.wl_list_insert(surface.frames.prev, c.wl_resource_get_link(callback));
}

fn finish(frames: *List, presented_at: ?u32) void {
    while (c.wl_list_empty(frames) == 0) {
        const callback = c.wl_resource_from_link(frames.next);
        if (presented_at) |time| c.wl_callback_send_done(callback, time);
        c.wl_resource_destroy(callback);
    }
}

export fn discard_frames(frames: *List) void {
    finish(frames, null);
}

// The output that paces a surface's next callbacks, as a bit.
fn headBit(surface: *Surface) u32 {
    if ((surface.root == null and surface.cursor_commit == null and surface.preview_visible_outputs == 0) or c.wl_list_empty(&surface.committed_frames) != 0) return 0;
    // Preserve callback order if a window moves between controllers.
    if (c.wl_list_empty(&surface.submitted_frames) == 0) return 0;
    // An actually visible preview may pace a covered/minimized source. A
    // visible ordinary window remains authoritative. The submission path
    // and completion fence are exactly the existing ones.
    if (surface.visual.visible_outputs == 0 and surface.preview_visible_outputs != 0)
        return bitOf(@intCast(@ctz(surface.preview_visible_outputs)));
    return bitOf(c.pacing_head(&surface.visual));
}

fn bitOf(head: c_uint) u32 {
    return @as(u32, 1) << @intCast(head);
}

// Snapshot callbacks with the buffer. Updates arriving while a flip is
// outstanding must neither complete early nor starve the previous frame.
export fn submit_frames(server: *Server, head: c_uint) void {
    const bit = bitOf(head);
    server.frame_pending &= ~bit;
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| {
        if (headBit(surface) & bit == 0) continue;
        surface.submitted_head = head;
        c.append_list(&surface.submitted_frames, &surface.committed_frames);
    }
}

export fn complete_frames(server: *Server, head: c_uint, presented: bool) void {
    const time = c.frame_time_ms();
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| {
        if (surface.submitted_head != head or c.wl_list_empty(&surface.submitted_frames) != 0) continue;
        if (presented) {
            finish(&surface.submitted_frames, time);
        } else {
            // Retry the interrupted flip before any newer callback on resume.
            c.wl_list_insert_list(&surface.committed_frames, &surface.submitted_frames);
            c.wl_list_init(&surface.submitted_frames);
        }
    }
}

pub export fn frame_ready(server: *Server) void {
    server.frame_pending = 0;
    const time = c.frame_time_ms();
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| {
        if (headBit(surface) != 0) finish(&surface.committed_frames, time);
    }
}

export fn schedule_callbacks(server: *Server) void {
    if (server.publish == null or server.failed != 0 or server.render_idle != null) return;
    var heads: u32 = 0;
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| heads |= headBit(surface);
    if (heads & ~server.frame_pending == 0) return;
    server.frame_pending |= heads;
    if (!server.request_frame.?(server)) c.desktop_session_failed(server);
}
