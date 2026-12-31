//! Bounded native Canvas presentation on a single composed output. Window
//! positions remain world coordinates. The same projected scene edges drive
//! scanout and inverse Wayland input; shell/layer/lock leaves stay fixed.
const std = @import("std");
const c = @import("native_scene");
const camera = @import("camera.zig");
const isWindow = @import("native_surface_role.zig").isWindow;
const wl = @import("native_resource.zig");
const Server = c.struct_server;
const Surface = c.struct_surface;
const Box = c.struct_rediwm_snap;
const f = @import("native_output_math.zig");

pub export fn desktop_canvas_available(raw: *anyopaque) bool {
    const server: *Server = @ptrCast(@alignCast(raw));
    if (server.head_count != 1 or server.backend == null or server.backend.*.single_nested_output) return false;
    // The independent scene build has no desktop options module. The
    // generated scene bindings identify the renderer without coupling it
    // to the full desktop build graph.
    if (!@hasDecl(c, "gles_start") and !@hasDecl(c, "vulkan_start")) return true;
    if (@hasDecl(c, "gles_start") or @hasDecl(c, "vulkan_start")) {
        // Qualify the actual offscreen GPU composition path, which reads
        // back into CPU scanout. Direct client/overlay/primary GPU planes
        // remain out of scope even if a particular transaction would compose.
        // Keep rotated, fractional/high-scale, and HDR outputs unqualified.
        if (server.graphics == null or server.heads[0].mode.scale != c.SCALE_UNIT or
            server.heads[0].mode.transform != c.WL_OUTPUT_TRANSFORM_NORMAL or server.heads[0].hdr_white != 0) return false;
        const composed = server.backend.*.canvas_composed_only orelse return false;
        return composed(server);
    }
    return false;
}

pub export fn desktop_layout_canvas(raw: *anyopaque) bool {
    const server: *Server = @ptrCast(@alignCast(raw));
    return server.canvas_requested and desktop_canvas_available(raw);
}

pub export fn desktop_layout_set_canvas(raw: *anyopaque) void {
    const server: *Server = @ptrCast(@alignCast(raw));
    if (server.canvas_requested) return;
    if (server.cancel_native_navigation) |cancel| cancel(server.direct_input_owner);
    server.automatic_layout = false;
    server.automatic_scrolling = false;
    server.canvas_requested = true;
    reset(server);
    @import("native_state_note.zig").changed(server);
}

pub fn leave(server: *Server) void {
    // A fixed-mode desktop must not strand windows outside its only output.
    // Keep visible positions; rescue only a group whose owner is fully out.
    if (server.canvas_requested and server.head_count == 1) {
        const area = f.usableArea(server, &server.heads[0]);
        var roots = wl.Surfaces.init(&server.surfaces);
        while (roots.next()) |root| {
            if (root.map_id == 0 or root.owner != null or root.top == null or root.fullscreen or root.maximized or root.tile != 0) continue;
            const box = c.window_bounds(root);
            if (@as(i64, box.x) < @as(i64, area.x) + area.width and @as(i64, box.x) + box.width > area.x and
                @as(i64, box.y) < @as(i64, area.y) + area.height and @as(i64, box.y) + box.height > area.y) continue;
            const x = std.math.clamp(@as(i64, box.x), area.x, @as(i64, area.x) + @max(0, area.width - box.width));
            const y = std.math.clamp(@as(i64, box.y), area.y, @as(i64, area.y) + @max(0, area.height - box.height));
            var members = wl.Surfaces.init(&server.surfaces);
            while (members.next()) |member| {
                if (member.map_id == 0 or @import("native_workspace.zig").owner(member) != root) continue;
                const node = &member.tree.*.node;
                c.rediwm_node_set_position(node, c.rediwm_node_coordinate(node.x + x - box.x), c.rediwm_node_coordinate(node.y + y - box.y));
            }
        }
    }
    server.canvas_requested = false;
    reset(server);
}

