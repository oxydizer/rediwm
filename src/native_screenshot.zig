//! Trusted shell one-shot acquisition. The selected source is validated on
//! request, staging and successful presentation. No encoded bytes, disk I/O
//! or client protocol objects are owned by this compositor-side path.
const std = @import("std");
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const shared = @import("native_capture_session.zig");
const isWindow = @import("native_surface_role.zig").isWindow;
const alloc = std.heap.c_allocator;
const Server = c.struct_server;
const View = shared.View;
const Box = c.struct_rediwm_snap;
const Request = c.struct_desktop_capture_request;

fn active(server: *const Server) bool {
    return shared.allowed(server) and server.presentation_available and server.output != null and server.head_count != 0;
}

fn validSize(box: Box) bool {
    return box.width > 0 and box.height > 0 and box.width <= c.MAX_SIDE and box.height <= c.MAX_SIDE;
}

fn contained(inner: Box, outer: Box) bool {
    return inner.width > 0 and inner.height > 0 and inner.x >= outer.x and inner.y >= outer.y and
        @as(i64, inner.x) + inner.width <= @as(i64, outer.x) + outer.width and
        @as(i64, inner.y) + inner.height <= @as(i64, outer.y) + outer.height;
}

fn locate(server: *Server, request: Request) ?View {
    if (!active(server) or request.layout_revision != server.capture_layout_revision) return null;
    if (request.window != 0) {
        if (@import("native_canvas.zig").transformed(server)) return null;
        // Window capture is isolated content, never a crop of the desktop.
        if (request.x != 0 or request.y != 0 or request.width != 0 or request.height != 0) return null;
        var surfaces = wl.Surfaces.init(&server.surfaces);
        while (surfaces.next()) |surface| {
            if (surface.map_id != request.window or surface.root != surface or !isWindow(surface)) continue;
            if (surface.window_zoom != 0 or !c.window_visible(surface) or surface.visual.outputs == 0 or surface.visual.primary >= server.head_count) return null;
            const head = &server.heads[surface.visual.primary];
            if (head.global == null) return null;
            const box = c.window_bounds(surface);
            return if (validSize(box)) .{ .box = box, .head = head.index, .window = surface } else null;
        }
        return null;
    }
    if (request.head >= server.head_count) return null;
    const head = &server.heads[request.head];
    if (head.global == null or !validSize(head.pixels) or head.box.width <= 0 or head.box.height <= 0) return null;
    const box = if (request.x == 0 and request.y == 0 and request.width == 0 and request.height == 0) head.pixels else region: {
        const relative: Box = .{ .x = request.x, .y = request.y, .width = request.width, .height = request.height };
        if (!contained(relative, .{ .width = head.box.width, .height = head.box.height })) return null;
        const logical: Box = .{
            .x = std.math.add(i32, head.box.x, relative.x) catch return null,
            .y = std.math.add(i32, head.box.y, relative.y) catch return null,
            .width = relative.width,
            .height = relative.height,
        };
        break :region c.output_pixels(head, logical);
    };
    // Never read across a neighbouring head, including fractional rounding.
    const output: Box = .{ .width = c.pixman_image_get_width(server.output), .height = c.pixman_image_get_height(server.output) };
    if (!validSize(box) or !contained(box, head.pixels) or !contained(box, output)) return null;
    return .{ .box = box, .head = head.index };
}

const Shot = struct {
    request: Request,
    server: *Server,
    context: ?*anyopaque,
    complete: c.desktop_capture_complete_fn,
    epoch: u64,
    head: c_uint,
    width: u32,
    height: u32,
    timer: ?*c.struct_wl_event_source = null,
    ticket: u64 = 0,
    pixels: ?[]u32 = null,

    fn view(self: *Shot) ?View {
        if (self.epoch != self.server.capture_epoch) return null;
        const current = locate(self.server, self.request) orelse return null;
        if (current.head != self.head or current.box.width != self.width or current.box.height != self.height) return null;
        return current;
    }

    fn discard(self: *Shot) void {
        if (self.pixels) |pixels| alloc.free(pixels);
        self.pixels = null;
        self.ticket = 0;
    }

    fn finish(self: *Shot, deliver: bool) void {
        self.server.desktop_capture_pending = null;
        if (self.server.captures_changed) |notify| notify(self.server);
        if (self.timer) |timer| _ = c.wl_event_source_remove(timer);
        const pixels = if (deliver) self.pixels else null;
        const presented_ticket = if (pixels != null) self.ticket else 0;
        if (!deliver) self.discard();
        const complete = self.complete.?;
        const context = self.context;
        const request = self.request.id;
        const width = self.width;
        const height = self.height;
        alloc.destroy(self);
        // Caller owns the allocation. Clear the pending slot before invoking
        // the callback so it can enqueue encoding work without retaining us.
        if (pixels) |owned| complete(context, request, presented_ticket, owned.ptr, width, height) else complete(context, request, 0, null, 0, 0);
    }

    fn timeout(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Shot = @ptrCast(@alignCast(data.?));
        self.finish(false);
        return 0;
    }

    fn stage(self: *Shot, current: View) bool {
        const pixels = alloc.alloc(u32, @as(usize, self.width) * self.height) catch return false;
        var owned = true;
        defer if (owned) alloc.free(pixels);
        @memset(pixels, 0);
        const image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, @intCast(self.width), @intCast(self.height), pixels.ptr, @intCast(self.width * 4)) orelse return false;
        defer _ = c.pixman_image_unref(image);
        if (!shared.stageInto(self.server, current, image, false)) return false;
        self.pixels = pixels;
        owned = false;
        return true;
    }
};

