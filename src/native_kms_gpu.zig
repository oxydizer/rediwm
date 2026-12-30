// Each CRTC owns its back buffer and optional fullscreen client reference.
// Never recycle either one until the page flip removes it from scanout.
const std = @import("std");
const c = @import("native_scene");
const alloc = std.heap.c_allocator;
const window_model = @import("native_overlay_window.zig");
const Server = c.struct_server;
const Path = c.struct_kms_path;
const Cursor = c.struct_direct_cursor;
const Bo = c.struct_gbm_bo;
const Image = c.pixman_image_t;
const Admission = @import("native_scanout_admission.zig");
const Detail = c.struct_kms_scanout_admission;
fn note(detail: ?*Detail, reason: Admission.Reason) void {
    if (detail) |item| item.reason = @backingInt(reason);
}
const cursor_trace = @import("native_cursor_trace.zig");
const CursorResult = enum { hidden, hide_failed, skipped_unchanged, moved, moved_unchanged, uploaded_moved, oversize, allocation_failed, upload_failed, move_failed };

const Scan = struct {
    bo: ?*Bo = null,
    fb: u32 = 0,
    image: ?*c.struct_gpu_image = null,
    client: ?*Image = null,
    overlay_experiment: bool = false,
};

const Gpu = struct {
    server: *Server,
    fd: c_int,
    head: c_uint,
    crtc: u32,
    hdr_white: f32,
    device: ?*c.struct_gbm_device = null,
    targets: [2]Scan = @splat(.{}),
    alternate: [2]Scan = @splat(.{}), // Retain both pairs until scanout is stopped.
    primary_experiment: bool = false,
    primary_requested: u64 = 0,
    primary_selected: u64 = 0,
    primary_fallback: bool = false,
    primary_presented: [2]u64 = @splat(0),
    primary_readbacks: [2]u64 = @splat(0),
    primary_failed: u64 = 0,
    overlay_experiment: bool = false,
    overlay_requested: u64 = 0,
    overlay_fallback: bool = false,
    overlay_linear_allocations: u64 = 0,
    overlay_tiled_allocations: u64 = 0,
    overlay_proof_slots: [2]u64 = @splat(0),
    overlay_proof_failed: u64 = 0,
    overlay_alpha_translucent: [2]u64 = @splat(0),
    overlay_alpha_transparent: [2]u64 = @splat(0),
    overlay_padding_pixels: [2]u64 = @splat(0),
    clients: [2]Scan = @splat(.{}),
    admission_draw_history: Admission.DrawHistory = .{},
    admission_import_history: Admission.DrawHistory = .{},
    cursor: ?*Bo = null,
    stamp: c.struct_cursor_stamp = .{},
    cursor_width: u32 = 0,
    cursor_height: u32 = 0,
    cursor_diagnostics: bool = false,
    cursor_skip_unchanged: bool = false,
    cursor_updates: u64 = 0,
    cursor_invisible: u64 = 0,
    cursor_unchanged: u64 = 0,
    cursor_uploads: u64 = 0,
    cursor_oversize: u64 = 0,
    cursor_allocation_failed: u64 = 0,
    cursor_upload_failed: u64 = 0,
    cursor_moves: u64 = 0,
    cursor_move_failed: u64 = 0,
    cursor_hides: u64 = 0,
    cursor_hide_failed: u64 = 0,
    repair: @import("native_kms_repair.zig").Repair = .{},
    repair_full: u64 = 0,
    repair_partial: u64 = 0,
    repair_clean: u64 = 0,
    repair_pixels: u64 = 0,
    repair_extent_pixels: u64 = 0,
    proof_enabled: bool = false,
    proof_partial: [2]u64 = @splat(0),
    proof_passed: [2]u64 = @splat(0),
    proof_failed: u64 = 0,

    fn drop(self: *Gpu, scan: *Scan) void {
        if (scan.fb != 0) _ = c.drmModeRmFB(self.fd, scan.fb);
        c.gpu_drop(scan.image);
        if (scan.bo) |bo| c.gbm_bo_destroy(bo);
        if (scan.client) |client| _ = c.pixman_image_unref(client);
        scan.* = .{};
    }

    fn destroy(self: *Gpu) void {
        if (self.repair_full + self.repair_partial + self.repair_clean != 0) {
            std.debug.print("clint-kms-repair head={d} full={d} partial={d} clean={d} pixels={d} extent_pixels={d}\n", .{
                self.head, self.repair_full, self.repair_partial, self.repair_clean, self.repair_pixels, self.repair_extent_pixels,
            });
        }
        if (self.proof_enabled) {
            std.debug.print("clint-kms-repair-proof head={d} slot0={d} slot1={d} failed={d}\n", .{
                self.head, self.proof_passed[0], self.proof_passed[1], self.proof_failed,
            });
        }
        if (self.primary_experiment) {
            std.debug.print("clint-primary-modifier summary requested={x} selected={x} fallback={d} slot0={d} slot1={d} readback0={d} readback1={d} failed={d} reference=linear\n", .{
                self.primary_requested,    self.primary_selected,     @intFromBool(self.primary_fallback),
                self.primary_presented[0], self.primary_presented[1], self.primary_readbacks[0],
                self.primary_readbacks[1], self.primary_failed,
            });
        }
        if (self.overlay_experiment) std.debug.print("clint-overlay-modifier allocation requested={x} fallback={d} linear={d} tiled={d} background_modifier={x}\n", .{
            self.overlay_requested,                                                           @intFromBool(self.overlay_fallback), self.overlay_linear_allocations, self.overlay_tiled_allocations,
            if (self.targets[0].bo) |bo| c.gbm_bo_get_modifier(bo) else c.NATIVE_MOD_INVALID,
        });
        if (self.overlay_experiment) std.debug.print("clint-overlay-modifier proof slot0={d} slot1={d} failed={d} translucent0={d} translucent1={d} transparent0={d} transparent1={d} padding0={d} padding1={d}\n", .{
            self.overlay_proof_slots[0], self.overlay_proof_slots[1], self.overlay_proof_failed, self.overlay_alpha_translucent[0], self.overlay_alpha_translucent[1], self.overlay_alpha_transparent[0], self.overlay_alpha_transparent[1], self.overlay_padding_pixels[0], self.overlay_padding_pixels[1],
        });
        if (self.cursor_diagnostics) {
            const mode = self.server.heads[self.head].mode;
            std.debug.print("clint-cursor-diagnostics head={d} width={d} height={d} scale120={d} cursor_cap={d}x{d} skip_unchanged={d} updates={d} invisible={d} unchanged={d} uploads={d} oversize={d} allocation_failed={d} upload_failed={d} moves={d} move_failed={d} hides={d} hide_failed={d} visible={d}\n", .{
                self.head,                                mode.width,                mode.height,           mode.scale,              self.cursor_width,   self.cursor_height,
                @intFromBool(self.cursor_skip_unchanged), self.cursor_updates,       self.cursor_invisible, self.cursor_unchanged,   self.cursor_uploads, self.cursor_oversize,
                self.cursor_allocation_failed,            self.cursor_upload_failed, self.cursor_moves,     self.cursor_move_failed, self.cursor_hides,   self.cursor_hide_failed,
                @intFromBool(self.cursor != null),
            });
        }
        // The device is going away even if the kernel refuses to hide it.
        if (!self.hideCursor()) c.gbm_bo_destroy(self.cursor);
        for (&self.clients, &self.targets) |*client, *target| {
            self.drop(client);
            self.drop(target);
        }
        for (&self.alternate) |*target| self.drop(target);
        if (self.device) |device| c.gbm_device_destroy(device);
        alloc.destroy(self);
    }

    fn register(self: *Gpu, scan: *Scan) bool {
        const bo = scan.bo;
        const modifier = c.gbm_bo_get_modifier(bo);
        const count = c.gbm_bo_get_plane_count(bo);
        if (count < 1 or count > c.DMA_PLANES or modifier == c.NATIVE_MOD_INVALID) return false;
        var handles: [c.DMA_PLANES]u32 = @splat(0);
        var strides: [c.DMA_PLANES]u32 = @splat(0);
        var offsets: [c.DMA_PLANES]u32 = @splat(0);
        var modifiers: [c.DMA_PLANES]u64 = @splat(0);
        for (0..@intCast(count)) |i| {
            handles[i] = c.gbm_bo_get_handle_for_plane(bo, @intCast(i)).u32;
            strides[i] = c.gbm_bo_get_stride_for_plane(bo, @intCast(i));
            offsets[i] = c.gbm_bo_get_offset(bo, @intCast(i));
            modifiers[i] = modifier;
        }
        return c.drmModeAddFB2WithModifiers(self.fd, c.gbm_bo_get_width(bo), c.gbm_bo_get_height(bo), c.gbm_bo_get_format(bo), &handles, &strides, &offsets, &modifiers, &scan.fb, c.DRM_MODE_FB_MODIFIERS) == 0;
    }

    // GBM's implicit allocator can return DRM_FORMAT_MOD_INVALID even
    // with SCANOUT | RENDERING. That token is not a layout and cannot be
    // passed to AddFB2WithModifiers or to the renderer's explicit import.
    // Keep driver-selected explicit layouts; otherwise ask for real LINEAR.
    fn allocateBo(self: *Gpu, path: *const Path, format: u32, slot: usize) ?*Bo {
        const width: u32 = @intCast(path.mode.width);
        const height: u32 = @intCast(path.mode.height);
        const flags = c.GBM_BO_USE_SCANOUT | c.GBM_BO_USE_RENDERING;
        if (self.primary_experiment or self.overlay_experiment) {
            // A/B baseline is explicitly LINEAR, never the implicit allocator.
            const linear: u64 = c.NATIVE_MOD_LINEAR;
            const bo = c.gbm_bo_create_with_modifiers2(self.device, width, height, format, &linear, 1, flags) orelse return null;
            if (c.gbm_bo_get_modifier(bo) == linear and c.gbm_bo_get_format(bo) == format and
                c.gbm_bo_get_width(bo) == width and c.gbm_bo_get_height(bo) == height) return bo;
            c.gbm_bo_destroy(bo);
            return null;
        }
        const original = c.gbm_bo_create(self.device, width, height, format, flags) orelse return null;
        if (c.gbm_bo_get_modifier(original) != c.NATIVE_MOD_INVALID) return original;
        c.gbm_bo_destroy(original);

        const linear: u64 = c.NATIVE_MOD_LINEAR;
        const explicit = c.gbm_bo_create_with_modifiers2(self.device, width, height, format, &linear, 1, flags) orelse {
            std.debug.print("native KMS GPU head={d} slot={d} unavailable: explicit linear allocation refused after implicit modifier\n", .{ self.head, slot });
            return null;
        };
        if (c.gbm_bo_get_modifier(explicit) != linear) {
            c.gbm_bo_destroy(explicit);
            std.debug.print("native KMS GPU head={d} slot={d} unavailable: GBM did not honor explicit linear modifier\n", .{ self.head, slot });
            return null;
        }
        std.debug.print("native KMS GPU head={d} slot={d}: explicit linear allocation after implicit modifier\n", .{ self.head, slot });
        return explicit;
    }

    fn allocate(self: *Gpu, path: *const Path) bool {
        self.device = c.gbm_create_device(self.fd) orelse {
            std.debug.print("native KMS GPU head={d} unavailable: gbm_create_device failed\n", .{self.head});
            return false;
        };
        const format: u32 = if (path.hdr_white != 0) c.DRM_FORMAT_XRGB2101010 else c.DRM_FORMAT_XRGB8888;
        for (&self.targets, 0..) |*target, slot| {
            target.bo = self.allocateBo(path, format, slot) orelse {
                std.debug.print("native KMS GPU head={d} slot={d} unavailable: GBM scanout allocation failed, format={x}\n", .{ self.head, slot, format });
                return false;
            };
            const modifier = c.gbm_bo_get_modifier(target.bo);
            if (!self.register(target)) {
                std.debug.print("native KMS GPU head={d} slot={d} unavailable: framebuffer registration failed, format={x} modifier={x} planes={d}\n", .{ self.head, slot, format, modifier, c.gbm_bo_get_plane_count(target.bo) });
                return false;
            }
            var layout: c.struct_dma_layout = undefined;
            if (!c.dma_export(target.bo, &layout)) {
                std.debug.print("native KMS GPU head={d} slot={d} unavailable: DMA-BUF export failed, modifier={x}\n", .{ self.head, slot, modifier });
                return false;
            }
            defer c.dma_close(&layout);
            target.image = c.gpu_import(self.server.graphics, &layout, true) orelse {
                std.debug.print("native KMS GPU head={d} slot={d} unavailable: renderer target import failed, format={x} modifier={x}\n", .{ self.head, slot, format, modifier });
                return false;
            };
        }
        var width: u64 = undefined;
        var height: u64 = undefined;
        if (c.drmGetCap(self.fd, c.DRM_CAP_CURSOR_WIDTH, &width) == 0 and c.drmGetCap(self.fd, c.DRM_CAP_CURSOR_HEIGHT, &height) == 0 and
            width <= c.MAX_SIDE and height <= c.MAX_SIDE)
        {
            self.cursor_width = @intCast(width);
            self.cursor_height = @intCast(height);
        }
        return true;
    }

    fn hideCursor(self: *Gpu) bool {
        const cursor = self.cursor orelse return true;
        if (self.cursor_diagnostics) self.cursor_hides += 1;
        const hidden = c.drmModeSetCursor(self.fd, self.crtc, 0, 0, 0) == 0;
        if (cursor_trace.active()) cursor_trace.record("gpu_hide", "head={d} success={d}", .{ self.head, @intFromBool(hidden) });
        if (!hidden) {
            if (self.cursor_diagnostics) self.cursor_hide_failed += 1;
            return false;
        }
        c.gbm_bo_destroy(cursor);
        self.cursor = null;
        return true;
    }

    fn uploadCursor(self: *Gpu, cursor: *const Cursor, bo: *Bo) bool {
        const width = self.cursor_width;
        const height = self.cursor_height;
        const pixels = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, @intCast(width), @intCast(height), null, 0) orelse return false;
        defer _ = c.pixman_image_unref(pixels);
        return c.gbm_bo_get_stride(bo) == width * 4 and c.direct_cursor_paint(&atOrigin(cursor), pixels) and
            c.gbm_bo_write(bo, c.pixman_image_get_data(pixels), @as(usize, width) * height * 4) == 0 and
            c.drmModeSetCursor(self.fd, self.crtc, c.gbm_bo_get_handle(bo).u32, width, height) == 0;
    }

    fn moveCursorOnly(self: *Gpu, cursor: *const Cursor) bool {
        if (self.cursor == null or cursor.image == null) return false;
        const box = cursor.stamp.position;
        if (self.stamp.revision != cursor.stamp.revision or self.stamp.position.width != box.width or
            self.stamp.position.height != box.height) return false;
        if (std.meta.eql(self.stamp, cursor.stamp)) return true;
        if (self.cursor_diagnostics) self.cursor_moves += 1;
        const moved = c.drmModeMoveCursor(self.fd, self.crtc, box.x, box.y) == 0;
        if (cursor_trace.active()) cursor_trace.record("gpu_move_only", "head={d} success={d} revision={d} width={d} height={d}", .{ self.head, @intFromBool(moved), cursor.stamp.revision, box.width, box.height });
        if (!moved) {
            if (self.cursor_diagnostics) self.cursor_move_failed += 1;
            return false;
        }
        self.stamp = cursor.stamp;
        return true;
    }

    fn updateCursor(self: *Gpu, cursor: *const Cursor) bool {
        if (self.cursor_diagnostics) self.cursor_updates += 1;
        const old_stamp = self.stamp;
        const was_visible = self.cursor != null;
        var result: CursorResult = .hidden;
        var uploaded = false;
        defer if (cursor_trace.active()) cursor_trace.record("gpu_update", "head={d} result={s} old_bo={d} bo={d} old_revision={d} revision={d} old_size={d}x{d} size={d}x{d} source_size={d}x{d} uploaded={d}", .{
            self.head,                @tagName(result),          @intFromBool(was_visible),   @intFromBool(self.cursor != null), old_stamp.revision,  cursor.stamp.revision,
            old_stamp.position.width, old_stamp.position.height, cursor.stamp.position.width, cursor.stamp.position.height,      cursor.source.width, cursor.source.height,
            @intFromBool(uploaded),
        });
        if (cursor.image == null) {
            if (self.cursor_diagnostics) self.cursor_invisible += 1;
            const hidden = self.hideCursor();
            if (!hidden) result = .hide_failed;
            return hidden;
        }
        const unchanged = self.cursor != null and std.meta.eql(self.stamp, cursor.stamp);
        if (unchanged) {
            if (self.cursor_diagnostics) self.cursor_unchanged += 1;
            if (self.cursor_skip_unchanged) {
                result = .skipped_unchanged;
                return true;
            }
        }
        const box = cursor.stamp.position;
        const old = &self.stamp;
        if (box.width > self.cursor_width or box.height > self.cursor_height) {
            if (self.cursor_diagnostics) self.cursor_oversize += 1;
            result = .oversize;
            return false;
        }
        if (self.cursor == null or old.revision != cursor.stamp.revision or
            old.position.width != box.width or old.position.height != box.height)
        {
            const bo = c.gbm_bo_create(self.device, self.cursor_width, self.cursor_height, c.DRM_FORMAT_ARGB8888, c.GBM_BO_USE_CURSOR | c.GBM_BO_USE_WRITE) orelse {
                if (self.cursor_diagnostics) self.cursor_allocation_failed += 1;
                result = .allocation_failed;
                return false;
            };
            if (!self.uploadCursor(cursor, bo)) {
                if (self.cursor_diagnostics) self.cursor_upload_failed += 1;
                result = .upload_failed;
                c.gbm_bo_destroy(bo);
                return false;
            }
            if (self.cursor) |previous| c.gbm_bo_destroy(previous);
            self.cursor = bo;
            uploaded = true;
            if (self.cursor_diagnostics) self.cursor_uploads += 1;
        }
        if (self.cursor_diagnostics) self.cursor_moves += 1;
        if (c.drmModeMoveCursor(self.fd, self.crtc, box.x, box.y) != 0) {
            if (self.cursor_diagnostics) self.cursor_move_failed += 1;
            result = .move_failed;
            return false;
        }
        self.stamp = cursor.stamp;
        result = if (uploaded) .uploaded_moved else if (unchanged) .moved_unchanged else .moved;
        return true;
    }

    // Direct scanout is restricted to the exact, opaque, unconverted image.
    // A visible popup, cursor baked into the scene, crop or transform needs composition.
    fn fullscreen(self: *Gpu, detail: ?*Detail) ?*Image {
        const server = self.server;
        const box = server.heads[self.head].pixels;
        const draw = self.onlyDraw(detail) orelse return null;
        if (!std.meta.eql(draw.target, box)) {
            note(detail, .target_mismatch);
            return null;
        }
        const view: *c.struct_scene_view = draw.view;
        const content = &view.item.content;
        const crop = content.src_box;
        var conversion: [4]f32 = undefined;
        if (view.surface == null or !view.surface.*.fullscreen) {
            note(detail, .not_fullscreen_surface);
            return null;
        }
        if (@import("native_frame_clip.zig").active(draw.frame_clip) or view.mask != null) {
            note(detail, .clip_or_mask);
            return null;
        }
        if (!@import("native_inactive.zig").directAllowed(content)) {
            note(detail, .opacity_or_dim);
            return null;
        }
        if (content.transform != 0) {
            note(detail, .content_transform);
            return null;
        }
        if (c.color_uniforms(view, &conversion, 0)) {
            note(detail, .color_conversion);
            return null;
        }
        if (draw.source.x != 0 or draw.source.y != 0 or
            draw.source.width != view.item.width or draw.source.height != view.item.height or
            crop.x != 0 or crop.y != 0 or crop.width != float(box.width) or crop.height != float(box.height))
        {
            note(detail, .source_crop);
            return null;
        }
        const pixels = view.buffer.*.image;
        if (c.pixman_image_get_width(pixels) != box.width or c.pixman_image_get_height(pixels) != box.height) {
            note(detail, .buffer_size);
            return null;
        }
        const format = c.pixman_image_get_format(pixels);
        if (detail) |item| item.pixel_format = @intCast(format);
        if (format != c.PIXMAN_x8r8g8b8) {
            note(detail, .pixel_format);
            return null;
        }
        return pixels;
    }

    fn drawRoot(view: *const c.struct_scene_view) u64 {
        return if (view.surface != null and view.surface.*.root != null) view.surface.*.root.*.map_id else 0;
    }

    fn isFocusedFullscreen(view: *const c.struct_scene_view, focused: u64) bool {
        return focused != 0 and drawRoot(view) == focused and view.surface.*.root.*.fullscreen;
    }

    fn opaqueCoverage(view: *const c.struct_scene_view) @import("native_opaque.zig").Coverage {
        if (view.surface == null or view != &view.surface.*.visual) return .empty;
        const surface = view.surface;
        return @import("native_opaque.zig").coverage(surface.*.opaque_region, surface.*.client_width, surface.*.client_height);
    }

    fn drawFingerprint(draw: *const c.struct_scene_draw, hash: *std.hash.Wyhash) void {
        const view: *const c.struct_scene_view = draw.view;
        const valid = view.buffer != null and view.buffer.*.image != null;
        const pixel: u32 = if (valid) @intCast(c.pixman_image_get_format(view.buffer.*.image)) else 0;
        const reason: []const u8 = if (valid) @tagName(@import("native_visibility.zig").coverageReason(draw)) else "missing_buffer";
        const content = &view.item.content;
        // Geometry is printed, but animation positions must not consume the
        // report budget. Deduplicate categorical admission facts instead.
        inline for (.{ drawRoot(view), view.item.kind, pixel, content.transform, view.mask != null, @import("native_frame_clip.zig").active(draw.frame_clip), @import("native_inactive.zig").directAllowed(content) }) |field| hash.update(std.mem.asBytes(&field));
        hash.update(reason);
        hash.update(@tagName(opaqueCoverage(view)));
    }

    fn printDraw(self: *Gpu, draw: *const c.struct_scene_draw, ordinal: usize, count: usize, candidate_draw: bool) void {
        const view: *const c.struct_scene_view = draw.view;
        const content = &view.item.content;
        const valid = view.buffer != null and view.buffer.*.image != null;
        const pixel: u32 = if (valid) @intCast(c.pixman_image_get_format(view.buffer.*.image)) else 0;
        const width = if (valid) c.pixman_image_get_width(view.buffer.*.image) else 0;
        const height = if (valid) c.pixman_image_get_height(view.buffer.*.image) else 0;
        const reason: []const u8 = if (valid) @tagName(@import("native_visibility.zig").coverageReason(draw)) else "missing_buffer";
        const crop = content.src_box;
        const root = drawRoot(view);
        const is_fullscreen = root != 0 and view.surface.*.root.*.fullscreen;
        var conversion: [4]f32 = undefined;
        const converted = valid and c.color_uniforms(view, &conversion, 0);
        // Only a live client visual contains its original DMA texture or SHM
        // snapshot, never an unrelated shell image's destroy-data. This reads
        // retained metadata only; no DMA import, KMS query, or eligibility change.
        const layout = if (valid and candidate_draw and view.surface != null and view == &view.surface.*.visual) c.dma_scanout(view.buffer.*.image) else null;
        const drm_format: u32 = if (layout) |dma| dma.*.format else 0;
        const modifier: u64 = if (layout) |dma| dma.*.modifier else 0;
        std.debug.print("clint-scanout-draw head={d} report={d} count={d} index={d} candidate={d} root={d} kind={d} fullscreen={d} target={d},{d},{d},{d} logical={d}x{d} source={d},{d},{d},{d} crop={d},{d},{d},{d} buffer={d}x{d} pixel_format={x} coverage={s} mask={} clip={} opaque_undimmed={} transform={d} conversion={}\n", .{
            self.head,         self.admission_draw_history.emitted, count,             ordinal,                                                  @intFromBool(candidate_draw),                          root,              view.item.kind, @intFromBool(is_fullscreen),
            draw.target.x,     draw.target.y,                       draw.target.width, draw.target.height,                                       view.item.width,                                       view.item.height,  draw.source.x,  draw.source.y,
            draw.source.width, draw.source.height,                  crop.x,            crop.y,                                                   crop.width,                                            crop.height,       width,          height,
            pixel,             reason,                              view.mask != null, @import("native_frame_clip.zig").active(draw.frame_clip), @import("native_inactive.zig").directAllowed(content), content.transform, converted,
        });
        std.debug.print("clint-scanout-draw head={d} report={d} index={d} candidate={d} root={d} opaque_region={s} dma_format={x} dma_modifier={x}\n", .{
            self.head, self.admission_draw_history.emitted, ordinal, @intFromBool(candidate_draw), root,
            @tagName(opaqueCoverage(view)), drm_format, modifier,
        });
    }

    // Reserve this capped diagnostic for a real focused fullscreen root.
    // Ordinary desktop and protected scenes cannot spend its report budget.
    fn reportMultipleDraws(self: *Gpu, items: []const c.struct_scene_draw) void {
        const server = self.server;
        if (server.locker != null or server.guard_view != null or server.capture_suspended or server.focused_window == 0) {
            _ = self.admission_draw_history.changed(null);
            return;
        }
        var sample: Admission.DrawSample = .{};
        var count: usize = 0;
        for (items, 0..) |*draw, i| {
            if (draw.head != self.head) continue;
            count += 1;
            const view: *const c.struct_scene_view = draw.view;
            const eligible = isFocusedFullscreen(view, server.focused_window);
            sample.observe(i, eligible, eligible and view.surface == view.surface.*.root);
        }
        const candidate_index = sample.candidate orelse {
            _ = self.admission_draw_history.changed(null);
            return;
        };
        const selected_draw = &items[candidate_index];
        var blocker_index: ?usize = null;
        for (items, 0..) |*draw, i| {
            if (draw.head != self.head or i == candidate_index) continue;
            if (blocker_index == null) blocker_index = i;
            if (drawRoot(draw.view) != server.focused_window) {
                blocker_index = i;
                break;
            }
        }
        const blocker = &items[blocker_index orelse return];
        var hash = std.hash.Wyhash.init(0);
        drawFingerprint(selected_draw, &hash);
        drawFingerprint(blocker, &hash);
        if (!self.admission_draw_history.changed(hash.final())) return;
        self.printDraw(selected_draw, candidate_index, count, true);
        self.printDraw(blocker, blocker_index.?, count, false);
    }

    fn onlyDraw(self: *Gpu, detail: ?*Detail) ?*const c.struct_scene_draw {
        const draws = &self.server.draws;
        const count = draws.size / @sizeOf(c.struct_scene_draw);
        if (count == 0) {
            if (detail != null) _ = self.admission_draw_history.changed(null);
            note(detail, .no_draw);
            return null;
        }
        const items: [*]const c.struct_scene_draw = @ptrCast(@alignCast(draws.data.?));
        var only: ?*const c.struct_scene_draw = null;
        for (items[0..count]) |*draw| {
            if (draw.head != self.head) continue;
            if (only != null) {
                if (detail) |item| {
                    item.draws_at_least = 2;
                    self.reportMultipleDraws(items[0..count]);
                }
                note(detail, .multiple_draws);
                return null;
            }
            only = draw;
        }
        if (detail != null) _ = self.admission_draw_history.changed(null);
        if (only != null) {
            if (detail) |item| item.draws_at_least = 1;
        } else note(detail, .no_draw);
        return only;
    }

    // A bounded, default-off observation of a rejected client import. Unlike
    // the experimental atomic probe, this changes no property or framebuffer.
    fn reportImportFailure(self: *Gpu, layout: *const c.struct_dma_layout, err: c_int) void {
        var hash = std.hash.Wyhash.init(0);
        inline for (.{ layout.format, layout.modifier, layout.width, layout.height, layout.planes, err }) |value|
            hash.update(std.mem.asBytes(&value));
        for (0..layout.planes) |i| {
            hash.update(std.mem.asBytes(&layout.stride[i]));
            hash.update(std.mem.asBytes(&layout.offset[i]));
        }
        if (!self.admission_import_history.changed(hash.final())) return;

        const report = self.admission_import_history.emitted;
        std.debug.print("clint-scanout-import head={d} report={d} errno={d} width={d} height={d} format={x} modifier={x} planes={d}\n", .{
            self.head, report, err, layout.width, layout.height, layout.format, layout.modifier, layout.planes,
        });
        for (0..layout.planes) |i| std.debug.print("clint-scanout-import head={d} report={d} plane={d} stride={d} offset={d}\n", .{
            self.head, report, i, layout.stride[i], layout.offset[i],
        });
        const support = importPlaneSupport(self, layout.format, layout.modifier, report);
        std.debug.print("clint-scanout-import head={d} report={d} primary_support={s}\n", .{ self.head, report, @tagName(support) });
    }

    fn clientFrame(self: *Gpu, slot: c_uint, detail: ?*Detail) u32 {
        const pixels = self.fullscreen(detail) orelse return 0;
        const layout: *const c.struct_dma_layout = c.dma_scanout(pixels) orelse {
            note(detail, .not_dmabuf_or_inverted);
            return 0;
        };
        if (detail) |item| {
            item.drm_format = layout.format;
            item.modifier = layout.modifier;
        }
        if (layout.modifier == c.NATIVE_MOD_INVALID) {
            note(detail, .invalid_modifier);
            return 0;
        }
        var data: c.struct_gbm_import_fd_modifier_data = .{
            .width = @intCast(layout.width),
            .height = @intCast(layout.height),
            .format = layout.format,
            .num_fds = layout.planes,
            .modifier = layout.modifier,
        };
        for (0..layout.planes) |i| {
            data.fds[i] = layout.fd[i];
            data.strides[i] = @intCast(layout.stride[i]);
            data.offsets[i] = @intCast(layout.offset[i]);
        }
        const client = &self.clients[slot];
        // errno may be left unchanged by a driver. In trace mode, zero
        // means it did not supply an error number.
        if (detail != null) std.c._errno().* = 0;
        client.bo = c.gbm_bo_import(self.device, c.GBM_BO_IMPORT_FD_MODIFIER, &data, c.GBM_BO_USE_SCANOUT) orelse {
            if (detail != null) {
                const err = std.c._errno().*;
                self.reportImportFailure(layout, err);
                std.c._errno().* = err;
            }
            note(detail, .gbm_import);
            return 0;
        };
        if (!self.register(client)) {
            self.drop(client);
            note(detail, .fb_register);
            return 0;
        }
        client.client = c.pixman_image_ref(pixels);
        return client.fb;
    }

    // The target is still private, not queued. Sample the repaired image,
    // redraw from the same scene into that target, then compare all RGB pixels.
    // Do not include these synchronous proof frames in a GPU timing run.
    fn proveRepair(self: *Gpu, slot: c_uint, cursor: ?*const Cursor, whole: c.struct_rediwm_snap) bool {
        if (!@hasDecl(c, "gles_read_target")) return false;
        const repaired = c.pixman_image_create_bits(c.PIXMAN_x8r8g8b8, whole.width, whole.height, null, 0) orelse return false;
        defer _ = c.pixman_image_unref(repaired);
        const reference = c.pixman_image_create_bits(c.PIXMAN_x8r8g8b8, whole.width, whole.height, null, 0) orelse return false;
        defer _ = c.pixman_image_unref(reference);
        const target = self.targets[slot].image;
        const reference_target = if (self.primary_experiment and self.primary_selected != 0) &self.alternate[slot] else &self.targets[slot];
        if (!c.gles_read_target(self.server, target, repaired) or self.frameTarget(reference_target, cursor, whole) == 0 or
            !c.gles_read_target(self.server, reference_target.image, reference)) return false;
        const width: usize = @intCast(whole.width);
        const row_a: usize = @intCast(@divTrunc(c.pixman_image_get_stride(repaired), 4));
        const row_b: usize = @intCast(@divTrunc(c.pixman_image_get_stride(reference), 4));
        const a = c.pixman_image_get_data(repaired);
        const b = c.pixman_image_get_data(reference);
        for (0..@as(usize, @intCast(whole.height))) |y| {
            for (0..width) |x| {
                // XRGB8888 has no defined alpha channel.
                if ((a[y * row_a + x] & 0xffffff) != (b[y * row_b + x] & 0xffffff)) {
                    std.debug.print("clint-kms-repair-proof mismatch slot={d} x={d} y={d} actual={x} reference={x}\n", .{ slot, x, y, a[y * row_a + x], b[y * row_b + x] });
                    return false;
                }
            }
        }
        return true;
    }

    fn frame(self: *Gpu, slot: c_uint, cursor: ?*const Cursor, area: c.struct_rediwm_snap) u32 {
        return self.frameTarget(&self.targets[slot], cursor, area);
    }

    fn frameTarget(self: *Gpu, target: *Scan, cursor: ?*const Cursor, area: c.struct_rediwm_snap) u32 {
        const server = self.server;
        const pixels = server.heads[self.head].pixels;
        // Append the cursor as one last draw, only for this output's pass.
        const draws = &server.draws;
        const original = draws.size;
        defer draws.size = original;
        var buffer: c.struct_rediwm_buffer = .{};
        defer if (buffer.image != null) {
            _ = c.pixman_image_unref(buffer.image);
        };
        var view: c.struct_scene_view = .{ .buffer = &buffer };
        if (cursor) |software| if (software.image != null) {
            var box = software.stamp.position;
            if (box.width > c.MAX_SIDE or box.height > c.MAX_SIDE) return 0;
            buffer.image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, box.width, box.height, null, 0) orelse return 0;
            const draw: *c.struct_scene_draw = @ptrCast(@alignCast(c.wl_array_add(draws, @sizeOf(c.struct_scene_draw)) orelse return 0));
            if (!c.direct_cursor_paint(&atOrigin(software), buffer.image)) return 0;
            view.item.width = box.width;
            view.item.height = box.height;
            view.item.content.opacity = 1;
            view.item.content.src_box = .{ .width = float(box.width), .height = float(box.height) };
            box.x += pixels.x;
            box.y += pixels.y;
            draw.* = .{
                .view = &view,
                .head = self.head,
                .target = box,
                .source = .{ .width = box.width, .height = box.height, .dest_width = box.width, .dest_height = box.height },
            };
        };
        return if (c.gpu_render(server, target.image, self.head, area, self.hdr_white)) target.fb else 0;
    }
};