fn reset(server: *Server) void {
    server.canvas_x = 0;
    server.canvas_y = 0;
    server.canvas_zoom = 1;
    server.canvas_index = 0;
}

fn current(server: *const Server) camera.Camera {
    return .{
        .offset_x = server.canvas_x,
        .offset_y = server.canvas_y,
        .zoom_index = server.canvas_index,
        .zoom_value = if (server.canvas_zoom > 0) server.canvas_zoom else 1,
    };
}

fn store(server: *Server, cam: camera.Camera) void {
    server.canvas_x = cam.offset_x;
    server.canvas_y = cam.offset_y;
    server.canvas_zoom = cam.zoom();
    server.canvas_index = @intCast(cam.zoom_index);
}

fn bounds(server: *const Server) camera.Bounds {
    if (server.head_count != 1) return .{};
    const head = server.heads[0].box;
    return camera.computeBounds(head.x, head.y, head.width, head.height, 1 / camera.zoomAtIndex(camera.desktop_steps.len - 1));
}

pub fn transformed(server: *const Server) bool {
    return server.canvas_requested and (server.canvas_x != 0 or server.canvas_y != 0 or
        (server.canvas_zoom > 0 and server.canvas_zoom != 1));
}

/// Fail closed for roles whose layout model is not yet qualified at a
/// nonidentity camera. A newly mapped cover, popup, X11 peer or constraint
/// resets the view before the next scene collection, not halfway through
/// painting or pointer dispatch.
fn compatible(server: *Server) bool {
    if (!desktop_layout_canvas(server) or server.locker != null or server.capture_suspended or server.drag_icon != null) return false;
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| {
        if (surface.base == null) continue;
        if (@hasDecl(c, "gles_start") or @hasDecl(c, "vulkan_start")) {
            // Actual composited CPU-backed client uploads are qualified.
            // An imported DMA-BUF has independent source lifetime/transform
            // and is not admitted at a nonidentity camera yet.
            if (surface.visual.buffer != null and surface.visual.buffer.*.image != null) {
                const image = surface.visual.buffer.*.image;
                const imported = if (@hasDecl(c, "gles_start")) @import("native_gles_image.zig").attachment(image) else @import("native_vulkan_draw.zig").attachment(image);
                if (imported) |texture| {
                    if (texture.buffer != null) return false;
                }
            }
        }
        if (surface.constraint != null or surface.popup.parent != null or (surface.ime_role and surface.ime_visible)) return false;
        if (surface.xwindow != null and surface.visual.buffer != null and surface.visual.buffer.*.image != null) return false;
        if (surface.map_id != 0 and (surface.maximized or surface.fullscreen or surface.tile != 0)) return false;
    }
    return true;
}

pub fn prepareWindow(server: *Server, surface: *Surface, can_zoom: *?bool) void {
    if (can_zoom.* == null) can_zoom.* = windowZoomAvailable(server) and compatible(server);
    if (!can_zoom.*.? or !@import("native_window_management.zig").independent(surface)) {
        surface.window_zoom = 0;
        c.desktop_windows_changed(server);
    }
}

pub fn prepare(server: *Server) void {
    if (!transformed(server)) return;
    if (!compatible(server)) return reset(server);
    var cam = current(server);
    cam.clamp(bounds(server));
    store(server, cam);
}

pub fn data(server: *Server) @import("ipc/protocol.zig").CameraData {
    if (!desktop_layout_canvas(server)) return .{ .x = 0, .y = 0, .max_x = 0, .max_y = 0 };
    const cam = current(server);
    const offset = camera.appliedOffset(cam);
    const area = bounds(server);
    return .{
        .x = offset.x,
        .y = offset.y,
        .max_x = @intFromFloat(@round(area.max_x)),
        .max_y = @intFromFloat(@round(area.max_y)),
        .zoom_percent = @intFromFloat(@round(cam.zoom() * 100)),
    };
}

