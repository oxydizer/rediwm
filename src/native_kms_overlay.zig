//! Live overlay state, validation and retirement during a pointer grab.

const std = @import("std");
const c = @import("native_scene");
const Timing = @import("native_kms_timing.zig");
const window_model = @import("native_overlay_window.zig");
const reuse = @import("native_overlay_reuse.zig");
const backdrop = @import("native_backdrop.zig");
const nowNs = @import("platform").clock.monotonicNs;
const Path = c.struct_kms_path;
const drm_planes = @import("native_kms_plane.zig");
const promotion = @import("native_kms_promotion.zig");
const Request = drm_planes.Request;
const property = drm_planes.property;
const premultipliedPlane = drm_planes.premultipliedPlane;
const select = drm_planes.select;
const Buffer = drm_planes.Buffer;
const Plane = drm_planes.Plane;
const cursorPlane = drm_planes.cursorPlane;
const detachPair = drm_planes.detachPair;
const windowBox = drm_planes.windowBox;

// Live handoff qualification. No plane assignment persists beyond a grab.
// Until a flip retires, both primary and auxiliary slots are immutable.
// With proven unchanged content, submit only paired plane coordinates.
// All presentation events use Controller's
// normal page-flip callback and both planes share the same atomic request.
pub const LiveSlot = struct {
    window: ?*c.struct_kms_overlay_buffer = null,
    width: u32 = 0,
    height: u32 = 0,
    capacity: window_model.Extent = .{},
    plane_extent: window_model.Extent = .{},
    padded: bool = false,
    padded_proven: bool = false,
    padded_shrink_proven: bool = false,
    padded_plane_verified: bool = false,
    arrow: Buffer = .{},
    stamp: c.struct_cursor_stamp = .{},

    fn clear(self: *LiveSlot, fd: c_int, gpu: ?*c.struct_kms_gpu) void {
        c.kms_overlay_destroy(gpu, self.window);
        self.arrow.destroy(fd);
        self.* = .{};
    }
};

pub const Reject = enum { geometry, occluded, no_content, mode, no_cursor, planes, cursor_bounds, allocation, window_render, cursor_buffer, background, request, test_commit, commit };

pub fn liveBox(head: *const c.struct_output_head, window: *c.struct_surface, allow_clip: bool, reason: *Reject) ?c.struct_rediwm_snap {
    reason.* = .geometry;
    const server = head.server;
    var rect = windowBox(c.window_bounds(window));
    const output = windowBox(head.box);
    if (!allow_clip and !window_model.contains(output, rect)) return null;
    // Include the entire unculled group, even the portion off-screen. The
    // window framebuffer is not cropped or scaled as it crosses an edge.
    var link = server.*.stack.next;
    while (link != &server.*.stack) {
        const node: *c.struct_wl_list = link;
        link = node.next;
        const view: *c.struct_scene_view = @fieldParentPtr("link", node);
        if (view.item.content.opacity == 0 or !reuse.inGroup(view, window)) continue;
        if (!allow_clip and !window_model.contains(output, windowBox(view.box))) return null;
        rect = window_model.enclose(rect, windowBox(view.box), c.MAX_SIDE) orelse return null;
    }
    if (rect.width > c.MAX_SIDE or rect.height > c.MAX_SIDE or (!allow_clip and !window_model.contains(output, rect))) return null;
    const visible = window_model.intersection(output, rect) orelse return null;
    var seen = false;
    link = server.*.stack.next;
    while (link != &server.*.stack) {
        const node: *c.struct_wl_list = link;
        link = node.next;
        const view: *c.struct_scene_view = @fieldParentPtr("link", node);
        // A reused plane cannot reproduce the shell's procedural layer.
        if (server.*.workspace_smoke) |smoke| {
            if (smoke.*.owner == view) {
                reason.* = .occluded;
                return null;
            }
        }
        // A blur also reads the pixels around its view.
        const reads = if (view.backdrop.sigma > 0) backdrop.region(view.box, view.backdrop) else view.box;
        if (view.item.content.opacity == 0 or window_model.intersection(windowBox(reads), visible) == null) continue;
        if (reuse.inGroup(view, window)) {
            seen = true;
        } else if (seen) {
            reason.* = .occluded;
            return null;
        }
    }
    if (!seen) {
        reason.* = .no_content;
        return null;
    }
    return .{ .x = rect.x, .y = rect.y, .width = rect.width, .height = rect.height };
}