fn float(value: c_int) f64 {
    return @floatFromInt(value);
}

fn atOrigin(cursor: *const Cursor) Cursor {
    var local = cursor.*;
    local.stamp.position.x = 0;
    local.stamp.position.y = 0;
    return local;
}

fn from(handle: ?*c.struct_kms_gpu) ?*Gpu {
    return @ptrCast(@alignCast(handle));
}

export fn kms_gpu_create(server: *Server, fd: c_int, path: *const Path, head: c_uint) ?*c.struct_kms_gpu {
    var modifiers: u64 = 0;
    if (path.mode.transform != 0) {
        std.debug.print("native KMS GPU head={d} unavailable: transformed output\n", .{head});
        return null;
    }
    if (c.gpu_formats(server.graphics) == null) {
        std.debug.print("native KMS GPU head={d} unavailable: no renderer DMA-BUF formats\n", .{head});
        return null;
    }
    if (c.drmGetCap(fd, c.DRM_CAP_ADDFB2_MODIFIERS, &modifiers) != 0 or modifiers == 0) {
        std.debug.print("native KMS GPU head={d} unavailable: DRM framebuffer modifiers unsupported\n", .{head});
        return null;
    }
    const gpu = alloc.create(Gpu) catch {
        std.debug.print("native KMS GPU head={d} unavailable: controller allocation failed\n", .{head});
        return null;
    };
    gpu.* = .{ .server = server, .fd = fd, .head = head, .crtc = path.crtc, .hdr_white = path.hdr_white };
    const cursor_diag = c.getenv("REDIWM_NATIVE_CURSOR_DIAGNOSTICS");
    const cursor_skip = c.getenv("REDIWM_NATIVE_CURSOR_SKIP_UNCHANGED");
    gpu.cursor_diagnostics = cursor_diag != null and c.strcmp(cursor_diag, "1") == 0;
    gpu.cursor_skip_unchanged = cursor_skip != null and c.strcmp(cursor_skip, "1") == 0;
    if (@hasDecl(c, "gles_probe_tiled_pattern")) {
        const env = c.getenv("REDIWM_NATIVE_PRIMARY_MODIFIER");
        if (env != null and path.hdr_white == 0 and path.mode.transform == 0) {
            const value = std.mem.span(@as([*:0]const u8, @ptrCast(env)));
            if (modifier_model.parseRequest(value)) |modifier| {
                gpu.primary_experiment = true;
                gpu.primary_requested = modifier;
            }
        }
    }
    if (@hasDecl(c, "gles_window_overlay_zero_padding")) {
        const env = c.getenv("REDIWM_NATIVE_OVERLAY_MODIFIER");
        if (env != null and path.hdr_white == 0 and path.mode.transform == 0 and !gpu.primary_experiment) {
            const value = std.mem.span(@as([*:0]const u8, @ptrCast(env)));
            if (modifier_model.parseRequest(value)) |modifier| {
                gpu.overlay_experiment = true;
                gpu.overlay_requested = modifier;
            }
        }
    }
    if (gpu.allocate(path)) {
        const proof_env = c.getenv("REDIWM_NATIVE_KMS_REPAIR_PROOF");
        gpu.proof_enabled = @hasDecl(c, "gles_read_target") and proof_env != null and std.mem.eql(u8, std.mem.span(@as([*:0]const u8, @ptrCast(proof_env))), "1");
        std.debug.print("native KMS GPU head={d} ready: format={x} modifier={x}\n", .{ head, c.gbm_bo_get_format(gpu.targets[0].bo), c.gbm_bo_get_modifier(gpu.targets[0].bo) });
        return @ptrCast(gpu);
    }
    gpu.destroy();
    return null;
}

