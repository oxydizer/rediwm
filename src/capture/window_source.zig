//! A per-request, compositor-owned `ext_image_capture_source_v1` that
//! renders only `Toplevel.content_tree`'s own subtree, independent of
//! whatever else is compositing on top of it in the live scene.
//!
//! This exists because `wlr_ext_image_capture_source_v1_create_with_scene_node`
//! (the wlroots 0.20 helper `manager.zig` tried first) does not provide that
//! isolation in practice: empirically, via a real two-window protocol test
//! (`run_window_occlusion_case` in tests/capture.py), a capture of a window
//! sitting *underneath* another one returned the occluding window's pixels,
//! not its own. The helper's synthetic render target is never registered
//! with this compositor's backend (`Server.newOutput` never sees it, so
//! it isn't our own scene-attachment logic at fault) — it appears to
//! composite the live scene at the node's on-screen position rather than
//! rendering the node's subtree in isolation. That directly fails
//! docs/screen-sharing.md's "Occlusion and camera pan must not reveal
//! another window or crop the chosen one," which for a screen-sharing
//! feature is a real content-leak risk, not a cosmetic bug.
//!
//! The owned source adapter stays small on purpose: no
//! general transform stack, no damage tracking, no output attachment —
//! just `wlr_scene_node_for_each_buffer` (the primitive wlroots itself
//! documents for screen recorders that need exactly this) walked into an
//! owned swapchain buffer once per `request_frame`.
const std = @import("std");
const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");
const sn = @import("../node.zig");
const col = @import("../color.zig");
const pixman = @import("pixman");
const explicit_sync = @import("../explicit_sync.zig");

const OutputRenderer = @import("../scene_output.zig").Renderer;
const Output = @import("../Output.zig");
const Toplevel = @import("../Toplevel.zig");
const gpa = @import("../main.zig").gpa;

const log = std.log.scoped(.capture);
const chrome = @import("../chrome.zig");
const raster = @import("window_raster.zig");
const Server = @import("../Server.zig");

const DRM_FORMAT_ARGB8888: u32 = 0x34325241;

/// The window's rounded shape in capture pixels (see `chrome.shapes`
/// and scene_pass.h). The capture is of the client alone, so the shape only
/// matters where it cuts the client: its two bottom corners, which stay
/// transparent here as they are on screen.
/// Mirrors `struct rediwm_pass_shape` field for field: the C side reads all of it.
const PassShape = extern struct {
    box: wlr.Box,
    radii: [4]f32,
    cloth_edge: [4]f32 = @splat(0),
    liquid: [4][4]f32 = @splat(@splat(0)),
    poly_count: c_int = 0,
    poly: [16][2]f32 = @splat(.{ 0, 0 }),
    sector: @import("../scene_sector.zig").Device = .{},
    sector_texture_height: f32 = 0,
    sector_texture_flip: f32 = 0,
    sector_texture_transform: c_int = 0,
    sector_texture_rect: [4]f32 = @splat(0),
    border: f32 = 0,
    border_color: [4]f32 = @splat(0),
    glow_center: [2]f32 = .{ 0, 0 },
    glow_radius: f32 = 0,
    glow_depth: f32 = 0,
    glow_color: [4]f32 = @splat(0),
};
extern fn rediwm_scene_pass_set_source(pass: *wlr.RenderPass, buffer: ?*const sn.Buffer) void;
extern fn rediwm_scene_pass_add_texture_shaped(pass: *wlr.RenderPass, options: *const wlr.RenderPass.TextureOptions, shape: *const PassShape) void;

