// Image-copy sessions. Stage SHM privately or retain the owned GPU submission.
// Publish to the client only on presentation and after checking source
// lifetime and the lock guard again.
const std = @import("std");
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const Session = @import("native_capture_session.zig").Session;
const Source = @import("native_capture_session.zig").Source;
const allowed = @import("native_capture_session.zig").allowed;
const Server = c.struct_server;
const Sessions = wl.Iterator(Session, "link");
const screenshot = @import("native_screenshot.zig");
comptime {
    _ = screenshot.desktop_capture_request;
    _ = screenshot.desktop_capture_outputs;
    _ = screenshot.desktop_capture_cancel;
    _ = screenshot.desktop_recording_source;
}

// The listener is a capability marker owned by the actual connection, not
// a process name or client-supplied flag. It disappears on disconnect.
fn recorderGone(listener: [*c]c.struct_wl_listener, _: ?*anyopaque) callconv(.c) void {
    const ptr: *c.struct_wl_listener = listener;
    c.wl_list_remove(&ptr.link);
    std.heap.c_allocator.destroy(ptr);
}

pub fn managedRecorder(client: wl.Client) bool {
    return client != null and c.wl_client_get_destroy_listener(client, recorderGone) != null;
}

// Trusted shell's private socket; on failure the caller still owns fd.
export fn desktop_recording_client_create(server: *Server, fd: c_int) ?*anyopaque {
    if (!allowed(server) or !server.presentation_available or fd < 0) return null;
    const client = c.wl_client_create(server.display, fd) orelse return null;
    if (server.capture_gpu_offer != null) {
        // Allocation failure merely leaves the recorder on the SHM path.
        if (std.heap.c_allocator.create(c.struct_wl_listener)) |listener| {
            listener.* = .{ .notify = recorderGone };
            c.wl_client_add_destroy_listener(client, listener);
        } else |_| {}
    }
    return client;
}

export fn desktop_capturing(server: *Server) bool {
    return c.wl_list_empty(&server.captures) == 0;
}

export fn desktop_stop_capture(server: *Server) void {
    server.capture_epoch += 1;
    screenshot.desktop_capture_cancel(server, 0);
    var sessions = Sessions.init(&server.captures);
    while (sessions.next()) |session| session.stop();
}

export fn capture_sync(server: *Server) void {
    screenshot.sync(server);
    var sessions = Sessions.init(&server.captures);
    while (sessions.next()) |session| {
        const view = session.source.locate() orelse {
            session.stop();
            continue;
        };
        if (view.box.width == session.width and view.box.height == session.height) continue;
        session.constrain(view.box);
        session.fail(c.EXT_IMAGE_COPY_CAPTURE_FRAME_V1_FAILURE_REASON_BUFFER_CONSTRAINTS);
    }
}

export fn capture_requested(server: *Server, head: c_uint) bool {
    if (screenshot.requested(server, head)) return true;
    var sessions = Sessions.init(&server.captures);
    while (sessions.next()) |session| {
        if (!session.waiting()) continue;
        const view = session.source.locate() orelse continue;
        if (view.head == head) return true;
    }
    return false;
}

// A GPU-only request does not need the CPU-backed atlas. Screenshots,
// public capture and isolated window capture still do.
export fn capture_needs_cpu(server: *Server, head: c_uint) bool {
    if (screenshot.requested(server, head)) return true;
    var sessions = Sessions.init(&server.captures);
    while (sessions.next()) |session| {
        if (!session.waiting() or session.gpu_requested) continue;
        if (session.source.locate()) |view| if (view.head == head) return true;
    }
    return false;
}

export fn capture_needs_gpu(server: *Server, head: c_uint) bool {
    var sessions = Sessions.init(&server.captures);
    while (sessions.next()) |session| {
        if (!session.waiting() or !session.gpu_requested) continue;
        if (session.source.locate()) |view| if (view.head == head) return true;
    }
    return false;
}

/// Copies this submission for every waiting session on the output. The
/// ticket names the submission; zero means that nothing was staged.
export fn capture_submit(server: *Server, head: c_uint) u64 {
    return capture_submit_gpu(server, head, null, null, .{});
}