// A private TEST_ONLY probe. The normal allocation and active framebuffer
// stay untouched. EGL advertisement is necessary, not proof of renderability.
const modifier_model = @import("native_kms_modifiers.zig");
fn planeProperty(fd: c_int, id: u32, name: [*:0]const u8) ?struct { id: u32, value: u64 } {
    const props = c.drmModeObjectGetProperties(fd, id, c.DRM_MODE_OBJECT_PLANE) orelse return null;
    defer c.drmModeFreeObjectProperties(props);
    for (0..props.*.count_props) |i| {
        const prop = c.drmModeGetProperty(fd, props.*.props[i]) orelse continue;
        defer c.drmModeFreeProperty(prop);
        if (c.strcmp(&prop.*.name, name) == 0) return .{ .id = prop.*.prop_id, .value = props.*.prop_values[i] };
    }
    return null;
}

fn prepareExplicit(gpu: *Gpu, scan: *Scan, width: u32, height: u32, format: u32, modifier: u64) []const u8 {
    if (!@hasDecl(c, "gles_probe_tiled_pattern")) return "renderer";
    scan.bo = c.gbm_bo_create_with_modifiers2(gpu.device, width, height, format, &modifier, 1, c.GBM_BO_USE_RENDERING | c.GBM_BO_USE_SCANOUT) orelse return "allocation";
    if (c.gbm_bo_get_modifier(scan.bo) != modifier or c.gbm_bo_get_format(scan.bo) != format or c.gbm_bo_get_width(scan.bo) != width or c.gbm_bo_get_height(scan.bo) != height) return "layout";
    if (!gpu.register(scan)) return "addfb";
    var layout: c.struct_dma_layout = undefined;
    if (!c.dma_export(scan.bo, &layout)) return "export";
    defer c.dma_close(&layout);
    scan.image = c.gpu_import(gpu.server.graphics, &layout, true) orelse return "import";
    if (!c.gles_probe_tiled_pattern(gpu.server, scan.image)) return "pixel-proof";
    return "pass";
}

