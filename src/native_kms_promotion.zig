//! Prepare the next overlay frame and queue the atomic plane update.

const std = @import("std");
const c = @import("native_scene");
const Timing = @import("native_kms_timing.zig");
const window_model = @import("native_overlay_window.zig");
const reuse = @import("native_overlay_reuse.zig");
const nowNs = @import("platform").clock.monotonicNs;
const Path = c.struct_kms_path;
const drm_planes = @import("native_kms_plane.zig");
const Request = drm_planes.Request;
const premultipliedPlane = drm_planes.premultipliedPlane;
const windowBox = drm_planes.windowBox;
const overlay = @import("native_kms_overlay.zig");
const Live = overlay.Live;
const Reject = overlay.Reject;
const liveBox = overlay.liveBox;
const paddedEligible = overlay.paddedEligible;
const queueLiveAtomic = overlay.queueLiveAtomic;

/// Experimental policies are explicit at the controller boundary. No
/// feature is enabled implicitly when another option is added.
const Options = struct {
    reuse: bool,
    edge_cursor: bool,
    window_clip: bool,
    background_reuse: bool,
    window_reuse: bool,
    validation_probe: bool,
    resize_commit_only: bool,
    resize_capacity: bool,
    resize_padded: bool,
    background_damage: bool,
    background_proof: bool,
};

/// All handles and pointers are borrowed for one submission.
pub const Frame = struct {
    fd: c_int,
    path: *const Path,
    head: *const c.struct_output_head,
    gpu: ?*c.struct_kms_gpu,
    front: u1,
    resizing: bool,
    window: *c.struct_surface,
    arrow: *const c.struct_direct_cursor,
    cookie: *anyopaque,
    timing: ?*Timing.Trace,
    options: Options,
};

const Layers = struct {
    keep_window: bool = false,
    keep_background: bool = false,
    background_changed: bool = false,
};