pub const WindowCaptureSource = struct {
    base: wlr.ExtImageCaptureSourceV1,
    manager: *@import("manager.zig").Manager,
    /// Stable id, not a live `*Toplevel`: resolved back through
    /// `Server.findToplevelById` on every render, so this struct's
    /// lifetime never depends on the toplevel outliving it.
    window_id: u64,
    /// `&toplevel.content_tree.node` — the capture root. Never
    /// `frame_tree`/`shadow_tree`: docs/screen-sharing.md's "Separate
    /// monitor and window semantics" excludes server decorations, shadows,
    /// and backdrop glass, which can sample unrelated windows.
    content_node: *sn.Node,
    constraints_update: wl.Listener(void) = .init(offerOpaqueFormat),
    node_destroy: wl.Listener(void) = .init(handleNodeDestroy),
    descriptor_destroy: wl.Listener(*wl.Resource) = .init(handleDescriptorDestroy),
    active_sessions: usize = 0,

    swapchain: ?*wlr.Swapchain = null,
    swap_width: c_int = 0,
    swap_height: c_int = 0,
    constraints_set: bool = false,
    /// Borrowed for the synchronous frame signal. Null reports a failed render.
    frame_buffer: ?*wlr.Buffer = null,

    link: wl.list.Link = undefined,

    const impl: wlr.ExtImageCaptureSourceV1.Interface = .{
        .start = start,
        .stop = stop,
        .request_frame = requestFrame,
        .copy_frame = copyFrame,
        .get_pointer_cursor = null,
    };

    pub fn create(manager: *@import("manager.zig").Manager, toplevel: *Toplevel, request: *wlr.ExtForeignToplevelImageCaptureSourceManagerV1.Request) !void {
        const self = try gpa.create(WindowCaptureSource);
        errdefer gpa.destroy(self);
        self.* = .{
            .base = undefined,
            .manager = manager,
            .window_id = toplevel.id,
            .content_node = &toplevel.content_tree.node,
        };
        self.base.init(&impl);
        errdefer self.base.finish();
        if (!request.accept(&self.base)) return error.SourceNotAccepted;
        // Each request owns one descriptor, which can outlive or precede any
        // number of sessions. A session also survives its descriptor.
        self.base.resources.first().?.addDestroyListener(&self.descriptor_destroy);
        // Run before the session listeners, including on resize.
        self.base.events.constraints_update.add(&self.constraints_update);
        toplevel.content_tree.node.events.destroy.add(&self.node_destroy);
        manager.window_sources.prepend(self);
    }

    // xdg-desktop-portal-wlr can negotiate an opaque PipeWire stream
    // from an alpha format. Its SHM destination then needs that exact
    // fourcc in the constraints too. Keep alpha first for transparent views.
    fn offerOpaqueFormat(listener: *wl.Listener(void)) void {
        const self: *WindowCaptureSource = @fieldParentPtr("constraints_update", listener);
        const source = &self.base;
        if (source.shm_formats_len != 1) return;
        const formats = source.shm_formats orelse return;
        const opaque_format: u32 = switch (formats[0]) {
            DRM_FORMAT_ARGB8888 => 0x34325258, // DRM_FORMAT_XRGB8888
            0x34324241 => 0x34324258, // DRM_FORMAT_ABGR8888 to DRM_FORMAT_XBGR8888
            else => return,
        };
        const supported = self.manager.server.renderer.getTextureFormats(@backingInt(wlr.BufferCap.data_ptr)) orelse return;
        if (supported.get(opaque_format) == null) return;
        // wlroots allocates this array with calloc and frees it on the
        // next constraints update or when the source is finished.
        const pair: [*]u32 = @ptrCast(@alignCast(std.c.realloc(formats, 2 * @sizeOf(u32)) orelse return));
        pair[1] = opaque_format;
        source.shm_formats = pair;
        source.shm_formats_len = 2;
    }

    fn handleDescriptorDestroy(listener: *wl.Listener(*wl.Resource), _: *wl.Resource) void {
        const self: *WindowCaptureSource = @fieldParentPtr("descriptor_destroy", listener);
        listener.link.remove();
        listener.link.init();
        if (self.active_sessions == 0) self.manager.scheduleWindowCollection();
    }

    fn start(source: *wlr.ExtImageCaptureSourceV1, _: bool) callconv(.c) void {
        const self: *WindowCaptureSource = @fieldParentPtr("base", source);
        self.active_sessions += 1;
        const geom = self.geometry() orelse return;
        // wlroots calls start before it sends this session's initial constraints.
        self.prepareSwapchain(geom) catch |err| {
            log.warn("window capture source (window {d}): setup failed: {}", .{ self.window_id, err });
        };
    }

    fn stop(source: *wlr.ExtImageCaptureSourceV1) callconv(.c) void {
        const self: *WindowCaptureSource = @fieldParentPtr("base", source);
        self.active_sessions -= 1;
        if (self.active_sessions == 0) {
            self.releaseSwapchain();
            if (self.base.resources.empty()) self.manager.scheduleWindowCollection();
        }
    }

    fn releaseSwapchain(self: *WindowCaptureSource) void {
        if (self.swapchain) |swapchain| swapchain.destroy();
        self.swapchain = null;
        self.constraints_set = false;
    }

    fn handleNodeDestroy(listener: *wl.Listener(void)) void {
        const self: *WindowCaptureSource = @fieldParentPtr("node_destroy", listener);
        self.destroy();
    }

    /// Tears itself down when the window closes. `base.finish()` emits
    /// `events.destroy` itself (the stage-0 spike's gotcha note — listeners
    /// on a source's `destroy`/`constraints_update` must be gone before
    /// `finish()`'s own list teardown runs — implies as much); the core
    /// ext-image-copy-capture session machinery listens for that internally
    /// and sends any live client a graceful `stopped` event, no forced
    /// disconnect needed for this path (unlike minimizing, which hides the
    /// frame without destroying anything and so still needs
    /// `Manager.stopForWindow`'s hard fallback — see `Toplevel.minimize`).
    pub fn destroy(self: *WindowCaptureSource) void {
        self.constraints_update.link.remove();
        self.node_destroy.link.remove();
        self.descriptor_destroy.link.remove();
        self.link.remove();
        self.base.finish();
        self.releaseSwapchain();
        gpa.destroy(self);
    }

    const Geometry = struct { x: i32, y: i32, width: i32, height: i32 };

    /// The window's own logical content box (xdg_surface geometry), in
    /// content_tree-local coordinates. Popups/subsurfaces overflowing this
    /// box are cropped by the destination buffer's own size for now — a
    /// documented v1 simplification, matching the plan's allowance that
    /// "a documented 1x logical raster is acceptable" before promising
    /// full popup-bounds correctness.
    fn geometry(self: *WindowCaptureSource) ?Geometry {
        const toplevel = self.manager.server.findToplevelById(self.window_id) orelse return null;
        return geometryFor(toplevel);
    }

    fn geometryFor(toplevel: *Toplevel) ?Geometry {
        const box = toplevel.clientSurfaceGeometry();
        if (box.width <= 0 or box.height <= 0) return null;
        return .{ .x = box.x, .y = box.y, .width = box.width, .height = box.height };
    }

    fn requestFrame(source: *wlr.ExtImageCaptureSourceV1, schedule_frame: bool) callconv(.c) void {
        // v1: always render immediately. Real damage-driven scheduling
        // (docs/screen-sharing.md's "demand/damage-driven
        // capture") is a stage-4 reliability concern, not a stage-3
        // correctness one; this is simple and correct, just not maximally
        // efficient against a fast-polling consumer.
        _ = schedule_frame;
        const self: *WindowCaptureSource = @fieldParentPtr("base", source);
        self.renderFrame() catch |err| {
            log.warn("window capture source (window {d}): render failed: {}", .{ self.window_id, err });
            // Finish outstanding frame requests so a session can request another.
            self.emitFrame(@max(1, self.base.width), @max(1, self.base.height));
        };
    }

    /// The frame's shape relative to the capture: the frame's origin lies up and
    /// left of the content by the content's own offset in it.
    fn frameShape(toplevel: *Toplevel, off_x: i32, off_y: i32, scale: f64) ?PassShape {
        if (!chrome.shapes) return null;
        const radius = toplevel.cornerRadius();
        const polygon = toplevel.shapePolygon(toplevel.chrome_width, toplevel.chrome_height);
        if (!toplevel.hasServerDecorations() or (radius <= 0 and polygon == null) or toplevel.chrome_width <= 0 or toplevel.chrome_height <= 0) return null;
        const content = &toplevel.content_tree.node;
        const box = raster.scaledBox(-@as(f64, @floatFromInt(content.x)) - @as(f64, @floatFromInt(off_x)), -@as(f64, @floatFromInt(content.y)) - @as(f64, @floatFromInt(off_y)), toplevel.chrome_width, toplevel.chrome_height, scale) orelse return null;
        var shape: PassShape = .{
            .box = .{ .x = box.x, .y = box.y, .width = box.width, .height = box.height },
            .radii = @splat(radius * @as(f32, @floatCast(scale))),
        };
        if (polygon) |outline| {
            shape.radii = @splat(0);
            shape.poly_count = @intCast(outline.count);
            for (outline.points[0..outline.count], 0..) |point, i| shape.poly[i] = .{ @floatCast(point[0] * scale), @floatCast(point[1] * scale) };
        }
        return shape;
    }

    const RenderCtx = struct {
        pass: *wlr.RenderPass,
        renderer: *OutputRenderer,
        read_fence: ?*explicit_sync.ReadFence,
        primaries: *const wlr.color.Primaries,
        off_x: i32,
        off_y: i32,
        shape: ?PassShape,
        scale: f64,
    };

    fn prepareSwapchain(self: *WindowCaptureSource, geom: Geometry) !void {
        const server = self.manager.server;
        if (self.swapchain == null or self.swap_width != geom.width or self.swap_height != geom.height) {
            self.releaseSwapchain();
            const format = rediwm_scene_render_format(server.renderer, DRM_FORMAT_ARGB8888) orelse return error.UnsupportedCaptureFormat;
            self.swapchain = try wlr.Swapchain.create(server.allocator, geom.width, geom.height, @constCast(format));
            self.swap_width = geom.width;
            self.swap_height = geom.height;
        }
        if (!self.constraints_set) {
            if (!self.base.setContraintsFromSwapchain(self.swapchain.?, server.renderer)) return error.BufferConstraintsFailed;
            self.constraints_set = true;
        }
    }

    fn renderFrame(self: *WindowCaptureSource) !void {
        const server = self.manager.server;
        const toplevel = server.findToplevelById(self.window_id) orelse return error.NoGeometry;
        const geom = geometryFor(toplevel) orelse return error.NoGeometry;
        try self.prepareSwapchain(geom);
        const buffer = try self.swapchain.?.acquire();
        defer buffer.unlock();
        try renderContent(server, toplevel, buffer, geom, .{ .x = 0, .y = 0, .width = geom.width, .height = geom.height }, 1);
        self.frame_buffer = buffer;
        defer self.frame_buffer = null;
        self.emitFrame(@intCast(geom.width), @intCast(geom.height));
    }

    /// The screenshot and protocol paths share the exact same subtree and
    /// explicit-sync handling. Only the destination raster density differs.
    fn renderContent(server: *Server, toplevel: *Toplevel, buffer: *wlr.Buffer, geom: Geometry, box: raster.Box, scale: f64) !void {
        // The window may be hidden or culled, so no output render covers
        // explicit-sync buffers this pass reads; it signals its own release.
        var pass_options: wlr.Renderer.BufferPassOptions = .{};
        explicit_sync.ReadFence.begin(server.read_fence, &pass_options);
        const pass = server.beginRenderPass(buffer, &pass_options) catch |err| {
            explicit_sync.ReadFence.end(server.read_fence, false);
            return err;
        };

        // Clear to transparent first: areas the window's own buffers don't
        // cover (e.g. while resizing) must not show stale content from a
        // previous, differently-shaped render into a reused swapchain slot.
        pass.addRect(&.{
            .box = .{ .x = 0, .y = 0, .width = box.width, .height = box.height },
            .color = col.Premul.transparent.renderColor(),
            .clip = null,
            .blend_mode = .none,
        });

        var primaries: wlr.color.Primaries = undefined;
        wlr.color.primariesFromNamed(&primaries, .srgb);
        var ctx: RenderCtx = .{
            .pass = pass,
            .renderer = server.output_renderer,
            .read_fence = server.read_fence,
            .primaries = &primaries,
            .off_x = geom.x,
            .off_y = geom.y,
            .shape = frameShape(toplevel, geom.x, geom.y, scale),
            .scale = scale,
        };
        // Every buffer of the subtree, bottom to top: a shell window's own, then the
        // clients' surfaces.
        toplevel.content_tree.node.forEachBuffer(*RenderCtx, renderOwnBuffer, &ctx);

        const submitted = pass.submit();
        explicit_sync.ReadFence.end(server.read_fence, submitted);
        if (!submitted) return error.RenderFailed;
    }

    fn emitFrame(self: *WindowCaptureSource, width: u32, height: u32) void {
        var damage: pixman.Region32 = undefined;
        damage.initRect(0, 0, width, height);
        defer damage.deinit();
        var frame_event: wlr.ExtImageCaptureSourceV1.event.Frame = .{ .damage = &damage };
        self.base.events.frame.emit(&frame_event);
    }

    /// `wlr_scene_node_for_each_buffer` gives `sx`/`sy` relative to the
    /// node we started from (`content_node`), already accounting for every
    /// ancestor's position up to (not including) it — exactly the "render
    /// only this subtree" primitive wlroots documents for screen recorders.
    /// Only enabled/visible buffers are visited, matching how the compositor
    /// already relies on `setEnabled(false)` to hide nodes from real output
    /// rendering elsewhere (e.g. `screenshot/capture.zig`'s isolation mode).
    fn renderOwnBuffer(buffer: *sn.Buffer, sx: c_int, sy: c_int, ctx: *RenderCtx) void {
        renderNodeBuffer(buffer, if (buffer.surface) |scene_surface| scene_surface.surface else null, sx, sy, ctx);
    }

    fn renderNodeBuffer(scene_buffer: *sn.Buffer, surface: ?*wlr.Surface, sx: c_int, sy: c_int, ctx: *RenderCtx) void {
        const box = raster.scaledBox(@as(f64, @floatFromInt(sx)) - @as(f64, @floatFromInt(ctx.off_x)), @as(f64, @floatFromInt(sy)) - @as(f64, @floatFromInt(ctx.off_y)), scene_buffer.dst_width, scene_buffer.dst_height, ctx.scale) orelse return;
        const texture = ctx.renderer.bufferTexture(scene_buffer) orelse return;
        if (surface) |client| explicit_sync.ReadFence.note(ctx.read_fence, client);

        var alpha = scene_buffer.inheritedOpacity() * scene_buffer.alpha_multiplier;
        var luminance_multiplier: f32 = 1.0;
        const options: wlr.RenderPass.TextureOptions = .{
            .texture = texture,
            .src_box = scene_buffer.src_box,
            .dst_box = .{
                .x = box.x,
                .y = box.y,
                .width = box.width,
                .height = box.height,
            },
            .alpha = &alpha,
            .clip = null,
            .transform = scene_buffer.transform,
            .filter_mode = scene_buffer.filter_mode,
            .blend_mode = .premultiplied,
            .transfer_function = .srgb,
            .primaries = ctx.primaries,
            .color_encoding = .none,
            .color_range = .full,
            .luminance_multiplier = &luminance_multiplier,
            .wait_timeline = scene_buffer.wait_timeline,
            .wait_point = scene_buffer.wait_point,
        };
        rediwm_scene_pass_set_source(ctx.pass, scene_buffer);
        defer rediwm_scene_pass_set_source(ctx.pass, null);
        if (ctx.shape) |*shape| {
            rediwm_scene_pass_add_texture_shaped(ctx.pass, &options, shape);
        } else {
            ctx.pass.addTexture(&options);
        }
    }

    fn copyFrame(
        source: *wlr.ExtImageCaptureSourceV1,
        dst_frame: *wlr.ExtImageCopyCaptureFrameV1,
        frame_event: *wlr.ExtImageCaptureSourceV1.event.Frame,
    ) callconv(.c) void {
        _ = frame_event;
        const self: *WindowCaptureSource = @fieldParentPtr("base", source);
        const buf = self.frame_buffer orelse return dst_frame.fail(.unknown);
        // A failed copy reports failure and destroys the frame inside wlroots.
        if (!dst_frame.copyBuffer(buf, self.manager.server.renderer)) return;
        var now = Output.timestamp();
        dst_frame.ready(.normal, &now);
    }
};