fn atomicTarget(gpu: *Gpu, plane: u32, path: *const Path, fb: u32, width: u32, height: u32, flags: u32) []const u8 {
    const request = c.drmModeAtomicAlloc() orelse return "request";
    defer c.drmModeAtomicFree(request);
    const Property = struct { name: [*:0]const u8, value: u64 };
    const properties = [_]Property{
        .{ .name = "FB_ID", .value = fb },
        .{ .name = "CRTC_ID", .value = path.crtc },
        .{ .name = "SRC_X", .value = 0 },
        .{ .name = "SRC_Y", .value = 0 },
        .{ .name = "SRC_W", .value = @as(u64, width) << 16 },
        .{ .name = "SRC_H", .value = @as(u64, height) << 16 },
        .{ .name = "CRTC_X", .value = 0 },
        .{ .name = "CRTC_Y", .value = 0 },
        .{ .name = "CRTC_W", .value = width },
        .{ .name = "CRTC_H", .value = height },
    };
    for (properties) |prop| {
        const id = (planeProperty(gpu.fd, plane, prop.name) orelse return "property").id;
        if (c.drmModeAtomicAddProperty(request, plane, id, prop.value) < 0) return "request";
    }
    if (c.drmModeAtomicCommit(gpu.fd, request, flags, null) != 0) return if (flags != 0) "test-only" else "atomic-commit";
    return "pass";
}

