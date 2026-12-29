// EGL owns a private offscreen context in the opt-in native executable.
// Nested output can render into a parent-imported texture instead of
// reading pixels back.
const std = @import("std");
const builtin = @import("builtin");
const c = @import("native_scene");
const mapping = @import("native_texture_mapping.zig");
const frame_clip = @import("native_frame_clip.zig");
const backdrop = @import("native_backdrop.zig");
const timing = @import("native_gles_timing.zig");
const upload_probe = @import("native_upload_probe.zig");
const retired = @import("native_gles_retired.zig");
const images = @import("native_gles_image.zig");
const readPixels = @import("native_gles_read.zig").readPixels;
const alloc = std.heap.c_allocator;
const Server = c.struct_server;
const Program = c.struct_program;
const Draw = c.struct_scene_draw;
const Box = c.struct_rediwm_snap;
const Head = c.struct_output_head;

pub const Graphics = struct {
    display: c.EGLDisplay = null,
    context: c.EGLContext = null,
    pbuffer: c.EGLSurface = null,
    create: c.PFNEGLCREATEIMAGEKHRPROC = null,
    destroy: c.PFNEGLDESTROYIMAGEKHRPROC = null,
    bind: c.PFNGLEGLIMAGETARGETTEXTURE2DOESPROC = null,
    export_fence: c.PFNEGLDUPNATIVEFENCEFDANDROIDPROC = null,
    formats: ?*c.struct_dma_formats = null,
    shaped: Program = .{},
    converted: Program = .{},
    linear: Program = .{},
    linear_color: Program = .{},
    sectors: [4]Program = @splat(.{}),
    encode: Program = .{},
    // The texture that `drawArea` draws into, and the two a blur goes through.
    scene: c.GLuint = 0,
    blur: Program = .{},
    blur_failed: bool = false,
    blurred: [2]c.GLuint = @splat(0),
    blur_width: c_int = 0,
    blur_height: c_int = 0,
    blur_linear: bool = false,
    linear_texture: c.GLuint = 0,
    linear_width: c_int = 0,
    linear_height: c_int = 0,
    // Nonzero only while drawing an HDR frame.
    hdr_white: f32 = 0,
    framebuffer: c.GLuint = 0,
    color: c.GLuint = 0,
    width: c_int = 0,
    height: c_int = 0,
    readback: []u32 = &.{},
    disabled: bool = false,
    pack_rows: bool = false,
    read_bgra: bool = false,
    resize_timer: ?timing.Timer = null,
    uploads: ?upload_probe.Stats = null,
    // Only fence-published passes collect inputs. The event loop cannot
    // replace a view during a pass; the fence publication then takes refs.
    sampled: std.ArrayList(*c.pixman_image_t) = .empty,
    tracking_reads: bool = false,
    sampled_failed: bool = false,

    fn beginReads(self: *Graphics) void {
        self.sampled.clearRetainingCapacity();
        self.sampled_failed = false;
        self.tracking_reads = true;
    }

    fn endReads(self: *Graphics) void {
        self.tracking_reads = false;
        self.sampled.clearRetainingCapacity();
    }

    fn recordRead(self: *Graphics, image: ?*c.pixman_image_t) void {
        if (!self.tracking_reads or self.sampled_failed) return;
        const texture = images.attachment(image) orelse return;
        if (texture.buffer == null) return;
        self.sampled.append(alloc, image.?) catch {
            // Do not publish an incomplete list. The caller waits for GL.
            self.sampled_failed = true;
        };
    }

    fn beginPass(self: *Graphics, kind: timing.Kind) void {
        if (self.resize_timer) |*timer| timer.begin(kind);
    }

    fn endPass(self: *Graphics) void {
        if (self.resize_timer) |*timer| timer.end();
    }

    pub fn from(graphics: ?*c.struct_graphics) ?*Graphics {
        return @ptrCast(@alignCast(graphics));
    }

    pub fn reserve(self: *Graphics, count: usize) ?[*]u32 {
        if (count > self.readback.len) self.readback = alloc.realloc(self.readback, count) catch return null;
        return self.readback.ptr;
    }

    fn resize(self: *Graphics, width: c_int, height: c_int) bool {
        if (self.width == width and self.height == height) return true;
        c.glBindTexture(c.GL_TEXTURE_2D, self.color);
        c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGBA, width, height, 0, c.GL_RGBA, c.GL_UNSIGNED_BYTE, null);
        if (!attach(self.color)) return false;
        self.width = width;
        self.height = height;
        return true;
    }

    // Draw one view into the current target.
    fn paint(self: *Graphics, draw: *const Draw, normal_scene: bool) bool {
        const view: *const c.struct_scene_view = draw.view;
        var color: [4]f32 = undefined;
        const convert = c.color_uniforms(view, &color, self.hdr_white);
        var program = if (convert) &self.converted else &self.shaped;
        var flags: c_uint = if (convert) c.SHADER_CLIENT_COLOR else 0;
        if (self.hdr_white != 0) {
            program = if (convert) &self.linear_color else &self.linear;
            flags |= c.SHADER_LINEAR;
        }
        const shape = draw.frame_clip;
        if (frame_clip.sector(shape)) {
            const index: usize = @as(usize, @intFromBool(convert)) + 2 * @as(usize, @intFromBool(self.hdr_white != 0));
            program = &self.sectors[index];
            flags |= c.SHADER_POLY;
        }
        if (program.id == 0 and !c.scene_program_build(program, 0, c.SHADER_SHAPED, flags, false, report)) return false;
        c.glUseProgram(program.id);
        c.uniform_2f(program, program.loc.target, float(self.width), float(self.height));
        if (convert) c.uniform_4fv(program, program.loc.source_color, 1, &color);
        const image = view.buffer.*.image;
        const measure = self.uploads != null and view.surface != null and
            images.needsUpload(image);
        const inverted = images.bindClient(image) orelse {
            if (measure) self.uploads.?.failed +|= 1;
            return false;
        };
        if (measure) {
            self.uploads.?.observe(
                c.pixman_image_get_width(image),
                c.pixman_image_get_height(image),
                view.upload_predecessor and view.compared_serial != 0,
                .{ .x = view.changed_pixels.x, .y = view.changed_pixels.y, .w = view.changed_pixels.width, .h = view.changed_pixels.height },
            );
            const texture = images.attachment(image).?;
            self.uploads.?.actual_bytes +|= texture.uploaded_bytes;
            self.uploads.?.gpu_copy_bytes +|= texture.gpu_copy_bytes;
            self.uploads.?.partial += @intFromBool(texture.partial_upload);
            self.uploads.?.proofs += @intFromBool(texture.partial_proof);
            self.uploads.?.proof_failed += @intFromBool(texture.partial_proof_failed);
        }
        const corners = mapping.map(draw, inverted) orelse return false;
        // Texture storage can be shared with the retained uploader, private
        // overlay or exact-copy path. Change the filter only for a genuinely
        // resampled normal client draw, then restore the existing invariant.
        const linear = normal_scene and corners.linear_client;
        if (linear) images.clientFilter(true);
        defer if (linear) images.clientFilter(false);
        c.uniform_4fv(program, program.loc.coords, 2, &corners.uv);
        c.uniform_4fv(program, program.loc.dst, 1, &corners.dst);
        c.uniform_1f(program, program.loc.use_shape, if (frame_clip.active(shape)) 1 else 0);
        if (frame_clip.active(shape)) {
            c.uniform_2f(program, program.loc.origin, float(shape.box.x), float(shape.box.y));
            c.uniform_2f(program, program.loc.size, float(shape.box.width), float(shape.box.height));
            const radii: [4]f32 = @splat(shape.radius);
            c.uniform_4fv(program, program.loc.radii, 1, &radii);
            if (frame_clip.sector(shape)) {
                const payload = frame_clip.sectorUniforms(shape);
                c.uniform_1f(program, program.loc.npoly, -1);
                c.uniform_2fv(program, program.loc.poly, 4, &payload[0][0]);
                // No radial source warp in this flat-coverage increment.
                c.uniform_2f(program, program.loc.sector_map, 0, 1);
            }
        }
        c.uniform_1f(program, program.loc.alpha, view.item.content.opacity);
        c.uniform_1f(program, program.loc.@"opaque", if (c.pixman_image_get_format(image) == c.PIXMAN_x8r8g8b8) 1 else 0);
        self.recordRead(image);
        c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, 4);
        return true;
    }

    // The caller has attached `scene`.
    fn drawArea(self: *Graphics, server: *Server, scene: c.GLuint, wanted: Box, head: ?*const Head) bool {
        self.scene = scene;
        const area = backdrop.expand(server, wanted, head);
        c.glViewport(0, 0, self.width, self.height);
        c.glEnable(c.GL_SCISSOR_TEST);
        c.glScissor(area.x, area.y, area.width, area.height);
        c.glClearColor(0, 0, 0, 1);
        c.glClear(c.GL_COLOR_BUFFER_BIT);
        const painted = self.paintDraws(server, area, head);
        c.glDisable(c.GL_SCISSOR_TEST);
        return painted and c.glGetError() == c.GL_NO_ERROR;
    }

    fn paintDraws(self: *Graphics, server: *Server, area: Box, head: ?*const Head) bool {
        const count = server.draws.size / @sizeOf(Draw);
        if (count == 0) return true;
        const draws: [*]const Draw = @ptrCast(@alignCast(server.draws.data));
        for (draws[0..count]) |draw| {
            var local = draw;
            if (head) |output| {
                if (draw.head != output.index) continue;
                local.target.x -= output.pixels.x;
                local.target.y -= output.pixels.y;
                local.frame_clip = frame_clip.translate(draw.frame_clip, output.pixels.x, output.pixels.y);
            }
            if (!c.draw_intersects(&local, area)) continue;
            if (local.backdrop.sigma > 0) {
                const origin: Box = if (head) |output| output.pixels else .{};
                if (!self.paintBackdrop(server, &local, origin, area)) return false;
            }
            if (!self.paint(&local, true)) return false;
        }
        return true;
    }

    // A renderer that cannot blur still draws the frame. The surface paints its
    // own background once it sees that (`gpu_backdrops`).
    fn paintBackdrop(self: *Graphics, server: *const Server, draw: *const Draw, origin: Box, area: Box) bool {
        const plan = backdrop.Plan.init(server, draw, origin, .{ .width = self.width, .height = self.height }) orelse return true;
        if (self.blur_failed) return true;
        const blurred = self.takeBlur(plan, draw.backdrop.sigma);
        if (!blurred) self.blur_failed = true;
        if (!attach(self.scene)) return false;
        c.glViewport(0, 0, self.width, self.height);
        c.glScissor(area.x, area.y, area.width, area.height);
        c.glEnable(c.GL_BLEND);
        if (!blurred) return true;
        const linear = self.hdr_white != 0;
        const program = if (linear) &self.linear else &self.shaped;
        if (program.id == 0 and !c.scene_program_build(program, 0, c.SHADER_SHAPED, if (linear) c.SHADER_LINEAR else 0, false, report)) return false;
        const box = draw.target;
        c.glUseProgram(program.id);
        c.glBindTexture(c.GL_TEXTURE_2D, self.blurred[1]);
        const dst = [4]f32{ float(box.x), float(box.y), float(box.width), float(box.height) };
        const map = [4]f32{ float(box.x - plan.region.x), float(box.y - plan.region.y), 1 / float(self.blur_width), 1 / float(self.blur_height) };
        const radii: [4]f32 = @splat(frame_clip.radius(draw.backdrop.radius, box));
        c.uniform_2f(program, program.loc.target, float(self.width), float(self.height));
        c.uniform_4fv(program, program.loc.dst, 1, &dst);
        c.uniform_1f(program, program.loc.use_shape, 1);
        c.uniform_2f(program, program.loc.origin, dst[0], dst[1]);
        c.uniform_2f(program, program.loc.size, dst[2], dst[3]);
        c.uniform_4fv(program, program.loc.radii, 1, &radii);
        c.uniform_1f(program, program.loc.alpha, draw.view.*.item.content.opacity);
        c.uniform_1f(program, program.loc.saturation, draw.backdrop.saturation);
        c.uniform_4fv(program, program.loc.bmap, 1, &map);
        c.uniform_1f(program, program.loc.mode, 3);
        c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, 4);
        // Every other draw of this program is a plain texture.
        c.uniform_1f(program, program.loc.mode, 0);
        return true;
    }

    // What `scene` holds now, blurred along rows and then along columns.
    fn takeBlur(self: *Graphics, plan: backdrop.Plan, sigma: f32) bool {
        const program = &self.blur;
        if (program.id == 0 and !c.scene_program_build(program, 0, c.SHADER_BLUR, 0, false, report)) return false;
        if (!self.resizeBlur(plan.region.width, plan.region.height)) return false;
        const at: Box = .{ .x = plan.valid.x - plan.region.x, .y = plan.valid.y - plan.region.y };
        c.glDisable(c.GL_BLEND);
        c.glScissor(0, 0, plan.region.width, plan.region.height);
        c.glUseProgram(program.id);
        c.uniform_1f(program, program.loc.sigma, sigma);
        // The viewport puts the whole scene around the region, so that a
        // texel lands on its own place.
        if (!attach(self.blurred[0])) return false;
        c.glViewport(-plan.region.x, -plan.region.y, self.width, self.height);
        c.glBindTexture(c.GL_TEXTURE_2D, self.scene);
        images.sampling();
        var limits = plan.limits(plan.valid.x, plan.valid.y, self.width, self.height, false);
        c.uniform_2f(program, program.loc.src_scale, 1, 1);
        c.uniform_2f(program, program.loc.step_uv, 1 / float(self.width), 0);
        c.uniform_4fv(program, program.loc.limits, 1, &limits);
        c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, 4);
        if (!attach(self.blurred[1])) return false;
        c.glViewport(0, 0, plan.region.width, plan.region.height);
        c.glBindTexture(c.GL_TEXTURE_2D, self.blurred[0]);
        limits = plan.limits(0, at.y, self.blur_width, self.blur_height, true);
        c.uniform_2f(program, program.loc.src_scale, float(plan.region.width) / float(self.blur_width), float(plan.region.height) / float(self.blur_height));
        c.uniform_2f(program, program.loc.step_uv, 0, 1 / float(self.blur_height));
        c.uniform_4fv(program, program.loc.limits, 1, &limits);
        c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, 4);
        return true;
    }

    // Grows with the largest blur; its color format follows the scene's.
    fn resizeBlur(self: *Graphics, width: c_int, height: c_int) bool {
        const linear = self.hdr_white != 0;
        if (self.blurred[0] == 0) c.glGenTextures(2, &self.blurred);
        if (self.blur_linear == linear and self.blur_width >= width and self.blur_height >= height) return true;
        const wide = @max(self.blur_width, width);
        const high = @max(self.blur_height, height);
        self.blur_width = 0;
        self.blur_height = 0;
        const half_float = 0x140b;
        for (self.blurred) |texture| {
            c.glBindTexture(c.GL_TEXTURE_2D, texture);
            images.sampling();
            c.glTexImage2D(c.GL_TEXTURE_2D, 0, if (linear) c.GL_RGBA16F_EXT else c.GL_RGBA, wide, high, 0, c.GL_RGBA, if (linear) half_float else c.GL_UNSIGNED_BYTE, null);
        }
        if (c.glGetError() != c.GL_NO_ERROR) return false;
        self.blur_width = wide;
        self.blur_height = high;
        self.blur_linear = linear;
        return true;
    }

    fn publishFence(self: *Graphics, server: *Server, target: *const images.Image) bool {
        if (self.sampled_failed) return false;
        const export_fence = self.export_fence orelse return false;
        if (target.fd < 0) return false;
        const sync = c.eglCreateSync(self.display, c.EGL_SYNC_NATIVE_FENCE_ANDROID, null) orelse return false;
        c.glFlush();
        const fd = export_fence(self.display, sync);
        _ = c.eglDestroySync(self.display, sync);
        return c.dma_publish_sampled(server, target.fd, fd, @ptrCast(self.sampled.items.ptr), self.sampled.items.len);
    }

    // Blend in the same FP16 BT.2020 space as the production pass. The
    // separate encode pass maps one unit of linear white to the configured nits.
    fn hdrFrame(self: *Graphics, server: *Server, head: *const Head, destination: c.GLuint) bool {
        const encode = &self.encode;
        if (encode.id == 0 and !c.scene_program_build(encode, 0, c.SHADER_ENCODE, 0, false, report)) return false;
        if (!self.resizeLinear() or !attach(self.linear_texture) or
            !self.drawArea(server, self.linear_texture, .{ .width = self.width, .height = self.height }, head) or !attach(destination)) return false;
        const identity = [9]f32{ 1, 0, 0, 0, 1, 0, 0, 0, 1 };
        c.glDisable(c.GL_BLEND);
        c.glUseProgram(encode.id);
        c.glBindTexture(c.GL_TEXTURE_2D, self.linear_texture);
        c.uniform_2f(encode, encode.loc.target, float(self.width), float(self.height));
        c.uniform_mat3(encode, encode.loc.adjust, &identity);
        c.uniform_1f(encode, encode.loc.mode, 1);
        c.uniform_1f(encode, encode.loc.white, self.hdr_white / 10000);
        c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, 4);
        c.glEnable(c.GL_BLEND);
        return c.glGetError() == c.GL_NO_ERROR;
    }

    fn resizeLinear(self: *Graphics) bool {
        if (self.linear_texture == 0) c.glGenTextures(1, &self.linear_texture);
        c.glBindTexture(c.GL_TEXTURE_2D, self.linear_texture);
        if (self.linear_width == self.width and self.linear_height == self.height) return true;
        images.sampling();
        const half_float = 0x140b;
        c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGBA16F_EXT, self.width, self.height, 0, c.GL_RGBA, half_float, null);
        if (c.glGetError() != c.GL_NO_ERROR) return false;
        self.linear_width = self.width;
        self.linear_height = self.height;
        return true;
    }
};