fn check(server: *Server) !void {
    if (!desktop_layout_canvas(server)) return error.Unsupported;
    const seat = server.seat orelse return error.Unavailable;
    if (!@import("native_seat_windows.zig").ipcReady(seat) or c.touch_active(&seat.*.touch)) return error.Busy;
    if (!compatible(server)) return error.Unavailable;
}

fn changed(server: *Server) void {
    c.repaint(server);
    @import("native_state_note.zig").changed(server);
}

pub fn pan(server: *Server, x: f64, y: f64) !void {
    try check(server);
    if (!std.math.isFinite(x) or !std.math.isFinite(y)) return error.InvalidRequest;
    var cam = current(server);
    cam.offset_x = x;
    cam.offset_y = y;
    cam.clamp(bounds(server));
    store(server, cam);
    changed(server);
}

pub const Offset = struct { x: f64, y: f64, zoom: f64 };

pub fn swipeOffset(server: *Server) ?Offset {
    check(server) catch return null;
    const cam = current(server);
    return .{ .x = cam.offset_x, .y = cam.offset_y, .zoom = cam.zoom() };
}

/// Continuous pinch uses the Classic camera model: the world coordinate
/// beneath the pointer at begin stays under that original anchor. Gesture
/// scale is absolute relative to begin, never multiplied cumulatively.
pub const Pinch = struct {
    start: camera.Camera,
    last: camera.Camera,
    anchor: camera.Vec,
    world: camera.Vec,
    steps: camera.DesktopSteps,

    pub fn begin(server: *Server, anchor: camera.Vec) ?Pinch {
        check(server) catch return null;
        const cam = current(server);
        return .{ .start = cam, .last = cam, .anchor = anchor, .world = cam.toWorld(bounds(server), anchor.x, anchor.y), .steps = camera.desktop_steps };
    }

    fn matches(self: Pinch, server: *Server) bool {
        return std.meta.eql(current(server), self.last);
    }

    pub fn usable(self: Pinch, server: *Server) bool {
        check(server) catch return false;
        return self.matches(server) and std.mem.eql(u8, self.steps.items(), camera.desktop_steps.items());
    }

    pub fn update(self: *Pinch, server: *Server, scale: f64) bool {
        if (!std.math.isFinite(scale) or scale <= 0 or !self.usable(server)) return false;
        const zoom_value = camera.clampZoom(self.start.zoom() * scale);
        var cam = self.last;
        cam.zoom_index = camera.nearestIndex(zoom_value);
        cam.placeZoom(bounds(server), zoom_value, self.world, self.anchor);
        store(server, cam);
        self.last = current(server);
        changed(server);
        return true;
    }

    pub fn finish(self: Pinch, server: *Server, canceled: bool) bool {
        if (!self.usable(server)) return false;
        var cam = if (canceled) self.start else self.last;
        if (!canceled) {
            cam.zoom_index = camera.nearestIndex(cam.zoom());
            cam.placeZoom(bounds(server), camera.zoomAtIndex(cam.zoom_index), self.world, self.anchor);
        }
        cam.clamp(bounds(server));
        store(server, cam);
        changed(server);
        return true;
    }

    /// A topology/mode/input reset can retire the lease while the scene is
    /// being rebuilt. Settle only the last camera we own; do not reenter
    /// layout or undo another command. Lock/incompatible states reset in
    /// prepare() before any projection can be published.
    pub fn abandon(self: Pinch, server: *Server, redraw: bool) void {
        if (!self.matches(server)) return;
        if (!compatible(server)) {
            reset(server);
            return;
        }
        var cam = current(server);
        cam.setZoom(bounds(server), camera.nearestIndex(cam.zoom()), self.anchor);
        store(server, cam);
        if (redraw) changed(server);
    }
};

pub fn retireNavigation(raw: *anyopaque) bool {
    const server: *Server = @ptrCast(@alignCast(raw));
    const before = current(server);
    if (server.cancel_native_navigation) |cancel| cancel(server.direct_input_owner);
    return !std.meta.eql(before, current(server));
}