fn candidate(gpu: *Gpu, plane: u32, path: *const Path, primary: bool, format: u32, modifier: u64) []const u8 {
    const width: u32 = if (primary) @intCast(path.mode.width) else @min(320, @as(u32, @intCast(path.mode.width)));
    const height: u32 = if (primary) @intCast(path.mode.height) else @min(240, @as(u32, @intCast(path.mode.height)));
    var scan: Scan = .{};
    defer gpu.drop(&scan);
    const result = prepareExplicit(gpu, &scan, width, height, format, modifier);
    return if (std.mem.eql(u8, result, "pass")) atomicTarget(gpu, plane, path, scan.fb, width, height, c.DRM_MODE_ATOMIC_TEST_ONLY) else result;
}

fn inventoryPlane(gpu: *Gpu, path: *const Path, plane: u32, primary: bool, format: u32) bool {
    const fmt = planeProperty(gpu.fd, plane, "IN_FORMATS") orelse {
        std.debug.print("clint-tile-plane plane={d} primary={d} format={x} unavailable=no-in-formats\n", .{ plane, @intFromBool(primary), format });
        return true;
    };
    if (fmt.value == 0 or fmt.value > std.math.maxInt(u32)) return false;
    const raw = c.drmModeGetPropertyBlob(gpu.fd, @intCast(fmt.value)) orelse return false;
    defer c.drmModeFreePropertyBlob(raw);
    if (raw.*.data == null) return false;
    const bytes: [*]const u8 = @ptrCast(raw.*.data);
    const blob = modifier_model.Blob.parse(bytes[0..raw.*.length]) orelse return false;
    if (blob.modifiers > 256) return false;
    const formats: *const @import("native_dmabuf.zig").Formats = @ptrCast(@alignCast(c.gpu_formats(gpu.server.graphics) orelse return false));
    var offered: usize = 0;
    var intersected: usize = 0;
    var checked: usize = 0;
    var passed: usize = 0;
    for (0..blob.modifiers) |i| {
        if (!blob.supports(i, format)) continue;
        offered += 1;
        const modifier = blob.modifier(i);
        const egl = formats.supports(format, modifier);
        if (egl) intersected += 1;
        const eligible = egl and modifier_model.uncompressedAmdTile(modifier);
        std.debug.print("clint-tile-layout plane={d} format={x} modifier={x} egl2d={d} candidate={d}\n", .{ plane, format, modifier, @intFromBool(egl), @intFromBool(eligible) });
        if (!eligible) continue;
        checked += 1;
        const result = candidate(gpu, plane, path, primary, format, modifier);
        if (std.mem.eql(u8, result, "pass")) passed += 1;
        std.debug.print("clint-tile-result plane={d} format={x} modifier={x} status={s}\n", .{ plane, format, modifier, result });
    }
    std.debug.print("clint-tile-plane plane={d} primary={d} format={x} offered={d} intersection={d} checked={d} passed={d}\n", .{ plane, @intFromBool(primary), format, offered, intersected, checked, passed });
    return true;
}

export fn kms_gpu_probe_modifiers(handle: ?*c.struct_kms_gpu, path: *const Path, slot: c_uint) bool {
    if (!@hasDecl(c, "gles_probe_tiled_pattern")) return false;
    const gpu = from(handle) orelse return false;
    if (slot >= gpu.targets.len) return false;
    const active_fb = gpu.targets[slot].fb;
    if (path.mode.transform != 0 or path.hdr_white != 0 or path.crtc_index >= 32 or active_fb == 0 or
        c.drmSetClientCap(gpu.fd, c.DRM_CLIENT_CAP_ATOMIC, 1) != 0) return false;
    defer _ = c.drmSetClientCap(gpu.fd, c.DRM_CLIENT_CAP_ATOMIC, 0);
    const planes = c.drmModeGetPlaneResources(gpu.fd) orelse return false;
    defer c.drmModeFreePlaneResources(planes);
    const mask = @as(u32, 1) << @intCast(path.crtc_index);
    var primary_id: u32 = 0;
    var overlays: usize = 0;
    for (0..planes.*.count_planes) |i| {
        const id = planes.*.planes[i];
        const plane = c.drmModeGetPlane(gpu.fd, id) orelse return false;
        defer c.drmModeFreePlane(plane);
        if (plane.*.possible_crtcs & mask == 0) continue;
        const kind = planeProperty(gpu.fd, id, "type") orelse return false;
        const primary = kind.value == c.DRM_PLANE_TYPE_PRIMARY and plane.*.crtc_id == path.crtc and plane.*.fb_id == active_fb;
        const overlay = kind.value == c.DRM_PLANE_TYPE_OVERLAY and plane.*.crtc_id == 0 and plane.*.fb_id == 0;
        if (!primary and !overlay) continue;
        if (primary) {
            if (primary_id != 0) return false;
            primary_id = id;
        } else overlays += 1;
        if (!inventoryPlane(gpu, path, id, primary, if (primary) c.DRM_FORMAT_XRGB8888 else c.DRM_FORMAT_ARGB8888)) return false;
        const after = c.drmModeGetPlane(gpu.fd, id) orelse return false;
        defer c.drmModeFreePlane(after);
        if (after.*.fb_id != plane.*.fb_id or after.*.crtc_id != plane.*.crtc_id) return false;
    }
    if (primary_id == 0) return false;
    const active = c.drmModeGetPlane(gpu.fd, primary_id) orelse return false;
    defer c.drmModeFreePlane(active);
    if (active.*.fb_id != active_fb or active.*.crtc_id != path.crtc) return false;
    std.debug.print("clint-tile-probe PASS overlays={d} primary_unchanged=1 production_modifier={x}\n", .{ overlays, c.gbm_bo_get_modifier(gpu.targets[0].bo) });
    return true;
}

fn primaryPlane(gpu: *Gpu, path: *const Path, active_fb: u32) ?u32 {
    if (path.crtc_index >= 32) return null;
    const planes = c.drmModeGetPlaneResources(gpu.fd) orelse return null;
    defer c.drmModeFreePlaneResources(planes);
    const mask = @as(u32, 1) << @intCast(path.crtc_index);
    var chosen: ?u32 = null;
    for (0..planes.*.count_planes) |i| {
        const id = planes.*.planes[i];
        const plane = c.drmModeGetPlane(gpu.fd, id) orelse return null;
        defer c.drmModeFreePlane(plane);
        if (plane.*.possible_crtcs & mask == 0 or plane.*.crtc_id != path.crtc or plane.*.fb_id != active_fb) continue;
        const kind = planeProperty(gpu.fd, id, "type") orelse return null;
        if (kind.value != c.DRM_PLANE_TYPE_PRIMARY) continue;
        if (chosen != null) return null;
        chosen = id;
    }
    return chosen;
}

// The ordinary KMS path uses legacy flips; it need not advertise universal
// planes on its file description. Open a separate read-only file description
// of the same DRM node to inspect the live primary plane. Client capability
// changes are local to that diagnostic description. Failure means unknown;
// never alter the live FD, import flags, scanout admission or mode.
const PlaneSupport = enum { yes, no, unknown };

fn importPlaneSupport(gpu: *Gpu, fourcc: u32, modifier: u64, report: u8) PlaneSupport {
    const name = c.drmGetDeviceNameFromFd2(gpu.fd) orelse return .unknown;
    defer c.free(name);
    const fd = c.open(name, c.O_RDONLY | c.O_CLOEXEC | c.O_NOFOLLOW);
    if (fd < 0) return .unknown;
    defer _ = c.close(fd);
    var original: c.struct_stat = undefined;
    var observed: c.struct_stat = undefined;
    if (c.fstat(gpu.fd, &original) != 0 or c.fstat(fd, &observed) != 0 or
        observed.st_mode & c.S_IFMT != c.S_IFCHR or original.st_rdev != observed.st_rdev) return .unknown;
    if (c.drmSetClientCap(fd, c.DRM_CLIENT_CAP_UNIVERSAL_PLANES, 1) != 0) return .unknown;
    const crtc = c.drmModeGetCrtc(fd, gpu.crtc) orelse return .unknown;
    defer c.drmModeFreeCrtc(crtc);
    const active_fb = crtc.*.buffer_id;
    if (active_fb == 0) return .unknown;
    const planes = c.drmModeGetPlaneResources(fd) orelse return .unknown;
    defer c.drmModeFreePlaneResources(planes);
    var primary: ?u32 = null;
    if (planes.*.count_planes > 256) return .unknown;
    for (0..planes.*.count_planes) |i| {
        const id = planes.*.planes[i];
        const plane = c.drmModeGetPlane(fd, id) orelse return .unknown;
        defer c.drmModeFreePlane(plane);
        if (plane.*.crtc_id != gpu.crtc or plane.*.fb_id != active_fb) continue;
        const kind = planeProperty(fd, id, "type") orelse return .unknown;
        if (kind.value != c.DRM_PLANE_TYPE_PRIMARY) continue;
        if (primary != null) return .unknown;
        primary = id;
    }
    const id = primary orelse return .unknown;
    const fmt = planeProperty(fd, id, "IN_FORMATS") orelse return .unknown;
    if (fmt.value == 0 or fmt.value > std.math.maxInt(u32)) return .unknown;
    const raw = c.drmModeGetPropertyBlob(fd, @intCast(fmt.value)) orelse return .unknown;
    defer c.drmModeFreePropertyBlob(raw);
    if (raw.*.data == null) return .unknown;
    const bytes: [*]const u8 = @ptrCast(raw.*.data);
    const blob = modifier_model.Blob.parse(bytes[0..raw.*.length]) orelse return .unknown;
    if (blob.modifiers > 256) return .unknown;
    const formats: *const @import("native_dmabuf.zig").Formats = @ptrCast(@alignCast(c.gpu_formats(gpu.server.graphics) orelse return .unknown));

    // The modifier intersection is evidence for a future per-surface scanout
    // feedback tranche, not a promise of GBM import or scanout success.
    var support: PlaneSupport = .no;
    var intersection: u32 = 0;
    for (0..blob.modifiers) |i| {
        if (!blob.supports(i, fourcc)) continue;
        const candidate_modifier = blob.modifier(i);
        if (candidate_modifier == modifier) support = .yes;
        if (!formats.supports(fourcc, candidate_modifier)) continue;
        if (intersection < 32) std.debug.print("clint-scanout-import-plane head={d} report={d} primary={d} format={x} modifier={x}\n", .{
            gpu.head, report, id, fourcc, candidate_modifier,
        });
        intersection += 1;
    }
    std.debug.print("clint-scanout-import-plane head={d} report={d} primary={d} format={x} intersection={d}\n", .{
        gpu.head, report, id, fourcc, intersection,
    });
    return support;
}