export fn capture_submit_gpu(server: *Server, head: c_uint, source: ?*c.struct_gpu_image, cursor: ?*c.pixman_image_t, cursor_box: c.struct_rediwm_snap) u64 {
    if (!allowed(server)) return 0;
    var ticket: u64 = 0;
    var sessions = Sessions.init(&server.captures);
    while (sessions.next()) |session| {
        if (!session.waiting()) continue;
        const view = session.source.locate() orelse continue;
        if (view.head != head) continue;
        if (session.gpu_requested) {
            if (!session.stageGpu(source, cursor, cursor_box)) {
                session.fail(c.EXT_IMAGE_COPY_CAPTURE_FRAME_V1_FAILURE_REASON_BUFFER_CONSTRAINTS);
                continue;
            }
        } else if (!session.stage(view)) {
            session.fail(c.EXT_IMAGE_COPY_CAPTURE_FRAME_V1_FAILURE_REASON_UNKNOWN);
            continue;
        }
        if (ticket == 0) {
            server.capture_ticket += 1;
            ticket = server.capture_ticket;
        }
        session.ticket = ticket;
    }
    screenshot.submit(server, head, &ticket);
    return ticket;
}

export fn capture_discarded(server: *Server, ticket: u64) void {
    if (ticket == 0) return;
    var retry = screenshot.discarded(server, ticket);
    var sessions = Sessions.init(&server.captures);
    while (sessions.next()) |session| {
        if (session.ticket != ticket) continue;
        session.clearImage();
        retry = true;
    }
    if (retry and allowed(server)) @import("native_repaint_origin.zig").emit(server, .capture_capture_discarded);
}

export fn capture_presented(server: *Server, ticket: u64, hi: u32, lo: u32, ns: u32) void {
    if (ticket == 0) return;
    screenshot.sync(server);
    if (!allowed(server)) return;
    capture_sync(server);
    var sessions = Sessions.init(&server.captures);
    while (sessions.next()) |session| {
        if (session.ticket == ticket) session.present(hi, lo, ns);
    }
    screenshot.presented(server, ticket);
}

fn newSource(client: wl.Client, manager: wl.Resource, id: u32, head: ?*c.struct_output_head, window: u64) void {
    const server = wl.owner(Server, manager).?;
    Source.create(client, id, .{ .server = server, .epoch = server.capture_epoch, .head = head, .window = window });
}

fn outputSource(client: wl.Client, manager: wl.Resource, id: u32, output: wl.Resource) callconv(.c) void {
    newSource(client, manager, id, wl.owner(c.struct_output_head, output), 0);
}

fn windowSource(client: wl.Client, manager: wl.Resource, id: u32, handle: wl.Resource) callconv(.c) void {
    newSource(client, manager, id, null, c.foreign_handle_id(handle));
}

const output_requests: c.struct_ext_output_image_capture_source_manager_v1_interface = .{
    .destroy = wl.destroy_request,
    .create_source = outputSource,
};
const window_requests: c.struct_ext_foreign_toplevel_image_capture_source_manager_v1_interface = .{
    .destroy = wl.destroy_request,
    .create_source = windowSource,
};

fn bindOutput(client: wl.Client, data: ?*anyopaque, _: u32, id: u32) callconv(.c) void {
    _ = wl.create_resource(client, id, &c.ext_output_image_capture_source_manager_v1_interface, &output_requests, data, null);
}

fn bindWindow(client: wl.Client, data: ?*anyopaque, _: u32, id: u32) callconv(.c) void {
    _ = wl.create_resource(client, id, &c.ext_foreign_toplevel_image_capture_source_manager_v1_interface, &window_requests, data, null);
}

export fn capture_init(server: *Server) bool {
    if (!server.presentation_available) return true;
    const display = server.display;
    return c.wl_global_create(display, &c.ext_output_image_capture_source_manager_v1_interface, 1, server, bindOutput) != null and
        c.wl_global_create(display, &c.ext_foreign_toplevel_image_capture_source_manager_v1_interface, 1, server, bindWindow) != null and
        c.wl_global_create(display, &c.ext_image_copy_capture_manager_v1_interface, 1, server, Session.bind) != null;
}