/// A one-shot raster of only the chosen client's content (no compositor
/// chrome, shadow, glass or other windows). Owned by the PNG worker after
/// return; no displayed output frames or protocol sessions are changed.
pub const ScreenshotPixels = struct { pixels: []u32, width: u32, height: u32 };

pub fn screenshotPixels(allocator: std.mem.Allocator, server: *Server, toplevel: *Toplevel, scale: f64) !ScreenshotPixels {
    const geom = WindowCaptureSource.geometryFor(toplevel) orelse return error.NoGeometry;
    const box = raster.dimensions(geom.width, geom.height, scale) orelse return error.InvalidDimensions;
    const format = rediwm_scene_render_format(server.renderer, DRM_FORMAT_ARGB8888) orelse return error.UnsupportedCaptureFormat;
    const swapchain = try wlr.Swapchain.create(server.allocator, box.width, box.height, @constCast(format));
    defer swapchain.destroy();
    const buffer = try swapchain.acquire();
    defer buffer.unlock();
    try WindowCaptureSource.renderContent(server, toplevel, buffer, geom, box, scale);

    const texture = wlr.Texture.fromBuffer(server.renderer, buffer) orelse return error.NoTexture;
    defer texture.destroy();
    const width: u32 = @intCast(box.width);
    const height: u32 = @intCast(box.height);
    const pixels = try allocator.alloc(u32, @as(usize, width) * height);
    errdefer allocator.free(pixels);
    var options: wlr.Texture.ReadPixelsOptions = .{
        .data = pixels.ptr,
        .format = DRM_FORMAT_ARGB8888,
        .stride = width * 4,
        .dst_x = 0,
        .dst_y = 0,
        .src_box = .{ .x = 0, .y = 0, .width = box.width, .height = box.height },
    };
    if (!texture.readPixels(&options)) return error.ReadFailed;
    return .{ .pixels = pixels, .width = width, .height = height };
}

extern fn rediwm_scene_render_format(renderer: *wlr.Renderer, format: u32) ?*const wlr.DrmFormat;
