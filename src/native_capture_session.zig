// One image-copy session and its single outstanding frame. The session lives
// until the client has destroyed both objects, in either order.
const std = @import("std");
const c = @import("native_scene");
const isWindow = @import("native_surface_role.zig").isWindow;
const wl = @import("native_resource.zig");
const alloc = std.heap.c_allocator;
const Client = wl.Client;
const Resource = wl.Resource;
const Server = c.struct_server;
const Surface = c.struct_surface;
const Box = c.struct_rediwm_snap;
pub const View = struct { box: Box, head: c_uint, window: ?*Surface = null };

pub fn allowed(server: *const Server) bool {
    return server.publish != null and server.desktop_input != null and server.locker == null and !server.capture_suspended;
}

/// Shared composition for the external capture protocol and the native
/// shell's owned one-shot capture. Cursors remain an explicit opt-in.
pub fn stageInto(server: *Server, view: View, image: ?*c.pixman_image_t, paint_cursor: bool) bool {
    const box = view.box;
    if (view.window) |window| {
        if (!c.compose_window(window, image, box)) return false;
    } else c.pixman_image_composite32(c.PIXMAN_OP_SRC, server.output, null, image, box.x, box.y, 0, 0, 0, 0, @intCast(box.width), @intCast(box.height));
    if (!paint_cursor) return true;
    const backend = server.backend orelse return false;
    const paint = backend.*.paint_cursor orelse return false;
    return paint(server, view.head, view.window, image);
}

pub const Source = struct {
    server: *Server,
    epoch: u64,
    head: ?*c.struct_output_head,
    window: u64,

    fn findWindow(self: *const Source) ?*Surface {
        var surfaces = wl.Surfaces.init(&self.server.surfaces);
        while (surfaces.next()) |surface| {
            if (surface.map_id == self.window and isWindow(surface) and surface.root == surface) return surface;
        }
        return null;
    }

    /// Null once the source is gone, too large, or no longer allowed.
    pub fn locate(self: *const Source) ?View {
        if (!allowed(self.server) or self.epoch != self.server.capture_epoch) return null;
        const view: View = if (self.window != 0) window: {
            if (@import("native_canvas.zig").transformed(self.server)) return null;
            const surface = self.findWindow() orelse return null;
            if (surface.window_zoom != 0) return null;
            break :window .{ .box = c.window_bounds(surface), .head = surface.visual.primary, .window = surface };
        } else output: {
            const head = self.head orelse return null;
            if (head.global == null) return null;
            break :output .{ .box = head.pixels, .head = head.index };
        };
        const box = view.box;
        return if (box.width > 0 and box.height > 0 and box.width <= c.MAX_SIDE and box.height <= c.MAX_SIDE) view else null;
    }

    pub fn create(client: Client, id: u32, value: Source) void {
        const source = alloc.create(Source) catch return c.wl_client_post_no_memory(client);
        source.* = value;
        if (wl.create_resource(client, id, &c.ext_image_capture_source_v1_interface, &source_requests, source, sourceGone) == null) alloc.destroy(source);
    }
};

fn sourceGone(resource: Resource) callconv(.c) void {
    alloc.destroy(wl.owner(Source, resource).?);
}

const source_requests: c.struct_ext_image_capture_source_v1_interface = .{ .destroy = wl.destroy_request };