fn float(value: c_int) f32 {
    return @floatFromInt(value);
}

fn attach(texture: c.GLuint) bool {
    c.glFramebufferTexture2D(c.GL_FRAMEBUFFER, c.GL_COLOR_ATTACHMENT0, c.GL_TEXTURE_2D, texture, 0);
    return c.glCheckFramebufferStatus(c.GL_FRAMEBUFFER) == c.GL_FRAMEBUFFER_COMPLETE;
}

fn report(message: [*c]const u8) callconv(.c) void {
    std.debug.print("native GLES: {s}\n", .{std.mem.span(message)});
}

export fn gles_finish(graphics: ?*c.struct_graphics) void {
    const self = Graphics.from(graphics) orelse return;
    if (self.formats != null) c.glFinish();
    if (self.resize_timer) |*timer| {
        if (self.uploads != null) timer.stop();
        timer.finish();
    }
    if (self.uploads) |stats| stats.report();
    retired.finish();
    c.dma_finish(self.formats);
    if (self.display) |display| {
        if (self.context) |context| {
            if (c.eglGetCurrentContext() == context) {
                for ([_]*const Program{ &self.shaped, &self.converted, &self.linear, &self.linear_color, &self.encode }) |program| c.glDeleteProgram(program.id);
                if (self.blur.id != 0) c.glDeleteProgram(self.blur.id);
                if (self.blurred[0] != 0) c.glDeleteTextures(2, &self.blurred);
                for (&self.sectors) |*program| if (program.id != 0) c.glDeleteProgram(program.id);
                c.glDeleteTextures(1, &self.linear_texture);
                c.glDeleteFramebuffers(1, &self.framebuffer);
                c.glDeleteTextures(1, &self.color);
                _ = c.eglMakeCurrent(display, null, null, null);
            }
            _ = c.eglDestroyContext(display, context);
        }
        if (self.pbuffer) |pbuffer| _ = c.eglDestroySurface(display, pbuffer);
        _ = c.eglTerminate(display);
    }
    self.sampled.deinit(alloc);
    alloc.free(self.readback);
    alloc.destroy(self);
}