pub fn promote(self: *Live, frame: Frame) bool {
    const fd = frame.fd;
    const path = frame.path;
    const head = frame.head;
    const window = frame.window;
    const arrow = frame.arrow;
    const gpu = frame.gpu;
    var reason: Reject = undefined;
    const rect = liveBox(head, window, frame.options.window_clip, &reason) orelse return self.refuse(reason);
    if (head.mode.scale != c.SCALE_UNIT or path.mode.transform != 0 or path.hdr_white != 0 or window.fullscreen) return self.refuse(.mode);
    if (arrow.image == null) return self.refuse(.no_cursor);
    if (!self.init(fd, path)) return self.refuse(.planes);
    if (!self.active) {
        self.overlay_modifier_experiment = c.kms_gpu_overlay_experiment(gpu);
        if (self.overlay_modifier_experiment) {
            const value = c.getenv("REDIWM_NATIVE_OVERLAY_MODIFIER_PROOF");
            self.overlay_modifier_proof = value != null and c.strcmp(value, "1") == 0;
        }
    }
    const box = arrow.stamp.position;
    const placement = window_model.cursorPlacement(.{ .x = 0, .y = 0, .width = head.pixels.width, .height = head.pixels.height }, windowBox(box), self.cw, self.ch, frame.options.edge_cursor) orelse return self.refuse(.cursor_bounds);
    const edge = placement == .clipped;
    if (edge) self.edge_attempted += 1;
    const window_clipped = !window_model.contains(windowBox(head.box), windowBox(rect));
    if (window_clipped) self.clipped_window_attempted += 1;
    var accepted = false;
    defer if (window_clipped) {
        if (accepted) {
            self.clipped_window_accepted += 1;
            self.clipped_window_pending = true;
        } else self.clipped_window_rejected += 1;
    };
    defer if (edge) {
        if (accepted) {
            self.edge_accepted += 1;
            self.edge_pending = true;
        } else self.edge_rejected += 1;
    };
    const primary_slot = 1 - frame.front;
    if (frame.options.background_damage and self.background_slots == null) {
        self.background_slots = std.heap.c_allocator.create([2]reuse.Snapshot) catch null;
        if (self.background_slots) |slots| slots.* = @splat(.{});
    }
    if (!self.active) if (self.background_slots) |slots| {
        for (slots) |*snapshot| snapshot.valid = false;
    };
    // Any failure can leave the writable primary modified, but never
    // the displayed slot. Demotion will discard both histories.
    defer if (!accepted) {
        if (self.background_slots) |slots| slots[primary_slot].valid = false;
    };
    var current: reuse.Snapshot = .{};
    var layers: Layers = .{};
    if (frame.options.reuse or frame.options.background_reuse or frame.options.window_reuse or frame.options.background_damage) {
        current.take(head, window, rect);
        if (self.history == null) {
            self.history = std.heap.c_allocator.create(reuse.Snapshot) catch null;
            if (self.history) |history| history.* = .{};
        }
        if (self.history) |history| {
            if (!self.active) history.valid = false;
            layers.keep_background = frame.options.background_reuse and self.active and self.primary_fb != 0 and history.backgroundMatches(&current);
            const visible = &self.slots[self.window_slots.front];
            const cursor_matches = visible.arrow.fb != 0 and visible.stamp.revision == arrow.stamp.revision and
                visible.stamp.position.width == box.width and visible.stamp.position.height == box.height;
            // If the background is retained, the ordinary redraw still
            // needs a fresh window writer unless position-only reuse wins.
            layers.background_changed = !frame.resizing and self.active and visible.window != null and !visible.padded and cursor_matches and
                history.windowMatches(&current) and !history.backgroundMatches(&current);
            layers.keep_window = frame.options.window_reuse and layers.background_changed;
            if (frame.options.reuse and self.active and history.matches(&current) and visible.window != null and !visible.padded and
                cursor_matches and
                (rect.x != self.last_rect.x or rect.y != self.last_rect.y or box.x != self.last_cursor.x or box.y != self.last_cursor.y))
            {
                const request: Request = c.drmModeAtomicAlloc();
                if (request != null) {
                    defer c.drmModeAtomicFree(request);
                    const properties = self.overlay.?.positionSigned(request, @intCast(@as(i64, rect.x) - head.box.x), @intCast(@as(i64, rect.y) - head.box.y)) and
                        self.cursor.?.positionSigned(request, box.x, box.y);
                    const queued = if (properties) queueLiveAtomic(fd, path.crtc, request, frame.cookie, frame.timing, .position, if (frame.options.validation_probe) .{ .kind = .position, .plane_changed = false } else null) else null;
                    if (queued) |queue_at| {
                        history.* = current;
                        self.last_rect = rect;
                        self.plane_x = @intCast(@as(i64, rect.x) - head.box.x);
                        self.plane_y = @intCast(@as(i64, rect.y) - head.box.y);
                        self.last_cursor = box;
                        self.position_only_pending = true;
                        self.queued_ns = queue_at;
                        self.frames += 1;
                        self.reused += 1;
                        accepted = true;
                        return true;
                    }
                }
                self.reuse_rejected += 1;
            }
        }
    }
    accepted = renderAndQueue(self, &frame, rect, primary_slot, layers, &current);
    return accepted;
}