pub const Session = struct {
    // Valid only once active: a refused session never gets a source.
    source: Source = undefined,
    link: c.struct_wl_list = .{},
    resource: Resource = null,
    frame: Resource = null,
    buffer: Resource = null,
    buffer_destroyed: c.struct_wl_listener = .{},
    width: c_int = 0,
    height: c_int = 0,
    active: bool = false,
    requested: bool = false,
    done: bool = false,
    paint_cursor: bool = false,
    image: ?*c.pixman_image_t = null,
    // A completed output frame can supply the private staging allocation for
    // the next frame. Never retain a client buffer or an isolated window image.
    spare_output: ?*c.pixman_image_t = null,
    reusable_output: bool = false,
    reuse_output: bool = true,
    ticket: u64 = 0,
    gpu_offer: bool = false,
    gpu_delivered: u64 = 0,
    gpu_requested: bool = false,
    gpu_source: ?*c.struct_gpu_image = null,
    gpu_cursor: ?*c.pixman_image_t = null,
    gpu_cursor_box: Box = .{},

    fn format(self: *const Session) u32 {
        return if (self.source.window != 0) c.WL_SHM_FORMAT_ARGB8888 else c.WL_SHM_FORMAT_XRGB8888;
    }

    pub fn waiting(self: *const Session) bool {
        return self.requested and !self.done and self.ticket == 0;
    }

    pub fn clearImage(self: *Session) void {
        if (self.image) |image| _ = c.pixman_image_unref(image);
        self.image = null;
        self.reusable_output = false;
        self.gpu_source = null;
        if (self.gpu_cursor) |cursor| _ = c.pixman_image_unref(cursor);
        self.gpu_cursor = null;
        self.ticket = 0;
    }

    fn releaseSpare(self: *Session) void {
        if (self.spare_output) |image| _ = c.pixman_image_unref(image);
        self.spare_output = null;
    }

    fn detach(self: *Session) void {
        if (self.buffer != null) c.wl_list_remove(&self.buffer_destroyed.link);
        self.buffer = null;
    }

    fn finish(self: *Session) void {
        self.done = true;
        self.clearImage();
        self.detach();
    }

    pub fn fail(self: *Session, reason: anytype) void {
        if (!self.requested or self.done) return;
        c.ext_image_copy_capture_frame_v1_send_failed(self.frame, @intCast(reason));
        self.releaseSpare();
        self.finish();
    }

    pub fn stop(self: *Session) void {
        if (!self.active) return;
        self.active = false;
        if (self.gpu_delivered != 0) std.debug.print("native GPU capture delivered={d}\n", .{self.gpu_delivered});
        self.releaseSpare();
        c.wl_list_remove(&self.link);
        if (self.source.server.captures_changed) |notify| notify(self.source.server);
        self.fail(c.EXT_IMAGE_COPY_CAPTURE_FRAME_V1_FAILURE_REASON_STOPPED);
        if (self.resource != null) c.ext_image_copy_capture_session_v1_send_stopped(self.resource);
        if (self.source.server.publish != null) c.desktop_changed(self.source.server);
    }

    pub fn constrain(self: *Session, box: Box) void {
        self.releaseSpare();
        self.width = @intCast(box.width);
        self.height = @intCast(box.height);
        if (self.resource == null) return;
        c.ext_image_copy_capture_session_v1_send_buffer_size(self.resource, @intCast(box.width), @intCast(box.height));
        c.ext_image_copy_capture_session_v1_send_shm_format(self.resource, self.format());
        if (self.gpu_offer) {
            const announce = self.source.server.capture_gpu_offer orelse unreachable;
            self.gpu_offer = announce(self.source.server, self.source.head.?.index, self.resource);
        }
        c.ext_image_copy_capture_session_v1_send_done(self.resource);
    }

    pub fn stage(self: *Session, view: View) bool {
        const box = view.box;
        const output = self.source.server.output;
        // The SRC composite overwrites every pixel of an in-bounds output
        // image, including any old cursor. The atlas has no destination clip
        // after rendering. Window composition is partial/alpha blended and
        // must still begin with a fresh transparent image.
        self.reusable_output = self.reuse_output and view.window == null and output != null and
            box.x >= 0 and box.y >= 0 and box.width > 0 and box.height > 0 and
            @as(i64, box.x) + box.width <= c.pixman_image_get_width(output) and
            @as(i64, box.y) + box.height <= c.pixman_image_get_height(output);
        if (self.spare_output) |spare| {
            if (self.reusable_output and c.pixman_image_get_width(spare) == box.width and c.pixman_image_get_height(spare) == box.height) {
                self.image = spare;
                self.spare_output = null;
            } else self.releaseSpare();
        }
        if (self.image == null) self.image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, @intCast(box.width), @intCast(box.height), null, 0) orelse return false;
        return stageInto(self.source.server, view, self.image, self.paint_cursor);
    }

    fn validBuffer(self: *const Session) ?*c.struct_wl_shm_buffer {
        if (self.buffer == null) return null;
        const buffer = c.wl_shm_buffer_get(self.buffer) orelse return null;
        const valid = c.wl_shm_buffer_get_width(buffer) == self.width and c.wl_shm_buffer_get_height(buffer) == self.height and
            c.wl_shm_buffer_get_format(buffer) == self.format() and c.wl_shm_buffer_get_stride(buffer) >= self.width * 4;
        return if (valid) buffer else null;
    }

    pub fn stageGpu(self: *Session, source: ?*c.struct_gpu_image, cursor: ?*c.pixman_image_t, box: Box) bool {
        self.gpu_source = source orelse return false;
        self.gpu_cursor = if (cursor) |image| c.pixman_image_ref(image) else null;
        self.gpu_cursor_box = box;
        return true;
    }

    fn validGpu(self: *const Session) bool {
        if (!self.gpu_offer or self.buffer == null) return false;
        const server = self.source.server;
        const valid = server.capture_gpu_valid orelse return false;
        return valid(server, self.source.head.?.index, self.buffer, self.width, self.height);
    }

    pub fn present(self: *Session, hi: u32, lo: u32, ns: u32) void {
        if (self.gpu_requested) {
            const source = self.gpu_source orelse return self.fail(c.EXT_IMAGE_COPY_CAPTURE_FRAME_V1_FAILURE_REASON_BUFFER_CONSTRAINTS);
            const server = self.source.server;
            const copy = server.capture_gpu_copy orelse return self.fail(c.EXT_IMAGE_COPY_CAPTURE_FRAME_V1_FAILURE_REASON_BUFFER_CONSTRAINTS);
            if (!self.validGpu() or !copy(server, self.source.head.?.index, self.buffer, source, self.gpu_cursor, self.gpu_cursor_box, self.width, self.height))
                return self.fail(c.EXT_IMAGE_COPY_CAPTURE_FRAME_V1_FAILURE_REASON_BUFFER_CONSTRAINTS);
            self.gpu_delivered += 1;
            self.ready(hi, lo, ns);
            return;
        }
        const buffer = self.validBuffer() orelse return self.fail(c.EXT_IMAGE_COPY_CAPTURE_FRAME_V1_FAILURE_REASON_BUFFER_CONSTRAINTS);
        const row: usize = @intCast(self.width * 4);
        const out_stride: usize = @intCast(c.wl_shm_buffer_get_stride(buffer));
        const in_stride: usize = @intCast(c.pixman_image_get_stride(self.image));
        const pixels: [*]const u8 = @ptrCast(c.pixman_image_get_data(self.image));
        c.wl_shm_buffer_begin_access(buffer);
        const out: [*]u8 = @ptrCast(c.wl_shm_buffer_get_data(buffer).?);
        for (0..@intCast(self.height)) |y| @memcpy(out[y * out_stride ..][0..row], pixels[y * in_stride ..][0..row]);
        c.wl_shm_buffer_end_access(buffer);
        self.ready(hi, lo, ns);
    }

    fn ready(self: *Session, hi: u32, lo: u32, ns: u32) void {
        const frame = self.frame;
        c.ext_image_copy_capture_frame_v1_send_transform(frame, c.WL_OUTPUT_TRANSFORM_NORMAL);
        c.ext_image_copy_capture_frame_v1_send_damage(frame, 0, 0, self.width, self.height);
        c.ext_image_copy_capture_frame_v1_send_presentation_time(frame, hi, lo, ns);
        c.ext_image_copy_capture_frame_v1_send_ready(frame);
        if (self.reusable_output and self.active) {
            self.releaseSpare();
            self.spare_output = self.image;
            self.image = null;
        }
        self.finish();
    }

    fn retireIfUnused(self: *Session) void {
        if (self.frame != null or self.resource != null) return;
        self.stop();
        alloc.destroy(self);
    }

    fn create(client: Client, id: u32, source: ?*const Source, paint_cursor: bool) void {
        const self = alloc.create(Session) catch return c.wl_client_post_no_memory(client);
        self.* = .{};
        // Qualification can compare the original allocation path on the same
        // binary. The choice is fixed for the session, outside the frame loop.
        if (std.c.getenv("REDIWM_NATIVE_CAPTURE_REUSE")) |reuse|
            self.reuse_output = !std.mem.eql(u8, std.mem.span(reuse), "0");
        self.resource = wl.create_resource(client, id, &c.ext_image_copy_capture_session_v1_interface, &session_requests, self, sessionGone);
        if (self.resource == null) return alloc.destroy(self);
        const origin = source orelse return c.ext_image_copy_capture_session_v1_send_stopped(self.resource);
        const view = origin.locate() orelse return c.ext_image_copy_capture_session_v1_send_stopped(self.resource);
        // A nested parent can own the theme cursor without exposing its pixels.
        const backend = origin.server.backend;
        if (paint_cursor and (backend == null or backend.*.paint_cursor == null))
            return c.ext_image_copy_capture_session_v1_send_stopped(self.resource);
        self.paint_cursor = paint_cursor;
        self.source = origin.*;
        // Only the compositor-created private recorder connection can
        // negotiate a writable GPU target. Keep public and window SHM paths.
        self.gpu_offer = view.window == null and paint_cursor and origin.server.capture_gpu_offer != null and
            @import("native_capture.zig").managedRecorder(client);
        self.active = true;
        c.wl_list_insert(&origin.server.captures, &self.link);
        // At once: the displays could be about to go off.
        if (origin.server.captures_changed) |notify| notify(origin.server);
        self.constrain(view.box);
        c.desktop_changed(origin.server);
    }

    pub fn bind(client: Client, data: ?*anyopaque, _: u32, id: u32) callconv(.c) void {
        _ = wl.create_resource(client, id, &c.ext_image_copy_capture_manager_v1_interface, &manager_requests, data, null);
    }
};