fn createContext(self: *Graphics) bool {
    const config_attributes = [_]c.EGLint{
        c.EGL_SURFACE_TYPE, c.EGL_PBUFFER_BIT, c.EGL_RENDERABLE_TYPE, c.EGL_OPENGL_ES2_BIT, c.EGL_RED_SIZE,   8,
        c.EGL_GREEN_SIZE,   8,                 c.EGL_BLUE_SIZE,       8,                    c.EGL_ALPHA_SIZE, 8,
        c.EGL_NONE,
    };
    const context_attributes = [_]c.EGLint{ c.EGL_CONTEXT_CLIENT_VERSION, 2, c.EGL_NONE };
    const size = [_]c.EGLint{ c.EGL_WIDTH, 1, c.EGL_HEIGHT, 1, c.EGL_NONE };
    const node = std.c.getenv("REDIWM_RENDER_DRM_DEVICE");
    const display = images.openDisplay(node) orelse {
        if (node != null and node.?[0] != 0) report("requested DRM render node unavailable");
        return false;
    };
    if (c.eglInitialize(display, null, null) == 0) return false;
    self.display = display;
    var config: c.EGLConfig = undefined;
    var count: c.EGLint = undefined;
    if (c.eglBindAPI(c.EGL_OPENGL_ES_API) == 0 or
        c.eglChooseConfig(display, &config_attributes, &config, 1, &count) == 0 or count == 0) return false;
    self.pbuffer = c.eglCreatePbufferSurface(display, config, &size);
    self.context = c.eglCreateContext(display, config, null, &context_attributes);
    return self.pbuffer != null and self.context != null and
        c.eglMakeCurrent(display, self.pbuffer, self.pbuffer, self.context) != 0;
}