// Called exactly once after the first synchronous modeset and existing
// Frame.Route selection. Neither import nor modeset is attempted here.
// The live KMS node's dev_t is the scanout target; the DMA module keeps the
// renderer node as the main device and retains its unfiltered table.
pub fn scanoutOffer(handle: ?*c.struct_kms_gpu, plane: u32) void {
    const gpu = from(handle) orelse return;
    const server = gpu.server;
    if (gpu.hdr_white != 0 or gpu.head >= server.head_count or gpu.primary_experiment) return;
    var node: c.struct_stat = undefined;
    if (c.fstat(gpu.fd, &node) != 0 or node.st_mode & c.S_IFMT != c.S_IFCHR) return;
    const fmt = planeProperty(gpu.fd, plane, "IN_FORMATS") orelse return;
    if (fmt.value == 0 or fmt.value > std.math.maxInt(u32)) return;
    const raw = c.drmModeGetPropertyBlob(gpu.fd, @intCast(fmt.value)) orelse return;
    defer c.drmModeFreePropertyBlob(raw);
    if (raw.*.data == null) return;
    const bytes: [*]const u8 = @ptrCast(raw.*.data);
    const blob = modifier_model.Blob.parse(bytes[0..raw.*.length]) orelse return;
    var modifiers: [256]u64 = undefined;
    if (blob.modifiers > modifiers.len) return;
    var count: usize = 0;
    for (0..blob.modifiers) |i| {
        if (!blob.supports(i, c.DRM_FORMAT_XRGB8888)) continue;
        modifiers[count] = blob.modifier(i);
        count += 1;
    }
    c.dma_scanout_offer(server, gpu.head, node.st_rdev, &modifiers, count);
}

fn intersectPlane(gpu: *Gpu, plane: u32, fourcc: u32, modifier: u64) bool {
    const fmt = planeProperty(gpu.fd, plane, "IN_FORMATS") orelse return false;
    if (fmt.value == 0 or fmt.value > std.math.maxInt(u32)) return false;
    const raw = c.drmModeGetPropertyBlob(gpu.fd, @intCast(fmt.value)) orelse return false;
    defer c.drmModeFreePropertyBlob(raw);
    if (raw.*.data == null) return false;
    const data: [*]const u8 = @ptrCast(raw.*.data);
    const blob = modifier_model.Blob.parse(data[0..raw.*.length]) orelse return false;
    if (blob.modifiers > 256) return false;
    const formats: *const @import("native_dmabuf.zig").Formats = @ptrCast(@alignCast(c.gpu_formats(gpu.server.graphics) orelse return false));
    if (!formats.supports(fourcc, modifier)) return false;
    for (0..blob.modifiers) |i| if (blob.modifier(i) == modifier and blob.supports(i, fourcc)) return true;
    return false;
}

fn activeFramebuffer(gpu: *Gpu, expected: u32) bool {
    const crtc = c.drmModeGetCrtc(gpu.fd, gpu.crtc) orelse return false;
    defer c.drmModeFreeCrtc(crtc);
    return crtc.*.buffer_id == expected;
}

fn tiledStart(gpu: *Gpu, path: *const Path, slot: c_uint, cursor: ?*const Cursor) []const u8 {
    if (!@hasDecl(c, "gles_probe_tiled_pattern")) return "renderer";
    const modifier = gpu.primary_requested;
    const old = gpu.targets[slot].fb;
    const width: u32 = @intCast(path.mode.width);
    const height: u32 = @intCast(path.mode.height);
    if (!activeFramebuffer(gpu, old) or c.drmSetClientCap(gpu.fd, c.DRM_CLIENT_CAP_ATOMIC, 1) != 0) return "atomic";
    defer _ = c.drmSetClientCap(gpu.fd, c.DRM_CLIENT_CAP_ATOMIC, 0);
    const plane = primaryPlane(gpu, path, old) orelse return "primary-plane";
    if (!intersectPlane(gpu, plane, c.DRM_FORMAT_XRGB8888, modifier)) return "intersection";
    for (&gpu.alternate, 0..) |*target, i| {
        const prepared = prepareExplicit(gpu, target, width, height, c.DRM_FORMAT_XRGB8888, modifier);
        if (!std.mem.eql(u8, prepared, "pass")) return prepared;
        const tested = atomicTarget(gpu, plane, path, target.fb, width, height, c.DRM_MODE_ATOMIC_TEST_ONLY);
        if (!std.mem.eql(u8, tested, "pass")) return tested;
        std.debug.print("clint-primary-modifier preflight slot={d} modifier={x} fb={d} test_only=1 RGB=pixel-exact\n", .{ i, modifier, target.fb });
    }
    // Render the actual scene into the new front, never present the test pattern.
    const area: c.struct_rediwm_snap = .{ .width = path.mode.width, .height = path.mode.height };
    if (gpu.frameTarget(&gpu.alternate[slot], cursor, area) == 0) return "scene-render";
    if (!activeFramebuffer(gpu, old)) return "primary-changed";
    // Synchronous primary-only atomic commit before readiness. The cursor,
    // output mode and other planes are untouched. Retain the old pair.
    const presented = atomicTarget(gpu, plane, path, gpu.alternate[slot].fb, width, height, 0);
    if (!std.mem.eql(u8, presented, "pass")) return presented;
    std.mem.swap([2]Scan, &gpu.targets, &gpu.alternate);
    gpu.primary_selected = modifier;
    gpu.repair.invalidate();
    if (!activeFramebuffer(gpu, gpu.targets[slot].fb)) {
        gpu.primary_failed += 1;
        return "readback";
    }
    return "pass";
}

export fn kms_gpu_start_primary_modifier(handle: ?*c.struct_kms_gpu, path: *const Path, slot: c_uint, cursor: ?*const Cursor) bool {
    const gpu = from(handle) orelse return false;
    if (!gpu.primary_experiment or slot >= gpu.targets.len or path.hdr_white != 0 or path.mode.transform != 0) return false;
    if (gpu.primary_requested != 0) {
        const result = tiledStart(gpu, path, slot, cursor);
        if (!std.mem.eql(u8, result, "pass")) {
            std.debug.print("clint-primary-modifier fallback reason={s} requested={x}\n", .{ result, gpu.primary_requested });
            gpu.primary_fallback = true;
            // A post-modeset readback mismatch cannot authorize dropping
            // buffers. Fail closed; shutdown first leaves scanout.
            if (gpu.primary_selected != 0 or gpu.primary_failed != 0) return false;
            for (&gpu.alternate) |*target| gpu.drop(target);
        }
    }
    std.debug.print("clint-primary-modifier active requested={x} selected={x} fb={d} fallback={d}\n", .{
        gpu.primary_requested, gpu.primary_selected, gpu.targets[slot].fb, @intFromBool(gpu.primary_fallback),
    });
    return activeFramebuffer(gpu, gpu.targets[slot].fb);
}

export fn kms_gpu_primary_experiment(handle: ?*c.struct_kms_gpu) bool {
    return if (from(handle)) |gpu| gpu.primary_experiment else false;
}

export fn kms_gpu_primary_fallback(handle: ?*c.struct_kms_gpu) bool {
    const gpu = from(handle) orelse return false;
    if (!gpu.primary_experiment or gpu.primary_selected == 0) return false;
    // A failed render or page-flip did not install the rejected back slot.
    // Keep the old tiled pair, including its active front, alive until stop.
    std.mem.swap([2]Scan, &gpu.targets, &gpu.alternate);
    gpu.primary_selected = 0;
    gpu.primary_fallback = true;
    gpu.repair.invalidate();
    std.debug.print("clint-primary-modifier fallback reason=render-or-flip requested={x}\n", .{gpu.primary_requested});
    return true;
}

export fn kms_gpu_primary_presented(handle: ?*c.struct_kms_gpu, slot: c_uint) bool {
    const gpu = from(handle) orelse return false;
    if (!gpu.primary_experiment) return true;
    if (slot >= gpu.targets.len) return false;
    gpu.primary_presented[slot] += 1;
    // Sample both slots independently, without querying on every frame.
    if (gpu.primary_presented[slot] % 64 != 1) return true;
    if (!activeFramebuffer(gpu, gpu.targets[slot].fb) or c.gbm_bo_get_modifier(gpu.targets[slot].bo) != gpu.primary_selected) {
        gpu.primary_failed += 1;
        return false;
    }
    gpu.primary_readbacks[slot] += 1;
    return true;
}

fn createOverlay(handle: ?*c.struct_kms_gpu, width: c_uint, height: c_uint, modifier: u64, experiment: bool) ?*c.struct_kms_overlay_buffer {
    if (!@hasDecl(c, "gles_window_overlay")) return null;
    const gpu = from(handle) orelse return null;
    if (width == 0 or height == 0 or width > c.MAX_SIDE or height > c.MAX_SIDE) return null;
    const target = alloc.create(Scan) catch return null;
    target.* = .{ .overlay_experiment = experiment };
    // No implicit modifier fallback. The physical plane and renderer must
    // both accept the exact explicit ARGB render/scanout layout.
    target.bo = c.gbm_bo_create_with_modifiers2(gpu.device, width, height, c.DRM_FORMAT_ARGB8888, &modifier, 1, c.GBM_BO_USE_SCANOUT | c.GBM_BO_USE_RENDERING);
    if (target.bo == null or c.gbm_bo_get_width(target.bo) != width or c.gbm_bo_get_height(target.bo) != height or
        c.gbm_bo_get_format(target.bo) != c.DRM_FORMAT_ARGB8888 or c.gbm_bo_get_modifier(target.bo) != modifier or !gpu.register(target))
    {
        gpu.drop(target);
        alloc.destroy(target);
        return null;
    }
    var layout: c.struct_dma_layout = undefined;
    if (!c.dma_export(target.bo, &layout)) {
        gpu.drop(target);
        alloc.destroy(target);
        return null;
    }
    defer c.dma_close(&layout);
    target.image = c.gpu_import(gpu.server.graphics, &layout, true);
    if (target.image == null) {
        gpu.drop(target);
        alloc.destroy(target);
        return null;
    }
    return @ptrCast(target);
}

export fn kms_overlay_create(handle: ?*c.struct_kms_gpu, width: c_uint, height: c_uint) ?*c.struct_kms_overlay_buffer {
    return createOverlay(handle, width, height, c.NATIVE_MOD_LINEAR, false);
}

export fn kms_gpu_overlay_experiment(handle: ?*c.struct_kms_gpu) bool {
    return if (from(handle)) |gpu| gpu.overlay_experiment else false;
}