fn bufferGone(listener: [*c]c.struct_wl_listener, _: ?*anyopaque) callconv(.c) void {
    const destroyed: *c.struct_wl_listener = listener;
    const session: *Session = @fieldParentPtr("buffer_destroyed", destroyed);
    session.detach();
    session.fail(c.EXT_IMAGE_COPY_CAPTURE_FRAME_V1_FAILURE_REASON_UNKNOWN);
}

fn frameGone(resource: Resource) callconv(.c) void {
    const session = wl.owner(Session, resource).?;
    session.detach();
    session.clearImage();
    session.frame = null;
    session.requested = false;
    session.gpu_requested = false;
    session.done = false;
    session.retireIfUnused();
}

fn sessionGone(resource: Resource) callconv(.c) void {
    const session = wl.owner(Session, resource).?;
    session.resource = null;
    session.retireIfUnused();
}

// A requested frame is immutable.
fn editable(frame: Resource) ?*Session {
    const session = wl.owner(Session, frame).?;
    if (!session.requested) return session;
    c.wl_resource_post_error(frame, c.EXT_IMAGE_COPY_CAPTURE_FRAME_V1_ERROR_ALREADY_CAPTURED, "capture already requested");
    return null;
}

fn attach(_: Client, frame: Resource, buffer: Resource) callconv(.c) void {
    const session = editable(frame) orelse return;
    session.detach();
    session.buffer = buffer;
    session.buffer_destroyed.notify = bufferGone;
    c.wl_resource_add_destroy_listener(buffer, &session.buffer_destroyed);
}