/// Queue the complete atomic plane set before publishing any reuse state.
fn renderAndQueue(self: *Live, frame: *const Frame, rect: c.struct_rediwm_snap, primary_slot: u1, layers: Layers, current: *const reuse.Snapshot) bool {
    const head = frame.head;
    const path = frame.path;
    const window = frame.window;
    const fd = frame.fd;
    const gpu = frame.gpu;
    const box = frame.arrow.stamp.position;
    const resizing = frame.resizing;
    const slot = if (layers.keep_window) self.window_slots.front else self.window_slots.writable(self.active, frame.front);
    const target = &self.slots[slot];
    const w: u32 = @intCast(rect.width);
    const h: u32 = @intCast(rect.height);
    const needed: window_model.Extent = .{ .width = w, .height = h };
    const previous = if (target.window != null) target.capacity else window_model.Extent{};
    const visible_extent = self.slots[self.window_slots.front].plane_extent;
    var padded = resizing and frame.options.resize_capacity and frame.options.resize_padded and !self.resize_capacity_disabled and !self.resize_padded_disabled;
    var capacity = window_model.bufferExtent(previous, needed, c.MAX_SIDE, resizing and frame.options.resize_capacity and !self.resize_capacity_disabled, self.active) orelse return self.refuse(.allocation);
    if (padded) {
        const candidate = window_model.paddedExtent(visible_extent, needed, c.MAX_SIDE, self.active);
        if (!self.resize_padded_blend) self.resize_padded_blend = premultipliedPlane(fd, self.overlay.?.id);
        if (candidate == null or !self.resize_padded_blend or !paddedEligible(head, window, rect, candidate.?)) {
            // Fall back to ordinary cropped capacity, even while an old
            // padded framebuffer is still the visible front.
            padded = false;
            self.resize_padded_disabled = true;
            self.resize_padded_refusals += 1;
        } else capacity = candidate.?;
    }
    const cropped = !padded and !std.meta.eql(capacity, needed);
    const plane_extent = if (layers.keep_window) target.plane_extent else if (padded) capacity else needed;
    const plane_x: i32 = @intCast(@as(i64, rect.x) - head.box.x);
    const plane_y: i32 = @intCast(@as(i64, rect.y) - head.box.y);
    const plane_changed = !std.meta.eql(plane_extent, visible_extent);
    if (!layers.keep_window and !writeWindow(self, frame, slot, rect, .{
        .capacity = capacity,
        .extent = plane_extent,
        .padded = padded,
        .cropped = cropped,
    })) return false;

    const background_start = if (resizing and !layers.keep_background) nowNs() else 0;
    const whole: c.struct_rediwm_snap = .{ .width = head.pixels.width, .height = head.pixels.height };
    var area = whole;
    if (!layers.keep_background and frame.options.background_damage) {
        if (self.background_slots) |slots| area = slots[primary_slot].backgroundDamage(current, whole);
        // No new pixels: use the existing full writer path rather than
        // queue a target with no fresh writer/fence evidence.
        if (area.width == 0 or area.height == 0) area = whole;
    }
    const partial = !std.meta.eql(area, whole);
    const proof = partial and frame.options.background_proof and self.damage_proved[primary_slot] < 8 and
        self.damage_partial_slots[primary_slot] % 16 == 0;
    const fb = if (layers.keep_background) self.primary_fb else if (frame.options.background_damage)
        c.kms_overlay_background_area(gpu, primary_slot, window, area, proof)
    else
        c.kms_overlay_background(gpu, primary_slot, window);
    if (!layers.keep_background and frame.options.background_damage and fb == 0) {
        self.damage_failed += 1;
        if (proof) head.server.*.failed = 1;
    }
    if (resizing and !layers.keep_background) self.resize_background_ns += nowNs() -| background_start;
    if (fb == 0) return self.refusePadded(padded, .background);
    const request: Request = c.drmModeAtomicAlloc() orelse return self.refusePadded(padded, .request);
    defer c.drmModeAtomicFree(request);
    if (!self.primary.?.enable(request, path.crtc, fb, @intCast(head.pixels.width), @intCast(head.pixels.height), .{ .x = 0, .y = 0 }) or
        !self.overlay.?.enableSigned(request, path.crtc, c.kms_overlay_fb(target.window), plane_extent.width, plane_extent.height, plane_x, plane_y) or
        !self.cursor.?.enableSigned(request, path.crtc, target.arrow.fb, self.cw, self.ch, box.x, box.y)) return self.refusePadded(padded, .request);
    const size_changed = rect.width != self.last_rect.width or rect.height != self.last_rect.height;
    // The real atomic commit still validates every new configuration.
    // On refusal, ownership stays unchanged and tryLive restores the
    // complete primary before detaching the promoted planes.
    if (reuse.testRequired(self.active, resizing, size_changed, frame.options.resize_commit_only)) {
        const test_start = if (resizing) nowNs() else 0;
        const test_result = c.drmModeAtomicCommit(fd, request, c.DRM_MODE_ATOMIC_TEST_ONLY, null);
        if (resizing) {
            self.resize_test_calls += 1;
            self.resize_test_ns += nowNs() -| test_start;
        }
        if (test_result != 0) {
            if (self.overlay_modifier_experiment) c.kms_gpu_overlay_refused(gpu);
            return self.refuseResize(padded, cropped, .test_commit);
        }
    }
    const commit_start = nowNs();
    const queued = queueLiveAtomic(fd, path.crtc, request, frame.cookie, frame.timing, .rendered, if (frame.options.validation_probe and resizing and self.active and size_changed) .{ .kind = .resize, .plane_changed = plane_changed } else null);
    if (resizing) self.resize_commit_ns += nowNs() -| commit_start;
    self.queued_ns = queued orelse {
        if (self.overlay_modifier_experiment) c.kms_gpu_overlay_refused(gpu);
        return self.refuseResize(padded, cropped, .commit);
    };
    if (resizing and self.active and size_changed) {
        if (plane_changed) self.resize_plane_changes += 1 else self.resize_plane_same += 1;
    }
    if (!self.active) {
        self.entered += 1;
        std.debug.print("clint-live-overlay enter id={d} plane={d} size={d}x{d}\n", .{ window.map_id, self.overlay.?.id, w, h });
    }
    if (!layers.keep_background and frame.options.background_damage) {
        if (self.background_slots) |slots| slots[primary_slot] = current.*;
        if (partial) {
            self.damage_partial += 1;
            self.damage_partial_slots[primary_slot] += 1;
        } else self.damage_full += 1;
        if (proof) self.damage_proved[primary_slot] += 1;
        self.damage_pixels += @as(u64, @intCast(area.width)) * @as(u64, @intCast(area.height));
        self.damage_extent_pixels += @as(u64, @intCast(whole.width)) * @as(u64, @intCast(whole.height));
    }
    self.active = true;
    self.position_only_pending = false;
    if (!layers.keep_window) self.window_slots.queue(slot);
    self.window_held_pending = layers.keep_window;
    self.background_held_pending = layers.keep_background;
    if (resizing) {
        if (layers.keep_background) self.background_reused += 1 else self.background_repainted += 1;
    } else {
        if (layers.keep_background) self.move_background_reused += 1 else self.move_background_repainted += 1;
        if (layers.background_changed) self.move_window_background_changed += 1;
        if (layers.keep_window) self.move_window_reused += 1 else self.move_window_repainted += 1;
    }
    self.last_rect = rect;
    self.plane_x = plane_x;
    self.plane_y = plane_y;
    self.last_cursor = box;
    if (self.history) |history| history.* = current.*;
    self.primary_fb = fb;
    self.check_reuse = true;
    self.repainted += 1;
    self.frames += 1;
    return true;
}