export fn kms_gpu_overlay_refused(handle: ?*c.struct_kms_gpu) void {
    const gpu = from(handle) orelse return;
    if (gpu.overlay_experiment and gpu.overlay_requested != 0 and !gpu.overlay_fallback) {
        gpu.overlay_fallback = true;
        std.debug.print("clint-overlay-modifier fallback requested={x} reason=render-or-atomic-refusal\n", .{gpu.overlay_requested});
    }
}

export fn kms_overlay_modifier(raw: ?*c.struct_kms_overlay_buffer) u64 {
    const target: *Scan = @ptrCast(@alignCast(raw orelse return c.NATIVE_MOD_INVALID));
    return c.gbm_bo_get_modifier(target.bo orelse return c.NATIVE_MOD_INVALID);
}

export fn kms_overlay_modifier_matches(handle: ?*c.struct_kms_gpu, raw: ?*c.struct_kms_overlay_buffer) bool {
    const gpu = from(handle) orelse return false;
    if (!gpu.overlay_experiment) return true;
    const wanted = if (gpu.overlay_fallback) 0 else gpu.overlay_requested;
    return kms_overlay_modifier(raw) == wanted;
}

export fn kms_overlay_create_live(handle: ?*c.struct_kms_gpu, width: c_uint, height: c_uint, plane: u32) ?*c.struct_kms_overlay_buffer {
    if (!@hasDecl(c, "gles_window_overlay_zero_padding")) return kms_overlay_create(handle, width, height);
    const gpu = from(handle) orelse return null;
    if (!gpu.overlay_experiment) return kms_overlay_create(handle, width, height);
    if (gpu.overlay_requested != 0 and !gpu.overlay_fallback) {
        if (intersectPlane(gpu, plane, c.DRM_FORMAT_ARGB8888, gpu.overlay_requested)) {
            if (createOverlay(handle, width, height, gpu.overlay_requested, true)) |target| {
                gpu.overlay_tiled_allocations += 1;
                std.debug.print("clint-overlay-modifier allocated plane={d} modifier={x} size={d}x{d} fb={d}\n", .{ plane, gpu.overlay_requested, width, height, kms_overlay_fb(target) });
                return target;
            }
        }
        gpu.overlay_fallback = true;
        std.debug.print("clint-overlay-modifier fallback requested={x} reason=intersection-or-allocation\n", .{gpu.overlay_requested});
    }
    const target = createOverlay(handle, width, height, c.NATIVE_MOD_LINEAR, true) orelse return null;
    gpu.overlay_linear_allocations += 1;
    std.debug.print("clint-overlay-modifier allocated plane={d} modifier=0 size={d}x{d} fb={d}\n", .{ plane, width, height, kms_overlay_fb(target) });
    return target;
}

export fn kms_overlay_render(handle: ?*c.struct_kms_gpu, raw: ?*c.struct_kms_overlay_buffer, window: *c.struct_surface, box: c.struct_rediwm_snap) bool {
    if (!@hasDecl(c, "gles_window_overlay")) return false;
    const gpu = from(handle) orelse return false;
    const target: *Scan = @ptrCast(@alignCast(raw orelse return false));
    if (@hasDecl(c, "gles_window_overlay_zero_padding") and target.overlay_experiment) return c.gles_window_overlay_zero_padding(gpu.server, window, target.image, box, true);
    return c.gles_window_overlay(gpu.server, window, target.image, box);
}

export fn kms_overlay_render_live(handle: ?*c.struct_kms_gpu, raw: ?*c.struct_kms_overlay_buffer, window: *c.struct_surface, box: c.struct_rediwm_snap) bool {
    if (!@hasDecl(c, "gles_window_overlay_live")) return false;
    const gpu = from(handle) orelse return false;
    const target: *Scan = @ptrCast(@alignCast(raw orelse return false));
    if (@hasDecl(c, "gles_window_overlay_zero_padding") and target.overlay_experiment) return c.gles_window_overlay_zero_padding(gpu.server, window, target.image, box, false);
    return c.gles_window_overlay_live(gpu.server, window, target.image, box);
}

export fn kms_overlay_render_padded(handle: ?*c.struct_kms_gpu, raw: ?*c.struct_kms_overlay_buffer, window: *c.struct_surface, box: c.struct_rediwm_snap) bool {
    if (!@hasDecl(c, "gles_window_overlay_padded")) return false;
    const gpu = from(handle) orelse return false;
    const target: *Scan = @ptrCast(@alignCast(raw orelse return false));
    return c.gles_window_overlay_padded(gpu.server, window, target.image, box, false);
}

// The probe maps only the two private, fully rendered linear BOs before
// either is queued. It does not read an active scanout or the unused padding.
fn equalCrop(a: *Bo, b: *Bo, w: u32, h: u32) bool {
    var stride_a: u32 = 0;
    var stride_b: u32 = 0;
    var cookie_a: ?*anyopaque = null;
    var cookie_b: ?*anyopaque = null;
    const map_a = c.gbm_bo_map(a, 0, 0, w, h, c.GBM_BO_TRANSFER_READ, &stride_a, &cookie_a) orelse return false;
    defer c.gbm_bo_unmap(a, cookie_a);
    const map_b = c.gbm_bo_map(b, 0, 0, w, h, c.GBM_BO_TRANSFER_READ, &stride_b, &cookie_b) orelse return false;
    defer c.gbm_bo_unmap(b, cookie_b);
    const row_bytes: usize = @as(usize, w) * 4;
    if (stride_a < row_bytes or stride_b < row_bytes) return false;
    const pixels_a: [*]const u8 = @ptrCast(map_a);
    const pixels_b: [*]const u8 = @ptrCast(map_b);
    var nonempty = false;
    for (0..h) |y| {
        const row_a = pixels_a[y * stride_a ..][0..row_bytes];
        const row_b = pixels_b[y * stride_b ..][0..row_bytes];
        if (!std.mem.eql(u8, row_a, row_b)) return false;
        // ARGB8888 on the supported little-endian scanout: prevent an
        // empty/transparent pair from qualifying a rendering mistake.
        var x: usize = 3;
        while (!nonempty and x < row_bytes) : (x += 4) nonempty = row_b[x] != 0;
    }
    return nonempty;
}

export fn kms_overlay_validate_crop(handle: ?*c.struct_kms_gpu, raw: ?*c.struct_kms_overlay_buffer, window: *c.struct_surface, box: c.struct_rediwm_snap) bool {
    if (!@hasDecl(c, "gles_window_overlay")) return false;
    if (box.width <= 0 or box.height <= 0 or box.width > c.MAX_SIDE or box.height > c.MAX_SIDE) return false;
    const capacity: *Scan = @ptrCast(@alignCast(raw orelse return false));
    const w: u32 = @intCast(box.width);
    const h: u32 = @intCast(box.height);
    const padded = capacity.bo orelse return false;
    if (c.gbm_bo_get_width(padded) < w or c.gbm_bo_get_height(padded) < h) return false;
    const exact = kms_overlay_create(handle, w, h) orelse return false;
    defer kms_overlay_destroy(handle, exact);
    // The preflight renderer waits for completion; no GPU writer remains
    // when the buffers are mapped. The padded result can be submitted.
    if (!kms_overlay_render(handle, exact, window, box) or !kms_overlay_render(handle, raw, window, box)) return false;
    const reference: *Scan = @ptrCast(@alignCast(exact));
    if (capacity.overlay_experiment) return compareExperiment(from(handle) orelse return false, capacity, reference, w, h, null);
    return equalCrop(padded, reference.bo orelse return false, w, h);
}

// Compare a private nonqueued padded image to an exact render, including
// every transparent pixel of the full source/destination plane.
export fn kms_overlay_validate_padded(handle: ?*c.struct_kms_gpu, raw: ?*c.struct_kms_overlay_buffer, window: *c.struct_surface, box: c.struct_rediwm_snap) bool {
    if (!@hasDecl(c, "gles_window_overlay_padded")) return false;
    const gpu = from(handle) orelse return false;
    if (box.width <= 0 or box.height <= 0 or box.width > c.MAX_SIDE or box.height > c.MAX_SIDE) return false;
    const target: *Scan = @ptrCast(@alignCast(raw orelse return false));
    const bo = target.bo orelse return false;
    const actual: window_model.Extent = .{ .width = @intCast(box.width), .height = @intCast(box.height) };
    const capacity: window_model.Extent = .{ .width = c.gbm_bo_get_width(bo), .height = c.gbm_bo_get_height(bo) };
    if (!capacity.fits(actual)) return false;
    const exact = kms_overlay_create(handle, actual.width, actual.height) orelse return false;
    defer kms_overlay_destroy(handle, exact);
    if (!kms_overlay_render(handle, exact, window, box) or !c.gles_window_overlay_padded(gpu.server, window, target.image, box, true)) return false;
    const reference: *Scan = @ptrCast(@alignCast(exact));
    // Never map a tiled BO as linear storage. The modifier experiment
    // compares full premultiplied GPU readback and transparent padding.
    if (target.overlay_experiment) return compareExperiment(gpu, target, reference, actual.width, actual.height, null);
    const reference_bo = reference.bo orelse return false;
    var stride_a: u32 = 0;
    var stride_b: u32 = 0;
    var cookie_a: ?*anyopaque = null;
    var cookie_b: ?*anyopaque = null;
    const map_a = c.gbm_bo_map(bo, 0, 0, capacity.width, capacity.height, c.GBM_BO_TRANSFER_READ, &stride_a, &cookie_a) orelse return false;
    defer c.gbm_bo_unmap(bo, cookie_a);
    const map_b = c.gbm_bo_map(reference_bo, 0, 0, actual.width, actual.height, c.GBM_BO_TRANSFER_READ, &stride_b, &cookie_b) orelse return false;
    defer c.gbm_bo_unmap(reference_bo, cookie_b);
    const a: [*]const u8 = @ptrCast(map_a);
    const b: [*]const u8 = @ptrCast(map_b);
    const length_a = window_model.mappedBytes(stride_a, capacity.width, capacity.height) orelse return false;
    const length_b = window_model.mappedBytes(stride_b, actual.width, actual.height) orelse return false;
    return window_model.equalPaddedPixels(a[0..length_a], stride_a, capacity, b[0..length_b], stride_b, actual);
}