// Require the padded envelope to be fully on this output and free of
// any non-group view above the lifted group, even in transparent padding.
// Ordinary cropped promotion remains available on refusal.
pub fn paddedEligible(head: *const c.struct_output_head, window: *c.struct_surface, rect: c.struct_rediwm_snap, capacity: window_model.Extent) bool {
    const padded = window_model.paddedBox(windowBox(rect), capacity, windowBox(head.box)) orelse return false;
    const server = head.server;
    var seen = false;
    var link = server.*.stack.next;
    while (link != &server.*.stack) {
        const node: *c.struct_wl_list = link;
        link = node.next;
        const view: *c.struct_scene_view = @fieldParentPtr("link", node);
        if (view.item.content.opacity == 0 or window_model.intersection(windowBox(view.box), padded) == null) continue;
        if (reuse.inGroup(view, window)) seen = true else if (seen) return false;
    }
    return seen;
}

// One read-only next-sequence sample immediately before the real atomic
// ioctl. A rejected attempt cannot leave an accepted target behind.
pub const ValidationKind = enum { position, resize };

pub const ValidationReceipt = struct { kind: ValidationKind, plane_changed: bool };

pub fn queueLiveAtomic(fd: c_int, crtc: u32, request: Request, cookie: *anyopaque, timing: ?*Timing.Trace, kind: Timing.AtomicKind, validation: ?ValidationReceipt) ?u64 {
    const sample: ?Timing.SequenceSample = if (timing) |trace| probe: {
        if (!trace.target_enabled) break :probe null;
        var vblank_sequence: u64 = 0;
        var vblank_ns: u64 = 0;
        const started = nowNs();
        const ok = c.drmCrtcGetSequence(fd, crtc, &vblank_sequence, &vblank_ns) == 0;
        const returned = nowNs();
        trace.recordTargetQuery(started, returned, ok);
        break :probe if (ok) .{ .sequence = vblank_sequence, .vblank_ns = vblank_ns, .queried_ns = returned } else null;
    } else null;
    const queued_at = nowNs();
    const result = c.drmModeAtomicCommit(fd, request, c.DRM_MODE_ATOMIC_NONBLOCK | c.DRM_MODE_PAGE_FLIP_EVENT, cookie);
    // Only the private opt-in probe emits exact ioctl brackets. Exclude
    // TEST_ONLY, entry/demotion, unchanged-size and other redraws.
    const returned = if (validation != null or timing != null) nowNs() else 0;
    if (validation) |measured| std.debug.print("clint-validation-ioctl kind={s} begin_ns={d} end_ns={d} result={d} plane_changed={d}\n", .{
        @tagName(measured.kind), queued_at, returned, result, @intFromBool(measured.plane_changed),
    });
    if (result != 0) return null;
    if (timing) |trace| trace.acceptedAtomic(kind, sample, queued_at, returned);
    return queued_at;
}