fn damage(_: Client, frame: Resource, x: i32, y: i32, width: i32, height: i32) callconv(.c) void {
    if (editable(frame) == null) return;
    if (x < 0 or y < 0 or width <= 0 or height <= 0)
        c.wl_resource_post_error(frame, c.EXT_IMAGE_COPY_CAPTURE_FRAME_V1_ERROR_INVALID_BUFFER_DAMAGE, "invalid damage");
}

fn capture(_: Client, frame: Resource) callconv(.c) void {
    const session = editable(frame) orelse return;
    if (session.buffer == null)
        return c.wl_resource_post_error(frame, c.EXT_IMAGE_COPY_CAPTURE_FRAME_V1_ERROR_NO_BUFFER, "missing capture buffer");
    session.requested = true;
    if (!session.active or !allowed(session.source.server)) return session.fail(c.EXT_IMAGE_COPY_CAPTURE_FRAME_V1_FAILURE_REASON_STOPPED);
    session.gpu_requested = session.validBuffer() == null;
    if (session.gpu_requested and !session.validGpu()) return session.fail(c.EXT_IMAGE_COPY_CAPTURE_FRAME_V1_FAILURE_REASON_BUFFER_CONSTRAINTS);
    @import("native_repaint_origin.zig").emit(session.source.server, .capture_session_capture);
}