fn prepare(self: *Graphics) bool {
    if (builtin.cpu.arch.endian() != .little or !createContext(self)) return false;
    if (!c.scene_program_build(&self.shaped, 0, c.SHADER_SHAPED, 0, false, report)) return false;
    c.glUseProgram(self.shaped.id);
    c.glGenFramebuffers(1, &self.framebuffer);
    c.glGenTextures(1, &self.color);
    c.glBindFramebuffer(c.GL_FRAMEBUFFER, self.framebuffer);
    c.glBindTexture(c.GL_TEXTURE_2D, self.color);
    images.sampling();
    c.glEnableVertexAttribArray(0);
    c.glVertexAttribPointer(0, 2, c.GL_FLOAT, c.GL_FALSE, 0, &c.positions);
    c.glEnable(c.GL_BLEND);
    c.glBlendFunc(c.GL_ONE, c.GL_ONE_MINUS_SRC_ALPHA);
    c.glDisable(c.GL_DITHER);
    return c.glGetError() == c.GL_NO_ERROR;
}

fn driverText(name: c.GLenum) []const u8 {
    const text: [*:0]const u8 = c.glGetString(name) orelse return "";
    return std.mem.span(text);
}

export fn gles_start(server: *Server) ?*c.struct_graphics {
    const self = alloc.create(Graphics) catch return null;
    self.* = .{};
    const handle: *c.struct_graphics = @ptrCast(self);
    if (!prepare(self)) {
        std.debug.print("native GLES unavailable (EGL {x}), using Pixman\n", .{c.eglGetError()});
        gles_finish(handle);
        return null;
    }
    std.debug.print("native GLES renderer: {s}\n", .{driverText(c.GL_RENDERER)});
    self.read_bgra = std.mem.find(u8, driverText(c.GL_EXTENSIONS), "GL_EXT_read_format_bgra") != null;
    self.pack_rows = std.mem.startsWith(u8, driverText(c.GL_VERSION), "OpenGL ES 3.");
    self.formats = c.dma_start(server, handle);
    if (std.c.getenv("REDIWM_NATIVE_SHM_RETIRED_UPLOAD")) |value| {
        if (std.mem.eql(u8, std.mem.span(value), "1")) retired.start(self.display, self.context);
    }
    if (std.c.getenv("REDIWM_NATIVE_SHM_UPLOAD_PROBE")) |value| {
        if (std.mem.eql(u8, std.mem.span(value), "1")) {
            self.uploads = .{};
            if (std.c.getenv("REDIWM_NATIVE_SHM_PARTIAL_PROOF") == null) self.resize_timer = timing.Timer.init();
        }
    }
    return handle;
}