pub const Live = struct {
    primary: ?Plane = null,
    overlay: ?Plane = null,
    cursor: ?Plane = null,
    slots: [2]LiveSlot = @splat(.{}),
    cw: u32 = 0,
    ch: u32 = 0,
    active: bool = false,
    demoting: bool = false,
    entered: u64 = 0,
    frames: u64 = 0,
    exited: u64 = 0,
    rejected: u64 = 0,
    reasons: [@backingInt(Reject.commit) + 1]u64 = @splat(0),
    completed: u64 = 0,
    restored: u64 = 0,
    history: ?*reuse.Snapshot = null,
    background_slots: ?*[2]reuse.Snapshot = null,
    damage_full: u64 = 0,
    damage_partial: u64 = 0,
    damage_pixels: u64 = 0,
    damage_extent_pixels: u64 = 0,
    damage_proved: [2]u64 = @splat(0),
    damage_partial_slots: [2]u64 = @splat(0),
    damage_failed: u64 = 0,
    position_only_pending: bool = false,
    // Primary scanout remains pinned on a background-only reuse, while the
    // newly rendered overlay and cursor retire their independent slot.
    window_slots: reuse.WindowSlots = .{},
    background_held_pending: bool = false,
    background_reused: u64 = 0,
    background_completed: u64 = 0,
    background_repainted: u64 = 0,
    background_readbacks: u64 = 0,
    background_readback_failed: u64 = 0,
    move_background_repainted: u64 = 0,
    move_background_reused: u64 = 0,
    move_background_completed: u64 = 0,
    move_background_readbacks: u64 = 0,
    move_background_readback_failed: u64 = 0,
    window_held_pending: bool = false,
    move_window_repainted: u64 = 0,
    move_window_background_changed: u64 = 0,
    move_window_reused: u64 = 0,
    move_window_completed: u64 = 0,
    move_window_readbacks: u64 = 0,
    move_window_readback_failed: u64 = 0,
    overlay_modifier_experiment: bool = false,
    overlay_modifier_proof: bool = false,
    overlay_modifier_requests: [2]u64 = @splat(0),
    overlay_modifier_presented: [2]u64 = @splat(0),
    overlay_modifier_readbacks: [2]u64 = @splat(0),
    overlay_modifier_actual: ?u64 = null,
    overlay_modifier_mixed: bool = false,
    overlay_modifier_failed: u64 = 0,
    resize_capacity_disabled: bool = false,
    resize_capacity_retire: bool = false,
    resize_capacity_refusals: u64 = 0,
    resize_capacity_cropped: u64 = 0,
    resize_capacity_readbacks: u64 = 0,
    resize_capacity_peak_pixels: u64 = 0,
    resize_capacity_proofs: u64 = 0,
    resize_capacity_shrink_proofs: u64 = 0,
    resize_capacity_proof_ns: u64 = 0,
    resize_padded_disabled: bool = false,
    resize_padded_blend: bool = false,
    resize_padded_refusals: u64 = 0,
    resize_padded_allocations: u64 = 0,
    resize_padded_completed: u64 = 0,
    resize_padded_readbacks: u64 = 0,
    resize_padded_plane_proofs: u64 = 0,
    resize_padded_readback_slots: u8 = 0,
    resize_padded_alloc_proofs: u64 = 0,
    resize_padded_shrink_proofs: u64 = 0,
    resize_padded_slots: u8 = 0,
    resize_padded_shrink_slots: u8 = 0,
    resize_padded_proof_ns: u64 = 0,
    resize_plane_changes: u64 = 0,
    resize_plane_same: u64 = 0,
    plane_x: i32 = 0,
    plane_y: i32 = 0,
    resize_allocations: u64 = 0,
    resize_alloc_ns: u64 = 0,
    resize_render_ns: u64 = 0,
    resize_background_ns: u64 = 0,
    resize_test_calls: u64 = 0,
    resize_test_ns: u64 = 0,
    resize_commit_ns: u64 = 0,
    reused: u64 = 0,
    reused_completed: u64 = 0,
    repainted: u64 = 0,
    reuse_rejected: u64 = 0,
    primary_fb: u32 = 0,
    check_reuse: bool = false,
    readbacks: u64 = 0,
    readback_failed: u64 = 0,
    edge_pending: bool = false,
    queued_ns: u64 = 0,
    edge_attempted: u64 = 0,
    edge_accepted: u64 = 0,
    edge_completed: u64 = 0,
    edge_rejected: u64 = 0,
    clipped_window_pending: bool = false,
    clipped_window_attempted: u64 = 0,
    clipped_window_accepted: u64 = 0,
    clipped_window_completed: u64 = 0,
    clipped_window_rejected: u64 = 0,
    resize_attempts: u64 = 0,
    resize_deferred: u64 = 0,
    resize_rejected: u64 = 0,
    resize_accepted: u64 = 0,
    resize_completed: u64 = 0,
    resize_size_changes: u64 = 0,
    resize_current: u64 = 0,
    resize_waiting: u64 = 0,
    resize_max_gap_px: u64 = 0,
    resize_readbacks: u64 = 0,
    resize_readback_failed: u64 = 0,
    resize_pending: ?window_model.ResizeFrame = null,
    resize_changed: bool = false,
    resize_id: u64 = 0,
    resize_initial: window_model.Box = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    resize_last: window_model.Box = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    last_rect: c.struct_rediwm_snap = .{},
    last_cursor: c.struct_rediwm_snap = .{},

    pub fn init(self: *Live, fd: c_int, path: *const Path) bool {
        if (self.primary != null) return true;
        if (c.drmSetClientCap(fd, c.DRM_CLIENT_CAP_ATOMIC, 1) != 0) return false;
        defer if (self.primary == null) {
            _ = c.drmSetClientCap(fd, c.DRM_CLIENT_CAP_ATOMIC, 0);
        };
        var width: u64 = 0;
        var height: u64 = 0;
        if (c.drmGetCap(fd, c.DRM_CAP_CURSOR_WIDTH, &width) != 0 or c.drmGetCap(fd, c.DRM_CAP_CURSOR_HEIGHT, &height) != 0 or
            width == 0 or height == 0 or width > c.MAX_SIDE or height > c.MAX_SIDE) return false;
        const chosen = select(fd, path, c.DRM_FORMAT_ARGB8888, true) orelse return false;
        const primary = Plane.init(fd, chosen.primary) orelse return false;
        const overlay = Plane.init(fd, chosen.overlay) orelse return false;
        const arrow = cursorPlane(fd, path, true) orelse return false;
        if ((property(fd, arrow.id, "zpos") orelse return false).value <= (property(fd, overlay.id, "zpos") orelse return false).value) return false;
        self.primary = primary;
        self.overlay = overlay;
        self.cursor = arrow;
        self.cw = @intCast(width);
        self.ch = @intCast(height);
        return true;
    }

    pub fn refuse(self: *Live, reason: Reject) bool {
        self.reasons[@backingInt(reason)] += 1;
        return false;
    }

    fn refuseCapacity(self: *Live, cropped: bool, reason: Reject) bool {
        if (cropped) {
            self.resize_capacity_disabled = true;
            self.resize_capacity_refusals += 1;
        }
        return self.refuse(reason);
    }

    pub fn refusePadded(self: *Live, padded: bool, reason: Reject) bool {
        if (padded) {
            self.resize_padded_disabled = true;
            self.resize_padded_refusals += 1;
        }
        return self.refuse(reason);
    }

    pub fn refuseResize(self: *Live, padded: bool, cropped: bool, reason: Reject) bool {
        if (padded) return self.refusePadded(true, reason);
        return self.refuseCapacity(cropped, reason);
    }

    pub fn resizeCandidate(self: *Live, grab: *const c.struct_grab) ?window_model.ResizeFrame {
        self.resize_attempts += 1;
        const window: *c.struct_surface = grab.target;
        const initial = windowBox(grab.initial);
        if (self.resize_id != window.map_id or !std.meta.eql(self.resize_initial, initial)) {
            self.resize_id = window.map_id;
            self.resize_initial = initial;
            self.resize_last = initial;
        }
        // A Wayland configure is not a buffer commit. Wait for the client
        // to enter RESIZING; the scene then contains its actual geometry.
        if (window.top != null and window.window.ack.state == c.XDG_TOPLEVEL_STATE_RESIZING) {
            if (window_model.resizeFrame(initial, windowBox(grab.requested), windowBox(c.window_bounds(window)), grab.edges)) |frame| return frame;
        }
        self.resize_deferred += 1;
        return null;
    }

    pub fn resizeAccepted(self: *Live, frame: window_model.ResizeFrame) void {
        self.resize_accepted += 1;
        self.resize_pending = frame;
        self.resize_changed = frame.box.width != self.resize_last.width or frame.box.height != self.resize_last.height;
        self.resize_last = frame.box;
    }

    // Sample the actual DRM state after completion, not just a request.
    // Compare cached property IDs in one read, including both source and
    // destination size. Both cropped and padded scanout use 1:1 geometry.
    fn checkResizePlane(self: *Live, fd: c_int) bool {
        const plane = self.overlay.?;
        const props: *c.drmModeObjectProperties = c.drmModeObjectGetProperties(fd, plane.id, c.DRM_MODE_OBJECT_PLANE) orelse return false;
        defer c.drmModeFreeObjectProperties(props);
        const visible = &self.slots[self.window_slots.front];
        const extent = visible.plane_extent;
        const ids = [_]u32{ plane.fb, plane.src_x, plane.src_y, plane.src_w, plane.src_h, plane.w, plane.h, plane.x, plane.y };
        const values = [_]u64{ c.kms_overlay_fb(visible.window), 0, 0, @as(u64, extent.width) << 16, @as(u64, extent.height) << 16, extent.width, extent.height, window_model.signedCoordinate(self.plane_x), window_model.signedCoordinate(self.plane_y) };
        var checked: usize = 0;
        for (0..props.count_props) |i| {
            for (ids, values) |id, expected| {
                if (props.props[i] != id) continue;
                if (props.prop_values[i] != expected) return false;
                checked += 1;
            }
        }
        return checked == ids.len and (!visible.padded or premultipliedPlane(fd, plane.id));
    }

    // A changing lifted window may still share the already presented
    // background. Sample the actual primary plane following completion.
    pub fn moveBackgroundPresented(self: *Live, fd: c_int) bool {
        if (!self.background_held_pending or self.resize_pending != null) return true;
        self.move_background_completed += 1;
        if ((self.move_background_completed - 1) % 16 != 0) return true;
        const actual: *c.drmModePlane = c.drmModeGetPlane(fd, self.primary.?.id) orelse {
            self.move_background_readback_failed += 1;
            return false;
        };
        defer c.drmModeFreePlane(actual);
        if (actual.fb_id != self.primary_fb) {
            self.move_background_readback_failed += 1;
            return false;
        }
        self.move_background_readbacks += 1;
        return true;
    }

    // A background-only redraw must keep both the lifted window and
    // cursor scanout buffers pinned until a later replacement flip.
    pub fn moveWindowPresented(self: *Live, fd: c_int) bool {
        if (!self.window_held_pending) return true;
        self.move_window_completed += 1;
        if ((self.move_window_completed - 1) % 16 != 0) return true;
        const visible = &self.slots[self.window_slots.front];
        const planes = [_]u32{ self.overlay.?.id, self.cursor.?.id, self.primary.?.id };
        const fbs = [_]u32{ c.kms_overlay_fb(visible.window), visible.arrow.fb, self.primary_fb };
        for (planes, fbs) |plane, expected| {
            const actual: *c.drmModePlane = c.drmModeGetPlane(fd, plane) orelse {
                self.move_window_readback_failed += 1;
                return false;
            };
            defer c.drmModeFreePlane(actual);
            if (actual.fb_id != expected) {
                self.move_window_readback_failed += 1;
                return false;
            }
        }
        self.move_window_readbacks += 1;
        return true;
    }

    pub fn resizePresented(self: *Live, fd: c_int) bool {
        const frame = self.resize_pending orelse return true;
        self.resize_pending = null;
        self.resize_completed += 1;
        const visible = &self.slots[self.window_slots.front];
        if (self.overlay_modifier_experiment) {
            const slot = self.window_slots.front;
            const actual = c.kms_overlay_modifier(visible.window);
            if (self.overlay_modifier_actual) |previous| {
                if (previous != actual) self.overlay_modifier_mixed = true;
            } else self.overlay_modifier_actual = actual;
            self.overlay_modifier_presented[slot] += 1;
            // Check actual FB and 1:1 source/CRTC bounds on both alternating
            // slots independently; the ordinary cadence can sample one slot.
            if (self.overlay_modifier_presented[slot] % 64 == 1) {
                if (!self.checkResizePlane(fd)) {
                    self.overlay_modifier_failed += 1;
                    return false;
                }
                self.overlay_modifier_readbacks[slot] += 1;
            }
        }
        const cropped = !visible.padded and (visible.capacity.width != visible.width or visible.capacity.height != visible.height);
        if (cropped) self.resize_capacity_cropped += 1;
        var verified_this_flip = false;
        if (visible.padded) {
            self.resize_padded_completed += 1;
            // A periodic sample alone can miss one alternating slot, or a
            // capacity transition. Verify every newly qualified allocation
            // on its first actual scanout, including entry at an unchanged size.
            if (!visible.padded_plane_verified) {
                if (!self.checkResizePlane(fd)) {
                    self.resize_readback_failed += 1;
                    return false;
                }
                visible.padded_plane_verified = true;
                verified_this_flip = true;
                self.resize_padded_plane_proofs += 1;
                self.resize_padded_readback_slots |= @as(u8, 1) << self.window_slots.front;
            }
        }
        self.resize_max_gap_px = @max(self.resize_max_gap_px, frame.gap_px);
        if (frame.gap_px == 0) self.resize_current += 1 else self.resize_waiting += 1;
        if (!self.resize_changed) return true;
        self.resize_size_changes += 1;
        // One bounded readback on the first changed size, then every 16.
        if ((self.resize_size_changes - 1) % 16 != 0) return true;
        if (!verified_this_flip and !self.checkResizePlane(fd)) {
            self.resize_readback_failed += 1;
            return false;
        }
        self.resize_readbacks += 1;
        if (cropped) self.resize_capacity_readbacks += 1;
        if (visible.padded) self.resize_padded_readbacks += 1;
        if (self.background_held_pending) {
            const actual: *c.drmModePlane = c.drmModeGetPlane(fd, self.primary.?.id) orelse {
                self.background_readback_failed += 1;
                return false;
            };
            defer c.drmModeFreePlane(actual);
            if (actual.fb_id != self.primary_fb) {
                self.background_readback_failed += 1;
                return false;
            }
            self.background_readbacks += 1;
        }
        return true;
    }

    pub fn positionCandidate(self: *const Live, path: *const Path, head: *const c.struct_output_head, allow_clip: bool, allow_edge: bool, window: *c.struct_surface, arrow: *const c.struct_direct_cursor) bool {
        if (!self.active or head.mode.scale != c.SCALE_UNIT or path.mode.transform != 0 or path.hdr_white != 0 or window.fullscreen or arrow.image == null) return false;
        const history = self.history orelse return false;
        var reason: Reject = undefined;
        const rect = liveBox(head, window, allow_clip, &reason) orelse return false;
        const box = arrow.stamp.position;
        _ = window_model.cursorPlacement(.{ .x = 0, .y = 0, .width = head.pixels.width, .height = head.pixels.height }, windowBox(box), self.cw, self.ch, allow_edge) orelse return false;
        const visible = &self.slots[self.window_slots.front];
        if (visible.window == null or visible.padded or visible.arrow.fb == 0 or visible.stamp.revision != arrow.stamp.revision or
            visible.stamp.position.width != box.width or visible.stamp.position.height != box.height) return false;
        if (rect.x == self.last_rect.x and rect.y == self.last_rect.y and box.x == self.last_cursor.x and box.y == self.last_cursor.y) return false;
        var current: reuse.Snapshot = .{};
        current.take(head, window, rect);
        return history.matches(&current);
    }

    pub const promote = promotion.promote;

    pub fn probeWindowFd(self: *const Live) c_int {
        const slot = self.window_slots.pending orelse return -1;
        return c.kms_overlay_probe_fd(self.slots[slot].window);
    }

    pub fn completeEdge(self: *Live) void {
        if (self.edge_pending) self.edge_completed += 1;
        self.edge_pending = false;
        if (self.clipped_window_pending) self.clipped_window_completed += 1;
        self.clipped_window_pending = false;
    }

    // Read back all three active FBs on the first reuse after a redraw.
    // No extra ioctls on subsequent movement of the exact same buffers.
    pub fn reusedPresented(self: *Live, fd: c_int) bool {
        self.reused_completed += 1;
        if (!self.check_reuse) return true;
        self.check_reuse = false;
        const visible = &self.slots[self.window_slots.front];
        const planes = [_]u32{ self.primary.?.id, self.overlay.?.id, self.cursor.?.id };
        const fbs = [_]u32{ self.primary_fb, c.kms_overlay_fb(visible.window), visible.arrow.fb };
        for (planes, fbs) |plane, fb| {
            const readback: *c.drmModePlane = c.drmModeGetPlane(fd, plane) orelse {
                self.readback_failed += 1;
                return false;
            };
            defer c.drmModeFreePlane(readback);
            if (readback.fb_id != fb) {
                self.readback_failed += 1;
                return false;
            }
        }
        self.readbacks += 1;
        return true;
    }

    // The replacement primary contains the window AND software cursor.
    // Detach both auxiliary planes in the same flip, not in a separate ioctl.
    pub fn demote(self: *Live, fd: c_int, crtc: u32, fb: u32, cookie: *anyopaque, timing: ?*Timing.Trace) bool {
        const request: Request = c.drmModeAtomicAlloc() orelse return false;
        defer c.drmModeAtomicFree(request);
        const primary = self.primary.?;
        const overlay = self.overlay.?;
        const arrow = self.cursor.?;
        if (fb == 0 or !primary.add(request, primary.fb, fb) or !overlay.add(request, overlay.fb, 0) or
            !overlay.add(request, overlay.crtc, 0) or !arrow.add(request, arrow.fb, 0) or !arrow.add(request, arrow.crtc, 0)) return false;
        self.queued_ns = queueLiveAtomic(fd, crtc, request, cookie, timing, .demote, null) orelse return false;
        self.active = false;
        self.position_only_pending = false;
        self.background_held_pending = false;
        self.window_held_pending = false;
        if (self.history) |history| history.valid = false;
        if (self.background_slots) |slots| {
            for (slots) |*snapshot| snapshot.valid = false;
        }
        self.demoting = true;
        self.exited += 1;
        return true;
    }

    // The atomic detach has been presented; neither auxiliary buffer is
    // scanned out. Release the padded pair instead of pinning peak resize
    // memory into idle or carrying it into the next grab.
    pub fn retireCapacity(self: *Live, gpu: ?*c.struct_kms_gpu) void {
        if (!self.resize_capacity_retire) return;
        self.resize_capacity_retire = false;
        for (&self.slots) |*slot| {
            c.kms_overlay_destroy(gpu, slot.window);
            slot.window = null;
            slot.capacity = .{};
            slot.plane_extent = .{};
            slot.padded = false;
            slot.padded_proven = false;
            slot.padded_shrink_proven = false;
            slot.padded_plane_verified = false;
            slot.width = 0;
            slot.height = 0;
        }
    }

    pub fn stop(self: *Live, fd: c_int) bool {
        if (self.active or self.demoting) {
            if (!detachPair(fd, self.overlay.?, self.cursor.?)) return false;
            self.active = false;
            self.demoting = false;
        }
        return true;
    }

    pub fn release(self: *Live, fd: c_int, gpu: ?*c.struct_kms_gpu) void {
        if (self.history) |history| std.heap.c_allocator.destroy(history);
        self.history = null;
        if (self.background_slots) |slots| std.heap.c_allocator.destroy(slots);
        self.background_slots = null;
        std.debug.print("clint-live-overlay background-damage full={d} partial={d} pixels={d} extent_pixels={d} slot0={d} slot1={d} proof0={d} proof1={d} failed={d}\n", .{
            self.damage_full, self.damage_partial, self.damage_pixels, self.damage_extent_pixels, self.damage_partial_slots[0], self.damage_partial_slots[1], self.damage_proved[0], self.damage_proved[1], self.damage_failed,
        });
        for (&self.slots) |*slot| slot.clear(fd, gpu);
        if (self.primary != null) _ = c.drmSetClientCap(fd, c.DRM_CLIENT_CAP_ATOMIC, 0);
        // One bounded summary per controller, not logging on each frame.
        const r = self.reasons;
        std.debug.print("clint-live-overlay rejections geometry={d} occluded={d} no_content={d} mode={d} no_cursor={d} planes={d} cursor_bounds={d} allocation={d} window_render={d} cursor_buffer={d} background={d} request={d} test_commit={d} commit={d}\n", .{ r[@backingInt(Reject.geometry)], r[@backingInt(Reject.occluded)], r[@backingInt(Reject.no_content)], r[@backingInt(Reject.mode)], r[@backingInt(Reject.no_cursor)], r[@backingInt(Reject.planes)], r[@backingInt(Reject.cursor_bounds)], r[@backingInt(Reject.allocation)], r[@backingInt(Reject.window_render)], r[@backingInt(Reject.cursor_buffer)], r[@backingInt(Reject.background)], r[@backingInt(Reject.request)], r[@backingInt(Reject.test_commit)], r[@backingInt(Reject.commit)] });
        std.debug.print("clint-live-overlay move-background repainted={d} reused={d} completed={d} readbacks={d} readback_failed={d}\n", .{
            self.move_background_repainted, self.move_background_reused, self.move_background_completed, self.move_background_readbacks, self.move_background_readback_failed,
        });
        std.debug.print("clint-live-overlay move-window repainted={d} reused={d} completed={d} readbacks={d} readback_failed={d} background_changed={d}\n", .{
            self.move_window_repainted, self.move_window_reused, self.move_window_completed, self.move_window_readbacks, self.move_window_readback_failed, self.move_window_background_changed,
        });
        if (self.overlay_modifier_experiment) std.debug.print("clint-overlay-modifier presented modifier={x} mixed={d} slot0={d} slot1={d} readback0={d} readback1={d} failed={d}\n", .{
            self.overlay_modifier_actual orelse c.NATIVE_MOD_INVALID, @intFromBool(self.overlay_modifier_mixed),
            self.overlay_modifier_presented[0],                       self.overlay_modifier_presented[1],
            self.overlay_modifier_readbacks[0],                       self.overlay_modifier_readbacks[1],
            self.overlay_modifier_failed,
        });
        std.debug.print("clint-live-overlay resize-capacity cropped={d} readbacks={d} refusals={d} disabled={d} peak_pixels={d} proofs={d} shrink_proofs={d} proof_us={d}\n", .{ self.resize_capacity_cropped, self.resize_capacity_readbacks, self.resize_capacity_refusals, @intFromBool(self.resize_capacity_disabled), self.resize_capacity_peak_pixels, self.resize_capacity_proofs, self.resize_capacity_shrink_proofs, self.resize_capacity_proof_ns / 1000 });
        std.debug.print("clint-live-overlay resize-padded completed={d} readbacks={d} refusals={d} disabled={d} blend={d} allocations={d} alloc_proofs={d} shrink_proofs={d} slots={d} shrink_slots={d} plane_proofs={d} readback_slots={d} proof_us={d} plane_changed={d} plane_same={d}\n", .{
            self.resize_padded_completed,    self.resize_padded_readbacks,      self.resize_padded_refusals,        @intFromBool(self.resize_padded_disabled), @intFromBool(self.resize_padded_blend),
            self.resize_padded_allocations,  self.resize_padded_alloc_proofs,   self.resize_padded_shrink_proofs,   self.resize_padded_slots,                  self.resize_padded_shrink_slots,
            self.resize_padded_plane_proofs, self.resize_padded_readback_slots, self.resize_padded_proof_ns / 1000, self.resize_plane_changes,                 self.resize_plane_same,
        });
        std.debug.print("clint-live-overlay resize-cost allocations={d} alloc_total_us={d} window_render_total_us={d} background_repainted={d} background_reused={d} background_completed={d} background_total_us={d} background_readbacks={d} background_readback_failed={d} test_calls={d} test_total_us={d} commit_total_us={d}\n", .{ self.resize_allocations, self.resize_alloc_ns / 1000, self.resize_render_ns / 1000, self.background_repainted, self.background_reused, self.background_completed, self.resize_background_ns / 1000, self.background_readbacks, self.background_readback_failed, self.resize_test_calls, self.resize_test_ns / 1000, self.resize_commit_ns / 1000 });
        std.debug.print("clint-live-overlay resize attempts={d} deferred={d} rejected={d} accepted={d} completed={d} size_changes={d} current={d} waiting={d} max_gap_px={d} readbacks={d} readback_failed={d}\n", .{ self.resize_attempts, self.resize_deferred, self.resize_rejected, self.resize_accepted, self.resize_completed, self.resize_size_changes, self.resize_current, self.resize_waiting, self.resize_max_gap_px, self.resize_readbacks, self.resize_readback_failed });
        std.debug.print("clint-live-overlay summary entered={d} frames={d} exited={d} rejected={d} completed={d} restored={d} repainted={d} reused={d} reused_completed={d} reuse_rejected={d} readbacks={d} readback_failed={d} edge_attempted={d} edge_accepted={d} edge_completed={d} edge_rejected={d} window_clip_attempted={d} window_clip_accepted={d} window_clip_completed={d} window_clip_rejected={d}\n", .{ self.entered, self.frames, self.exited, self.rejected, self.completed, self.restored, self.repainted, self.reused, self.reused_completed, self.reuse_rejected, self.readbacks, self.readback_failed, self.edge_attempted, self.edge_accepted, self.edge_completed, self.edge_rejected, self.clipped_window_attempted, self.clipped_window_accepted, self.clipped_window_completed, self.clipped_window_rejected });
    }
};