pub fn shortcut(server: *Server, code: c_int) bool {
    check(server) catch return false;
    const cam = current(server);
    const area = bounds(server);
    switch (code) {
        c.SHORTCUT_CAMERA_PAN_LEFT => pan(server, cam.offset_x - area.width / cam.zoom(), cam.offset_y) catch return false,
        c.SHORTCUT_CAMERA_PAN_RIGHT => pan(server, cam.offset_x + area.width / cam.zoom(), cam.offset_y) catch return false,
        c.SHORTCUT_CAMERA_PAN_UP => pan(server, cam.offset_x, cam.offset_y - area.height / cam.zoom()) catch return false,
        c.SHORTCUT_CAMERA_PAN_DOWN => pan(server, cam.offset_x, cam.offset_y + area.height / cam.zoom()) catch return false,
        c.SHORTCUT_CAMERA_ZOOM_IN, c.SHORTCUT_CAMERA_ZOOM_OUT => {
            const index = if (code == c.SHORTCUT_CAMERA_ZOOM_IN) cam.zoom_index -| 1 else @min(cam.zoom_index + 1, camera.desktop_steps.len - 1);
            zoom(server, camera.desktop_steps.items()[index]) catch return false;
        },
        c.SHORTCUT_CAMERA_RESET => resetForClient(server) catch return false,
        else => return false,
    }
    return true;
}

pub fn zoom(server: *Server, percent: u8) !void {
    try check(server);
    const index = std.mem.indexOfScalar(u8, camera.desktop_steps.items(), percent) orelse return error.InvalidRequest;
    const seat = server.seat;
    const area = bounds(server);
    const point: camera.Vec = if (seat != null and seat.*.inside) .{
        .x = c.wl_fixed_to_double(seat.*.x),
        .y = c.wl_fixed_to_double(seat.*.y),
    } else .{ .x = area.origin_x + area.width / 2, .y = area.origin_y + area.height / 2 };
    var cam = current(server);
    cam.setZoom(area, index, point);
    store(server, cam);
    changed(server);
}

pub fn resetForClient(server: *Server) !void {
    if (!desktop_layout_canvas(server)) return error.Unsupported;
    const seat = server.seat orelse return error.Unavailable;
    if (!@import("native_seat_windows.zig").ipcReady(seat) or c.touch_active(&seat.*.touch)) return error.Busy;
    reset(server);
    changed(server);
}

pub fn windowZoomAvailable(server: *Server) bool {
    if (@hasDecl(c, "gles_start") or @hasDecl(c, "vulkan_start")) return false;
    return desktop_canvas_available(server) and server.heads[0].mode.scale == c.SCALE_UNIT and
        server.heads[0].mode.transform == c.WL_OUTPUT_TRANSFORM_NORMAL and server.heads[0].hdr_white == 0;
}

fn windowScale(surface: *Surface) f64 {
    return if (surface.window_zoom == 0) 1 else @as(f64, @floatFromInt(surface.window_zoom)) / 100;
}

fn anchored(start: i32, anchor: f64, ratio: f64, origin_px: i32, length: i32, size: i32) i32 {
    const next: i64 = @intFromFloat(@round(anchor + (@as(f64, @floatFromInt(start)) - anchor) * ratio));
    return c.rediwm_node_coordinate(std.math.clamp(next, @as(i64, origin_px), @as(i64, origin_px) + @max(0, length - size)));
}

pub fn zoomWindow(server: *Server, surface: *Surface, percent: u8) !void {
    try check(server);
    if (retireNavigation(server)) c.repaint(server);
    const world = worldBox(server) orelse return error.Unsupported;
    const box = c.window_bounds(surface);
    const seat = server.seat;
    const point = if (seat.*.inside)
        current(server).toWorld(bounds(server), c.wl_fixed_to_double(seat.*.x), c.wl_fixed_to_double(seat.*.y))
    else
        camera.Vec{ .x = @floatFromInt(box.x), .y = @floatFromInt(box.y) };
    const ratio = @as(f64, @floatFromInt(percent)) / 100 / windowScale(surface);
    if (ratio == 1) return;
    var placed = box;
    placed.x = anchored(box.x, point.x, ratio, world.x, world.width, box.width);
    placed.y = anchored(box.y, point.y, ratio, world.y, world.height, box.height);
    server.window_undo = .{};
    surface.window_zoom = if (percent == 100) 0 else percent;
    @import("native_window_management.zig").position(surface, placed);
    c.desktop_windows_changed(server);
    changed(server);
}