export fn gles_resize_timer_start(server: *Server) bool {
    const self = Graphics.from(server.graphics) orelse return false;
    if (self.resize_timer != null or gpu_formats(server.graphics) == null) return false;
    self.resize_timer = timing.Timer.init();
    return self.resize_timer != null;
}

export fn gles_resize_timer_stop(server: *Server) void {
    const self = Graphics.from(server.graphics) orelse return;
    if (self.resize_timer) |*timer| timer.stop();
}

export fn gpu_backdrops(graphics: ?*const c.struct_graphics) bool {
    const self: *const Graphics = @ptrCast(@alignCast(graphics orelse return false));
    return !self.disabled and !self.blur_failed;
}

export fn gpu_formats(graphics: ?*c.struct_graphics) ?*c.struct_dma_formats {
    const self = Graphics.from(graphics) orelse return null;
    return if (self.disabled) null else self.formats;
}

export fn gpu_render(server: *Server, image: ?*c.struct_gpu_image, index: c_uint, repair: Box, hdr_white: f32) bool {
    const target = images.Image.from(image);
    if (gpu_formats(server.graphics) == null) return false;
    const self = Graphics.from(server.graphics).?;
    const head = &server.heads[index];
    // The private color buffer is stale after a direct frame. Reset its
    // extent so the next CPU-backed frame recreates the attachment.
    self.width = head.pixels.width;
    self.height = head.pixels.height;
    self.hdr_white = hdr_white;
    self.beginReads();
    defer self.endReads();
    self.beginPass(.primary);
    const ok = attach(target.name) and
        (if (hdr_white != 0) self.hdrFrame(server, head, target.name) else self.drawArea(server, target.name, repair, head));
    self.endPass();
    self.hdr_white = 0;
    if (!ok or !self.publishFence(server, target)) c.glFinish();
    c.glFramebufferTexture2D(c.GL_FRAMEBUFFER, c.GL_COLOR_ATTACHMENT0, c.GL_TEXTURE_2D, 0, 0);
    self.width = 0;
    self.height = 0;
    return c.glGetError() == c.GL_NO_ERROR and ok;
}