const frame_requests: c.struct_ext_image_copy_capture_frame_v1_interface = .{
    .destroy = wl.destroy_request,
    .attach_buffer = attach,
    .damage_buffer = damage,
    .capture = capture,
};

fn createFrame(client: Client, resource: Resource, id: u32) callconv(.c) void {
    const session = wl.owner(Session, resource).?;
    if (session.frame != null)
        return c.wl_resource_post_error(resource, c.EXT_IMAGE_COPY_CAPTURE_SESSION_V1_ERROR_DUPLICATE_FRAME, "outstanding frame");
    session.frame = wl.create_resource(client, id, &c.ext_image_copy_capture_frame_v1_interface, &frame_requests, session, frameGone);
}

const session_requests: c.struct_ext_image_copy_capture_session_v1_interface = .{ .destroy = wl.destroy_request, .create_frame = createFrame };

fn createSession(client: Client, manager: Resource, id: u32, source: Resource, options: u32) callconv(.c) void {
    const cursors: u32 = c.EXT_IMAGE_COPY_CAPTURE_MANAGER_V1_OPTIONS_PAINT_CURSORS;
    if (options & ~cursors != 0)
        return c.wl_resource_post_error(manager, c.EXT_IMAGE_COPY_CAPTURE_MANAGER_V1_ERROR_INVALID_OPTION, "invalid option");
    Session.create(client, id, wl.owner(Source, source), options != 0);
}

// Cursor sessions exist only to be refused. User data marks the first request.
fn cursorSession(client: Client, resource: Resource, id: u32) callconv(.c) void {
    if (c.wl_resource_get_user_data(resource) != null)
        return c.wl_resource_post_error(resource, c.EXT_IMAGE_COPY_CAPTURE_CURSOR_SESSION_V1_ERROR_DUPLICATE_SESSION, "duplicate cursor session");
    c.wl_resource_set_user_data(resource, resource);
    Session.create(client, id, null, false);
}

const cursor_requests: c.struct_ext_image_copy_capture_cursor_session_v1_interface = .{
    .destroy = wl.destroy_request,
    .get_capture_session = cursorSession,
};

fn createCursor(client: Client, _: Resource, id: u32, _: Resource, _: Resource) callconv(.c) void {
    _ = wl.create_resource(client, id, &c.ext_image_copy_capture_cursor_session_v1_interface, &cursor_requests, null, null);
}

const manager_requests: c.struct_ext_image_copy_capture_manager_v1_interface = .{
    .destroy = wl.destroy_request,
    .create_session = createSession,
    .create_pointer_cursor_session = createCursor,
};