const WindowLayout = struct {
    capacity: window_model.Extent,
    extent: window_model.Extent,
    padded: bool,
    cropped: bool,
};

/// Prepare only the writable slot. The current front remains immutable
/// until its replacement is accepted and the page flip completes.
fn writeWindow(self: *Live, frame: *const Frame, slot: u1, rect: c.struct_rediwm_snap, layout: WindowLayout) bool {
    const target = &self.slots[slot];
    const gpu = frame.gpu;
    const window = frame.window;
    const resizing = frame.resizing;
    const arrow = frame.arrow;
    const box = arrow.stamp.position;
    const w: u32 = @intCast(rect.width);
    const h: u32 = @intCast(rect.height);
    const previous = if (target.window != null) target.capacity else window_model.Extent{};
    const previous_actual: window_model.Extent = .{ .width = target.width, .height = target.height };
    const capacity = layout.capacity;
    const padded = layout.padded;
    const cropped = layout.cropped;
    const wrong_modifier = self.overlay_modifier_experiment and target.window != null and !c.kms_overlay_modifier_matches(gpu, target.window);
    if (target.window == null or wrong_modifier or !std.meta.eql(target.capacity, capacity)) {
        const started = if (resizing) nowNs() else 0;
        c.kms_overlay_destroy(gpu, target.window);
        target.window = if (self.overlay_modifier_experiment)
            c.kms_overlay_create_live(gpu, capacity.width, capacity.height, self.overlay.?.id)
        else
            c.kms_overlay_create(gpu, capacity.width, capacity.height);
        target.capacity = if (target.window != null) capacity else .{};
        target.padded_proven = false;
        target.padded_shrink_proven = false;
        target.padded_plane_verified = false;
        if (padded) self.resize_padded_allocations += 1;
        if (resizing) {
            self.resize_allocations += 1;
            self.resize_alloc_ns += nowNs() -| started;
        }
    }
    if (target.window == null) return self.refuseResize(padded, cropped, .allocation);
    target.width = w;
    target.height = h;
    target.plane_extent = layout.extent;
    target.padded = padded;
    if (!padded) {
        target.padded_proven = false;
        target.padded_shrink_proven = false;
        target.padded_plane_verified = false;
    }
    if (cropped or padded) self.resize_capacity_retire = true;
    if (resizing) self.resize_capacity_peak_pixels = @max(self.resize_capacity_peak_pixels, self.slots[0].capacity.area() + self.slots[1].capacity.area());
    // At most two pixel proofs per controller: once at entry and once
    // after shrinking an already used padded allocation. This measures
    // real memory rows, not just the DRM crop properties. Report this
    // diagnostic cost separately from the normal live render samples.
    const shrink_proof = self.resize_capacity_proofs != 0 and self.resize_capacity_shrink_proofs == 0 and
        std.meta.eql(previous, capacity) and (previous_actual.width > w or previous_actual.height > h);
    const capacity_proof = cropped and (self.resize_capacity_proofs == 0 or shrink_proof);
    const sample_proof = self.overlay_modifier_proof and !padded and resizing and self.overlay_modifier_requests[slot] % 32 == 0;
    if (self.overlay_modifier_proof and !padded and resizing) self.overlay_modifier_requests[slot] += 1;
    const first_pad_proof = padded and !target.padded_proven;
    const pad_shrink_proof = padded and !first_pad_proof and !target.padded_shrink_proven and
        std.meta.eql(previous, capacity) and (previous_actual.width > w or previous_actual.height > h);
    if (first_pad_proof or pad_shrink_proof) {
        const proof_start = nowNs();
        const proof = c.kms_overlay_validate_padded(gpu, target.window, window, rect);
        self.resize_padded_proof_ns += nowNs() -| proof_start;
        if (!proof) return self.refuseResize(true, false, .window_render);
        const bit = @as(u8, 1) << slot;
        target.padded_proven = true;
        self.resize_padded_slots |= bit;
        if (first_pad_proof) self.resize_padded_alloc_proofs += 1;
        if (pad_shrink_proof) {
            target.padded_shrink_proven = true;
            self.resize_padded_shrink_slots |= bit;
            self.resize_padded_shrink_proofs += 1;
        }
    } else if (capacity_proof or sample_proof) {
        const proof_start = nowNs();
        const proof = if (sample_proof) c.kms_overlay_validate_modifier(gpu, target.window, window, rect, slot) else c.kms_overlay_validate_crop(gpu, target.window, window, rect);
        self.resize_capacity_proof_ns += nowNs() -| proof_start;
        if (!proof) {
            if (self.overlay_modifier_experiment) c.kms_gpu_overlay_refused(gpu);
            return self.refuseResize(padded, cropped, .window_render);
        }
        if (capacity_proof) {
            self.resize_capacity_proofs += 1;
            if (shrink_proof) self.resize_capacity_shrink_proofs += 1;
        }
    } else {
        const render_start = if (resizing) nowNs() else 0;
        const rendered = if (padded) c.kms_overlay_render_padded(gpu, target.window, window, rect) else c.kms_overlay_render_live(gpu, target.window, window, rect);
        if (resizing) self.resize_render_ns += nowNs() -| render_start;
        if (!rendered) {
            if (self.overlay_modifier_experiment) c.kms_gpu_overlay_refused(gpu);
            return self.refuseResize(padded, cropped, .window_render);
        }
    }
    if (target.arrow.fb == 0 or target.stamp.revision != arrow.stamp.revision or
        target.stamp.position.width != box.width or target.stamp.position.height != box.height)
    {
        target.arrow.destroy(frame.fd);
        target.arrow = .{};
        if (!target.arrow.create(frame.fd, self.cw, self.ch, arrow, false)) {
            target.arrow.destroy(frame.fd);
            target.arrow = .{};
            return self.refusePadded(padded, .cursor_buffer);
        }
        target.stamp = arrow.stamp;
    }
    return true;
}