fn pending(server: *Server) ?*Shot {
    return if (server.desktop_capture_pending) |raw| @ptrCast(@alignCast(raw)) else null;
}

pub export fn desktop_capture_outputs(server: *Server, out: [*c]c.struct_desktop_capture_output, capacity: usize) usize {
    if (!active(server)) return 0;
    var count: usize = 0;
    for (server.heads[0..server.head_count]) |*head| {
        if (head.global == null) continue;
        if (out != null and count < capacity) out[count] = .{
            .layout_revision = server.capture_layout_revision,
            .head = head.index,
            .x = head.box.x,
            .y = head.box.y,
            .width = head.box.width,
            .height = head.box.height,
            .pixel_width = head.pixels.width,
            .pixel_height = head.pixels.height,
            .name = head.mode.name,
        };
        count += 1;
    }
    return count;
}

// Resolve through the same trusted geometry used for screenshots. Native
// image-copy frames are upright, so the recorder gets exact pixel edges
// (scale=1) rather than a second independent fractional-scale calculation.
pub export fn desktop_recording_source(server: *Server, raw: ?*const Request, out: ?*c.struct_desktop_recording_source) bool {
    const request = (raw orelse return false).*;
    const result = out orelse return false;
    const current = locate(server, request) orelse return false;
    result.* = .{ .window = request.window != 0, .head = current.head };
    if (request.window != 0) {
        var storage: [33]u8 = undefined;
        const identifier = @import("native_foreign_id.zig").format(&storage, server.generation, request.window);
        @memcpy(result.identifier[0..identifier.len], identifier);
    } else {
        const head = &server.heads[current.head];
        result.identifier = head.mode.name;
        if (request.width != 0 and request.height != 0) {
            result.x = current.box.x - head.pixels.x;
            result.y = current.box.y - head.pixels.y;
            result.width = current.box.width;
            result.height = current.box.height;
        }
    }
    return true;
}

pub export fn desktop_capture_request(server: *Server, raw: ?*const Request, context: ?*anyopaque, complete: c.desktop_capture_complete_fn) bool {
    const request = (raw orelse return false).*;
    if (request.id == 0 or complete == null or pending(server) != null) return false;
    const current = locate(server, request) orelse return false;
    const self = alloc.create(Shot) catch return false;
    self.* = .{
        .request = request,
        .server = server,
        .context = context,
        .complete = complete,
        .epoch = server.capture_epoch,
        .head = current.head,
        .width = @intCast(current.box.width),
        .height = @intCast(current.box.height),
    };
    const loop = c.wl_display_get_event_loop(server.display);
    self.timer = c.wl_event_loop_add_timer(loop, Shot.timeout, self);
    if (self.timer == null or c.wl_event_source_timer_update(self.timer, 3000) < 0) {
        if (self.timer) |timer| _ = c.wl_event_source_remove(timer);
        alloc.destroy(self);
        return false;
    }
    server.desktop_capture_pending = self;
    if (server.captures_changed) |notify| notify(server);
    // The shell has retired the picker before requesting; scene order in
    // repaint hides its old node before creating the capture submission.
    @import("native_repaint_origin.zig").emit(server, .screenshot_desktop_capture_request);
    return true;
}

pub export fn desktop_capture_cancel(server: *Server, id: u64) void {
    const self = pending(server) orelse return;
    if (id == 0 or self.request.id == id) self.finish(false);
}

pub fn sync(server: *Server) void {
    const self = pending(server) orelse return;
    if (self.view() == null) self.finish(false);
}

pub fn requested(server: *Server, head: c_uint) bool {
    const self = pending(server) orelse return false;
    return self.ticket == 0 and self.head == head and self.view() != null;
}

pub fn submit(server: *Server, head: c_uint, ticket: *u64) void {
    const self = pending(server) orelse return;
    if (self.ticket != 0 or self.head != head) return;
    const current = self.view() orelse return self.finish(false);
    if (!self.stage(current)) return self.finish(false);
    if (ticket.* == 0) {
        server.capture_ticket += 1;
        ticket.* = server.capture_ticket;
    }
    self.ticket = ticket.*;
}

pub fn discarded(server: *Server, ticket: u64) bool {
    const self = pending(server) orelse return false;
    if (ticket == 0 or self.ticket != ticket) return false;
    self.discard();
    if (self.view() == null) {
        self.finish(false);
        return false;
    }
    return true;
}

pub fn presented(server: *Server, ticket: u64) void {
    const self = pending(server) orelse return;
    if (ticket == 0 or self.ticket != ticket) return;
    self.finish(self.view() != null and self.pixels != null);
}