pub fn transform(server: *Server, root: ?*Surface) c.struct_rediwm_xform {
    const identity: c.struct_rediwm_xform = .{ .scale = 1 };
    const owner = root orelse return identity;
    if ((!transformed(server) and owner.window_zoom == 0) or !isWindow(owner) or !desktop_layout_canvas(server)) return identity;
    const cam = current(server);
    const area = bounds(server);
    const camera_transform = c.rediwm_xform_camera(cam.zoom(), cam.offset_x, cam.offset_y, area.origin_x, area.origin_y);
    if (owner.window_zoom == 0) return camera_transform;
    const box = c.window_bounds(owner);
    return c.rediwm_xform_scale_about(camera_transform, windowScale(owner), box.x, box.y);
}

pub fn displayBox(surface: *Surface, box: Box) Box {
    const xf = transform(surface.server, if (surface.root != null) surface.root else surface);
    return c.rediwm_edges_snap(c.rediwm_xform_rect(xf, box.x, box.y, box.width, box.height));
}

pub fn scaleFor(surface: *Surface) f64 {
    return transform(surface.server, if (surface.root != null) surface.root else surface).scale;
}

/// A newly opened XDG client belongs at the visible world origin, not off
/// screen at the output's pre-camera layout origin.
pub fn origin(server: *Server, x: i32, y: i32) camera.Vec {
    if (!transformed(server)) return .{ .x = @floatFromInt(x), .y = @floatFromInt(y) };
    return current(server).toWorld(bounds(server), @floatFromInt(x), @floatFromInt(y));
}

/// Expanded finite world limits for semantic movement. Windows retain their
/// integral world geometry and remain recoverable through the camera.
pub fn worldBox(server: *Server) ?Box {
    if (!desktop_layout_canvas(server)) return null;
    const area = bounds(server);
    return .{
        .x = @intFromFloat(@round(area.origin_x - area.max_x)),
        .y = @intFromFloat(@round(area.origin_y - area.max_y)),
        .width = @intFromFloat(@round(area.width + 2 * area.max_x)),
        .height = @intFromFloat(@round(area.height + 2 * area.max_y)),
    };
}

/// User focus, not every repaint, reveals a hidden window with shared camera
/// policy. Panning an already-focused window away is otherwise allowed.
pub fn revealWindow(server: *Server, surface: *Surface) void {
    if (!compatible(server) or surface.top == null) return;
    if (server.seat != null and server.seat.*.buttons != 0) return;
    const box = c.window_bounds(surface);
    const usable = f.usableArea(server, &server.heads[0]);
    const area = bounds(server);
    var cam = current(server);
    // Camera policy takes world extents. The unscaled client can overlap
    // the viewport even when every displayed pixel is outside it.
    const scale = windowScale(surface);
    const offset = camera.focusOffset(
        cam,
        area,
        .{ .x = @floatFromInt(box.x), .y = @floatFromInt(box.y) },
        .{ .x = @as(f64, @floatFromInt(box.width)) * scale, .y = @as(f64, @floatFromInt(box.height)) * scale },
        .{ .x = @floatFromInt(usable.x), .y = @floatFromInt(usable.y) },
        .{ .x = @floatFromInt(usable.width), .y = @floatFromInt(usable.height) },
        .mostly_visible,
    ) orelse return;
    cam.offset_x = offset.x;
    cam.offset_y = offset.y;
    store(server, cam);
}