// Qualification only. glReadPixels waits for the target write, without
// borrowing a displayed buffer or modifying scene ownership.
export fn gles_read_target(server: *Server, image: ?*c.struct_gpu_image, destination: ?*c.pixman_image_t) bool {
    const self = Graphics.from(server.graphics) orelse return false;
    if (image == null or destination == null or self.disabled) return false;
    const target = images.Image.from(image);
    if (target.width != c.pixman_image_get_width(destination) or target.height != c.pixman_image_get_height(destination)) return false;
    const ok = attach(target.name) and readPixels(destination, .{ .width = target.width, .height = target.height }, self);
    c.glFramebufferTexture2D(c.GL_FRAMEBUFFER, c.GL_COLOR_ATTACHMENT0, c.GL_TEXTURE_2D, 0, 0);
    return c.glGetError() == c.GL_NO_ERROR and ok;
}

// Qualification-only: two distinct colors, in vertical bands so readback
// orientation cannot accidentally hide a mismatch. Never touch a live FB.
export fn gles_probe_tiled_pattern(server: *Server, image: ?*c.struct_gpu_image) bool {
    if (image == null) return false;
    const target = images.Image.from(image);
    if (target.width < 2 or target.height < 1) return false;
    defer c.glFramebufferTexture2D(c.GL_FRAMEBUFFER, c.GL_COLOR_ATTACHMENT0, c.GL_TEXTURE_2D, 0, 0);
    if (!attach(target.name)) return false;
    c.glDisable(c.GL_SCISSOR_TEST);
    c.glColorMask(c.GL_TRUE, c.GL_TRUE, c.GL_TRUE, c.GL_TRUE);
    c.glClearColor(1, 0, 0, 1);
    c.glClear(c.GL_COLOR_BUFFER_BIT);
    const split = @divTrunc(target.width, 2);
    c.glEnable(c.GL_SCISSOR_TEST);
    c.glScissor(split, 0, target.width - split, target.height);
    c.glClearColor(0, 1, 0, 1);
    c.glClear(c.GL_COLOR_BUFFER_BIT);
    c.glDisable(c.GL_SCISSOR_TEST);
    if (c.glGetError() != c.GL_NO_ERROR) return false;
    const pixels = c.pixman_image_create_bits(c.PIXMAN_x8r8g8b8, target.width, target.height, null, 0) orelse return false;
    defer _ = c.pixman_image_unref(pixels);
    if (!gles_read_target(server, image, pixels)) return false;
    const data = c.pixman_image_get_data(pixels);
    const stride: usize = @intCast(@divTrunc(c.pixman_image_get_stride(pixels), 4));
    for (0..@as(usize, @intCast(target.height))) |y| {
        for (0..@as(usize, @intCast(target.width))) |x| {
            const expected: u32 = if (x < @as(usize, @intCast(split))) 0xff0000 else 0x00ff00;
            if ((data[y * stride + x] & 0xffffff) != expected) return false;
        }
    }
    return true;
}

// Copy the exact, already presented owned scanout into the recorder's
// negotiated render target. No readback, no scene replay, no CPU atlas.
fn captureQuad(self: *Graphics, name: c.GLuint, box: Box, solid: bool) void {
    const program = &self.shaped;
    const uv = [8]f32{ 0, 0, 1, 0, 0, 1, 1, 1 };
    const dst = [4]f32{ float(box.x), float(box.y), float(box.width), float(box.height) };
    c.glUseProgram(program.id);
    c.glBindTexture(c.GL_TEXTURE_2D, name);
    c.uniform_2f(program, program.loc.target, float(self.width), float(self.height));
    c.uniform_4fv(program, program.loc.coords, 2, &uv);
    c.uniform_4fv(program, program.loc.dst, 1, &dst);
    c.uniform_1f(program, program.loc.alpha, 1);
    c.uniform_1f(program, program.loc.use_shape, 0);
    c.uniform_1f(program, program.loc.@"opaque", if (solid) 1 else 0);
    c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, 4);
}