fn compareExperiment(gpu: *Gpu, capacity: *Scan, reference: *Scan, w: u32, h: u32, slot: ?c_uint) bool {
    if (!@hasDecl(c, "gles_read_target")) return false;
    const bo = capacity.bo orelse return false;
    const bw = c.gbm_bo_get_width(bo);
    const bh = c.gbm_bo_get_height(bo);
    const a = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, @intCast(bw), @intCast(bh), null, 0) orelse return false;
    defer _ = c.pixman_image_unref(a);
    const b = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, @intCast(w), @intCast(h), null, 0) orelse return false;
    defer _ = c.pixman_image_unref(b);
    if (!c.gles_read_target(gpu.server, capacity.image, a) or !c.gles_read_target(gpu.server, reference.image, b)) return false;
    const ap = c.pixman_image_get_data(a);
    const bp = c.pixman_image_get_data(b);
    const as: usize = @intCast(@divTrunc(c.pixman_image_get_stride(a), 4));
    const bs: usize = @intCast(@divTrunc(c.pixman_image_get_stride(b), 4));
    const counts = @import("native_overlay_modifier_proof.zig").compare(ap[0 .. as * bh], as, bw, bh, bp[0 .. bs * h], bs, w, h) orelse return false;
    if (slot) |index| {
        gpu.overlay_proof_slots[index] += 1;
        gpu.overlay_alpha_translucent[index] += counts.translucent;
        gpu.overlay_alpha_transparent[index] += counts.transparent;
        gpu.overlay_padding_pixels[index] += counts.padding;
    }
    return true;
}

export fn kms_overlay_validate_modifier(handle: ?*c.struct_kms_gpu, raw: ?*c.struct_kms_overlay_buffer, window: *c.struct_surface, box: c.struct_rediwm_snap, slot: c_uint) bool {
    if (!@hasDecl(c, "gles_read_target")) return false;
    const gpu = from(handle) orelse return false;
    if (slot >= 2 or !gpu.overlay_experiment or box.width <= 0 or box.height <= 0 or box.width > c.MAX_SIDE or box.height > c.MAX_SIDE) return false;
    const capacity: *Scan = @ptrCast(@alignCast(raw orelse return false));
    if (!capacity.overlay_experiment) return false;
    const w: u32 = @intCast(box.width);
    const h: u32 = @intCast(box.height);
    const exact = kms_overlay_create(handle, w, h) orelse return false;
    defer kms_overlay_destroy(handle, exact);
    const reference: *Scan = @ptrCast(@alignCast(exact));
    if (!kms_overlay_render(handle, exact, window, box) or !kms_overlay_render(handle, raw, window, box) or
        !compareExperiment(gpu, capacity, reference, w, h, slot))
    {
        gpu.overlay_proof_failed += 1;
        return false;
    }
    return true;
}

export fn kms_overlay_background(handle: ?*c.struct_kms_gpu, slot: c_uint, window: *c.struct_surface) u32 {
    if (!@hasDecl(c, "gles_overlay_background")) return 0;
    const gpu = from(handle) orelse return 0;
    const target = &gpu.targets[slot];
    gpu.repair.invalidate();
    return if (c.gles_overlay_background(gpu.server, window, target.image, gpu.head)) target.fb else 0;
}

// The proof reads the private repaired slot, redraws the identical
// unculled background and compares every RGB pixel before submission.
export fn kms_overlay_background_area(handle: ?*c.struct_kms_gpu, slot: c_uint, window: *c.struct_surface, area: c.struct_rediwm_snap, proof: bool) u32 {
    if (!@hasDecl(c, "gles_overlay_background_area")) return 0;
    const gpu = from(handle) orelse return 0;
    const pixels = gpu.server.heads[gpu.head].pixels;
    const whole: c.struct_rediwm_snap = .{ .width = pixels.width, .height = pixels.height };
    const target = &gpu.targets[slot];
    gpu.repair.invalidate();
    if (!c.gles_overlay_background_area(gpu.server, window, target.image, gpu.head, area)) return 0;
    if (!proof) return target.fb;
    const repaired = c.pixman_image_create_bits(c.PIXMAN_x8r8g8b8, whole.width, whole.height, null, 0) orelse return 0;
    defer _ = c.pixman_image_unref(repaired);
    const reference = c.pixman_image_create_bits(c.PIXMAN_x8r8g8b8, whole.width, whole.height, null, 0) orelse return 0;
    defer _ = c.pixman_image_unref(reference);
    if (!c.gles_read_target(gpu.server, target.image, repaired) or
        !c.gles_overlay_background(gpu.server, window, target.image, gpu.head) or
        !c.gles_read_target(gpu.server, target.image, reference)) return 0;
    const a = c.pixman_image_get_data(repaired);
    const b = c.pixman_image_get_data(reference);
    const row_a: usize = @intCast(@divTrunc(c.pixman_image_get_stride(repaired), 4));
    const row_b: usize = @intCast(@divTrunc(c.pixman_image_get_stride(reference), 4));
    for (0..@as(usize, @intCast(whole.height))) |y| {
        for (0..@as(usize, @intCast(whole.width))) |x| {
            if ((a[y * row_a + x] & 0xffffff) != (b[y * row_b + x] & 0xffffff)) {
                std.debug.print("clint-overlay-background-proof mismatch slot={d} x={d} y={d}\n", .{ slot, x, y });
                return 0;
            }
        }
    }
    return target.fb;
}

export fn kms_overlay_probe_fd(raw: ?*c.struct_kms_overlay_buffer) c_int {
    const target: *Scan = @ptrCast(@alignCast(raw orelse return -1));
    const bo = target.bo orelse return -1;
    if (c.gbm_bo_get_plane_count(bo) != 1) return -1;
    return c.gbm_bo_get_fd_for_plane(bo, 0);
}

export fn kms_overlay_fb(raw: ?*c.struct_kms_overlay_buffer) u32 {
    const target: *Scan = @ptrCast(@alignCast(raw orelse return 0));
    return target.fb;
}

export fn kms_overlay_destroy(handle: ?*c.struct_kms_gpu, raw: ?*c.struct_kms_overlay_buffer) void {
    const gpu = from(handle) orelse return;
    const target: *Scan = @ptrCast(@alignCast(raw orelse return));
    gpu.drop(target);
    alloc.destroy(target);
}

export fn kms_gpu_destroy(handle: ?*c.struct_kms_gpu) void {
    if (from(handle)) |gpu| gpu.destroy();
}

export fn kms_gpu_release(handle: ?*c.struct_kms_gpu, slot: c_uint) void {
    if (from(handle)) |gpu| gpu.drop(&gpu.clients[slot]);
}

export fn kms_cursor_hide(handle: ?*c.struct_kms_gpu) bool {
    return if (from(handle)) |gpu| gpu.hideCursor() else true;
}

export fn kms_cursor_update(handle: ?*c.struct_kms_gpu, cursor: *const Cursor) bool {
    return from(handle).?.updateCursor(cursor);
}

export fn kms_cursor_move_only(handle: ?*c.struct_kms_gpu, cursor: *const Cursor) bool {
    return if (from(handle)) |gpu| gpu.moveCursorOnly(cursor) else false;
}

export fn kms_client_frame(handle: ?*c.struct_kms_gpu, slot: c_uint) u32 {
    return from(handle).?.clientFrame(slot, null);
}

export fn kms_client_frame_diagnose(handle: ?*c.struct_kms_gpu, slot: c_uint, detail: *Detail) u32 {
    detail.* = .{};
    return from(handle).?.clientFrame(slot, detail);
}

export fn kms_gpu_frame(handle: ?*c.struct_kms_gpu, slot: c_uint, cursor: ?*const Cursor) u32 {
    const gpu = from(handle).?;
    gpu.repair.invalidate();
    const pixels = gpu.server.heads[gpu.head].pixels;
    return gpu.frame(slot, cursor, .{ .width = pixels.width, .height = pixels.height });
}

export fn kms_gpu_repair_frame(handle: ?*c.struct_kms_gpu, slot: c_uint, cursor: ?*const Cursor, damage: c.struct_rediwm_snap) u32 {
    const gpu = from(handle).?;
    const pixels = gpu.server.heads[gpu.head].pixels;
    const whole: c.struct_rediwm_snap = .{ .width = pixels.width, .height = pixels.height };
    const cursor_box: c.struct_rediwm_snap = if (cursor) |software| (if (software.image != null) software.stamp.position else .{}) else .{};
    const area = gpu.repair.area(slot, whole, damage, cursor_box);
    // A valid clean target can be presented without sampling the scene.
    const fb = if (area.width == 0 or area.height == 0) gpu.targets[slot].fb else gpu.frame(slot, cursor, area);
    if (fb != 0) {
        const pixels_drawn = @as(u64, @intCast(area.width)) * @as(u64, @intCast(area.height));
        const extent_pixels = @as(u64, @intCast(whole.width)) * @as(u64, @intCast(whole.height));
        if (gpu.proof_enabled and pixels_drawn > 0 and pixels_drawn < extent_pixels) {
            const count = gpu.proof_partial[slot];
            gpu.proof_partial[slot] += 1;
            // Sample each alternating target separately, first and every 32.
            if (count % 32 == 0) {
                if (!gpu.proveRepair(slot, cursor, whole)) {
                    gpu.proof_failed += 1;
                    gpu.repair.invalidate();
                    return 0;
                }
                gpu.proof_passed[slot] += 1;
            }
        }
        gpu.repair.rendered(slot, cursor_box);
        if (pixels_drawn == 0) gpu.repair_clean += 1 else if (pixels_drawn == extent_pixels) gpu.repair_full += 1 else gpu.repair_partial += 1;
        gpu.repair_pixels += pixels_drawn;
        gpu.repair_extent_pixels += extent_pixels;
    } else gpu.repair.invalidate();
    return fb;
}

export fn kms_gpu_invalidate_repair(handle: ?*c.struct_kms_gpu) void {
    if (from(handle)) |gpu| gpu.repair.invalidate();
}

// Borrowed until the matching flip is delivered or the capture is retired.
export fn kms_gpu_capture_image(handle: ?*c.struct_kms_gpu, slot: c_uint) ?*c.struct_gpu_image {
    const gpu = from(handle) orelse return null;
    if (slot >= gpu.targets.len or gpu.hdr_white != 0) return null;
    return gpu.targets[slot].image;
}

// Only the owned RGB target is eligible, never a bypassed client buffer.
export fn kms_gpu_probe_fd(handle: ?*c.struct_kms_gpu, slot: c_uint) c_int {
    const gpu = from(handle) orelse return -1;
    if (slot >= gpu.targets.len) return -1;
    const bo = gpu.targets[slot].bo orelse return -1;
    if (c.gbm_bo_get_plane_count(bo) != 1) return -1;
    return c.gbm_bo_get_fd_for_plane(bo, 0);
}