export fn gles_capture_copy(server: *Server, source: ?*c.struct_gpu_image, destination: ?*c.struct_gpu_image, cursor: ?*c.pixman_image_t, cursor_box: Box, width: c_int, height: c_int) bool {
    if (source == null or destination == null or source == destination or gpu_formats(server.graphics) == null) return false;
    const self = Graphics.from(server.graphics).?;
    const target = images.Image.from(destination);
    self.beginReads();
    defer self.endReads();
    // A previous CPU-backed frame may have cached its private FBO extent.
    defer {
        c.glFramebufferTexture2D(c.GL_FRAMEBUFFER, c.GL_COLOR_ATTACHMENT0, c.GL_TEXTURE_2D, 0, 0);
        self.width = 0;
        self.height = 0;
    }
    if (!attach(target.name)) return false;
    self.width = width;
    self.height = height;
    c.glViewport(0, 0, width, height);
    c.glDisable(c.GL_SCISSOR_TEST);
    c.glDisable(c.GL_BLEND);
    captureQuad(self, images.Image.from(source).name, .{ .width = width, .height = height }, true);
    c.glEnable(c.GL_BLEND);
    if (cursor) |pixels| {
        if (images.bindClient(pixels) == null) {
            c.glFinish();
            return false;
        }
        self.recordRead(pixels);
        captureQuad(self, images.attachment(pixels).?.name, cursor_box, false);
    }
    const ok = c.glGetError() == c.GL_NO_ERROR;
    // Publish the writer fence before sending ready. Same-context GL command
    // order protects scanout reads against subsequent slot reuse.
    if (!ok or !self.publishFence(server, target)) c.glFinish();
    return ok;
}

// Render the same window group selected by compose_window(), directly to
// a private ARGB GPU buffer. Do not copy already-composited background pixels
// or change the published clipped/cull draw list. This qualification variant
// waits for rendering to complete before the caller tests and drops the FB.
fn windowOverlay(server: *Server, window: *c.struct_surface, destination: ?*c.struct_gpu_image, box: Box, wait: bool, padded: bool) bool {
    if (destination == null or box.width <= 0 or box.height <= 0 or gpu_formats(server.graphics) == null) return false;
    const self = Graphics.from(server.graphics).?;
    const backing = images.Image.from(destination);
    if (box.width > backing.width or box.height > backing.height) return false;
    if (!wait) self.beginReads();
    defer if (!wait) self.endReads();
    defer {
        c.glDisable(c.GL_SCISSOR_TEST);
        c.glFramebufferTexture2D(c.GL_FRAMEBUFFER, c.GL_COLOR_ATTACHMENT0, c.GL_TEXTURE_2D, 0, 0);
        self.width = 0;
        self.height = 0;
    }
    if (!attach(backing.name)) return false;
    self.width = box.width;
    self.height = box.height;
    const area: Box = .{ .width = box.width, .height = box.height };
    self.beginPass(if (wait) .proof else .window);
    c.glViewport(0, 0, box.width, box.height);
    // The shared shader maps logical row zero to GL row zero, just like
    // drawArea and Pixman readback. Keep that origin for the DRM source.
    // Cropped scanout only clears content. A padded plane scans the
    // entire backing, so clear all pixels before clipping the actual draw.
    const oversized = backing.width != box.width or backing.height != box.height;
    if (oversized and !padded) {
        c.glEnable(c.GL_SCISSOR_TEST);
        c.glScissor(0, 0, box.width, box.height);
    } else c.glDisable(c.GL_SCISSOR_TEST);
    c.glEnable(c.GL_BLEND);
    c.glClearColor(0, 0, 0, 0);
    c.glClear(c.GL_COLOR_BUFFER_BIT);
    if (oversized and padded) {
        c.glEnable(c.GL_SCISSOR_TEST);
        c.glScissor(0, 0, box.width, box.height);
    }
    var found = false;
    var link = server.stack.next;
    while (link != &server.stack) {
        const node: *c.struct_wl_list = link;
        link = node.next;
        const view: *c.struct_scene_view = @fieldParentPtr("link", node);
        var owner = view.surface;
        if (owner == null or owner.*.root != window or view.item.content.opacity == 0) continue;
        while (owner.*.parent != null) owner = owner.*.parent;
        if (owner != window) continue;
        if (view.item.clip != null and view.item.clip.*.sector.radii[1] != 0) {
            self.endPass();
            c.glFinish();
            return false;
        }
        const rect = view.box;
        if (rect.width <= 0 or rect.height <= 0) continue;
        const dx = @as(i64, rect.x) - box.x;
        const dy = @as(i64, rect.y) - box.y;
        if (dx >= box.width or dy >= box.height or dx <= -@as(i64, rect.width) or dy <= -@as(i64, rect.height)) continue;
        const draw: Draw = .{
            .view = view,
            .target = .{ .x = @intCast(dx), .y = @intCast(dy), .width = rect.width, .height = rect.height },
            .source = .{ .width = @floatFromInt(rect.width), .height = @floatFromInt(rect.height), .dest_width = rect.width, .dest_height = rect.height },
            .frame_clip = frame_clip.translate(frame_clip.logical(view.item.clip), box.x, box.y),
        };
        if (!c.draw_intersects(&draw, area)) continue;
        if (!self.paint(&draw, false)) {
            self.endPass();
            c.glFinish();
            return false;
        }
        found = true;
    }
    self.endPass();
    // Preflight measures completion; live scanout publishes the writer fence.
    if (wait or !found or !self.publishFence(server, backing)) c.glFinish();
    return found and c.glGetError() == c.GL_NO_ERROR;
}

export fn gles_window_overlay(server: *Server, window: *c.struct_surface, destination: ?*c.struct_gpu_image, box: Box) bool {
    return windowOverlay(server, window, destination, box, true, false);
}

export fn gles_window_overlay_live(server: *Server, window: *c.struct_surface, destination: ?*c.struct_gpu_image, box: Box) bool {
    return windowOverlay(server, window, destination, box, false, false);
}

export fn gles_window_overlay_padded(server: *Server, window: *c.struct_surface, destination: ?*c.struct_gpu_image, box: Box, wait: bool) bool {
    return windowOverlay(server, window, destination, box, wait, true);
}

export fn gles_window_overlay_zero_padding(server: *Server, window: *c.struct_surface, destination: ?*c.struct_gpu_image, box: Box, wait: bool) bool {
    return windowOverlay(server, window, destination, box, wait, true);
}

// Render the unculled stack without the lifted group. Lower views hidden
// by an opaque lifted window must be reconstructed, not filtered out of
// server.draws. Single upright scale-one head only.
export fn gles_overlay_background(server: *Server, window: *c.struct_surface, destination: ?*c.struct_gpu_image, index: c_uint) bool {
    return gles_overlay_background_area(server, window, destination, index, .{ .width = server.heads[index].pixels.width, .height = server.heads[index].pixels.height });
}

export fn gles_overlay_background_area(server: *Server, window: *c.struct_surface, destination: ?*c.struct_gpu_image, index: c_uint, area: Box) bool {
    if (destination == null or gpu_formats(server.graphics) == null) return false;
    const head = &server.heads[index];
    if (head.mode.scale != c.SCALE_UNIT or head.mode.transform != 0) return false;
    const self = Graphics.from(server.graphics).?;
    const target = images.Image.from(destination);
    self.beginReads();
    defer self.endReads();
    defer {
        c.glDisable(c.GL_SCISSOR_TEST);
        c.glFramebufferTexture2D(c.GL_FRAMEBUFFER, c.GL_COLOR_ATTACHMENT0, c.GL_TEXTURE_2D, 0, 0);
        self.width = 0;
        self.height = 0;
    }
    if (!attach(target.name)) return false;
    self.width = head.pixels.width;
    self.height = head.pixels.height;
    self.beginPass(.background);
    c.glViewport(0, 0, self.width, self.height);
    if (area.x == 0 and area.y == 0 and area.width == self.width and area.height == self.height) {
        c.glDisable(c.GL_SCISSOR_TEST);
    } else {
        c.glEnable(c.GL_SCISSOR_TEST);
        c.glScissor(area.x, area.y, area.width, area.height);
    }
    c.glEnable(c.GL_BLEND);
    c.glClearColor(0, 0, 0, 1);
    c.glClear(c.GL_COLOR_BUFFER_BIT);

    var link = server.stack.next;
    while (link != &server.stack) {
        const node: *c.struct_wl_list = link;
        link = node.next;
        const view: *c.struct_scene_view = @fieldParentPtr("link", node);
        if (view.item.content.opacity == 0) continue;
        var owner = view.surface;
        if (owner != null and owner.*.root == window) {
            while (owner.*.parent != null) owner = owner.*.parent;
            if (owner == window) continue;
        }
        if (view.item.clip != null and view.item.clip.*.sector.radii[1] != 0) {
            self.endPass();
            c.glFinish();
            return false;
        }
        const rect = view.box;
        if (rect.width <= 0 or rect.height <= 0) continue;
        const dx = @as(i64, rect.x) - head.box.x;
        const dy = @as(i64, rect.y) - head.box.y;
        if (dx >= @as(i64, area.x) + area.width or dy >= @as(i64, area.y) + area.height or
            dx + rect.width <= area.x or dy + rect.height <= area.y) continue;
        const draw: Draw = .{
            .view = view,
            .target = .{ .x = @intCast(dx), .y = @intCast(dy), .width = rect.width, .height = rect.height },
            .source = .{ .width = @floatFromInt(rect.width), .height = @floatFromInt(rect.height), .dest_width = rect.width, .dest_height = rect.height },
            .frame_clip = frame_clip.translate(frame_clip.logical(view.item.clip), head.box.x, head.box.y),
        };
        if (!self.paint(&draw, false)) {
            self.endPass();
            c.glFinish();
            return false;
        }
    }
    self.endPass();
    if (!self.publishFence(server, target)) c.glFinish();
    return c.glGetError() == c.GL_NO_ERROR;
}

export fn gles_frame(server: *Server) bool {
    const self = Graphics.from(server.graphics) orelse return false;
    if (self.disabled) return false;
    const output = server.output;
    if (self.resize(c.pixman_image_get_width(output), c.pixman_image_get_height(output)) and
        self.drawArea(server, self.color, server.damage, null) and readPixels(output, server.damage, self)) return true;
    c.glDisable(c.GL_SCISSOR_TEST);
    server.damage = c.full_frame(server);
    c.glFinish();
    report("frame failed, using Pixman");
    self.disabled = true;
    return false;
}
