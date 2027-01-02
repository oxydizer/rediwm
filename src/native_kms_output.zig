// One controller alternates between two dumb buffers, or between GPU
// buffers when a renderer owns them. A buffer on screen is never written.
const std = @import("std");
const c = @import("native_scene");
const Kms = @import("native_kms.zig").Kms;
const Admission = @import("native_scanout_admission.zig");
const Timing = @import("native_kms_timing.zig");
const CursorLatency = @import("native_cursor_latency.zig");
const cursor_trace = @import("native_cursor_trace.zig");
const Fence = @import("native_kms_fence.zig");
const Frame = @import("native_kms_frame.zig");
const Gamma = @import("native_kms_gamma.zig");
const Vrr = @import("native_kms_vrr.zig");
const native_game = @import("native_game.zig");
const Backoff = @import("output/tearing_policy.zig").Backoff;
const dmabuf_sync = @import("platform").dmabuf_sync;
const nowNs = @import("platform").clock.monotonicNs;
const Server = c.struct_server;
const Box = c.struct_rediwm_snap;
const Cursor = c.struct_direct_cursor;
const Image = ?*c.pixman_image_t;
pub const has_gpu = @hasDecl(c, "kms_gpu_create");
const Gpu = if (has_gpu) ?*c.struct_kms_gpu else ?*anyopaque;
const LiveOverlay = if (has_gpu) @import("native_kms_overlay.zig").Live else struct {};
const Hdr = if (has_gpu) ?*c.struct_kms_hdr else ?*anyopaque;

const Scanout = struct {
    handle: u32 = 0,
    pitch: u32 = 0,
    fb: u32 = 0,
    size: u64 = 0,
    pixels: ?*anyopaque = null,
    target: Image = null,
    cursor: c.struct_cursor_stamp = .{},

    // A partial allocation stays recorded; discard releases what exists.
    fn allocate(self: *Scanout, fd: c_int, width: u32, height: u32) bool {
        if (c.drmModeCreateDumbBuffer(fd, width, height, 32, 0, &self.handle, &self.pitch, &self.size) != 0) return false;
        if (self.pitch < width * 4 or self.size < @as(u64, height) * self.pitch) return false;
        var offset: u64 = undefined;
        if (c.drmModeMapDumbBuffer(fd, self.handle, &offset) != 0) return false;
        const pixels = c.mmap(null, self.size, c.PROT_READ | c.PROT_WRITE, c.MAP_SHARED, fd, @bitCast(offset));
        if (@intFromPtr(pixels) == std.math.maxInt(usize)) return false;
        self.pixels = pixels;
        self.target = c.pixman_image_create_bits(c.PIXMAN_x8r8g8b8, @intCast(width), @intCast(height), @ptrCast(@alignCast(pixels)), @intCast(self.pitch)) orelse return false;
        const handles = [4]u32{ self.handle, 0, 0, 0 };
        const pitches = [4]u32{ self.pitch, 0, 0, 0 };
        const offsets: [4]u32 = @splat(0);
        return c.drmModeAddFB2(fd, width, height, c.DRM_FORMAT_XRGB8888, &handles, &pitches, &offsets, &self.fb, 0) == 0;
    }

    fn discard(self: *Scanout, fd: c_int) void {
        if (self.fb != 0) _ = c.drmModeRmFB(fd, self.fb);
        if (self.target) |target| _ = c.pixman_image_unref(target);
        if (self.pixels) |pixels| _ = c.munmap(pixels, self.size);
        if (self.handle != 0) _ = c.drmModeDestroyDumbBuffer(fd, self.handle);
        self.* = .{};
    }
};

fn same(a: Box, b: Box) bool {
    return a.width == b.width and a.height == b.height;
}

const SampleReceipt = struct { epoch: u64, layout: u64 };

fn sampleCopy(source: Image, x: i32, y: i32, width: u32, height: u32, result: []u32) bool {
    const image = source orelse return false;
    if (x < 0 or y < 0 or width == 0 or height == 0 or width > 1024 or height > 1024 or
        @as(i64, x) + width > c.pixman_image_get_width(image) or @as(i64, y) + height > c.pixman_image_get_height(image) or
        result.len != @as(usize, width) * height or result.len > 32768 or
        c.pixman_image_get_format(image) != c.PIXMAN_x8r8g8b8) return false;
    const stride_bytes = c.pixman_image_get_stride(image);
    if (stride_bytes <= 0 or @mod(stride_bytes, 4) != 0) return false;
    const stride: usize = @intCast(@divTrunc(stride_bytes, 4));
    if (stride < @as(usize, @intCast(x)) + width) return false;
    const pixels = c.pixman_image_get_data(image);
    if (pixels == null) return false;
    for (0..height) |row| {
        const start = (@as(usize, @intCast(y)) + row) * stride + @as(usize, @intCast(x));
        for (0..width) |column| {
            // XRGB's unused high byte is unspecified. The displayed RGB
            // scanout is opaque, matching Classic's packed AARRGGBB.
            result[row * width + column] = 0xff000000 | (pixels[start + column] & 0x00ffffff);
        }
    }
    return true;
}

test "software sample uses presented row stride, crop and opaque XRGB packing" {
    const t = std.testing;
    var pixels: [8]u32 = .{ 0x11223344, 0x00556677, 0xdeadcafe, 0xdeadcafe, 0x99887766, 0x00abcdef, 0xdeadcafe, 0xdeadcafe };
    const image = c.pixman_image_create_bits(c.PIXMAN_x8r8g8b8, 2, 2, &pixels, 16) orelse return error.OutOfMemory;
    defer _ = c.pixman_image_unref(image);
    var sample: [2]u32 = undefined;
    try t.expect(sampleCopy(image, 1, 0, 1, 2, &sample));
    try t.expectEqualSlices(u32, &.{ 0xff556677, 0xffabcdef }, &sample);
    try t.expect(!sampleCopy(image, -1, 0, 1, 2, &sample));
    try t.expect(!sampleCopy(image, 2, 0, 1, 2, &sample));
}

// Opt-in diagnostic only. A submitted frame is not evidence until its DRM
// page-flip callback completes. No modeset, keep or failed queue counts.
const ScanoutTrace = struct {
    const Kind = enum { composed, direct };
    enabled: bool = false,
    queued: ?Kind = null,
    front: ?Kind = null,
    composed: u64 = 0,
    direct: u64 = 0,
    admission: Admission.History = .{},
    deferred_admission: Admission.Deferred = .{},

    fn submit(self: *ScanoutTrace, bypass: bool) void {
        if (!self.enabled) return;
        std.debug.assert(self.queued == null);
        self.queued = if (bypass) .direct else .composed;
    }

    fn presented(self: *ScanoutTrace) ?Kind {
        if (!self.enabled) return null;
        const kind = self.queued orelse return null;
        self.queued = null;
        switch (kind) {
            .composed => self.composed +|= 1,
            .direct => self.direct +|= 1,
        }
        if (self.front == kind) return null;
        self.front = kind;
        return kind;
    }
};

test "KMS scanout trace reports only completed mode transitions" {
    const t = std.testing;
    var trace: ScanoutTrace = .{};
    trace.submit(true);
    try t.expect(trace.presented() == null);
    try t.expectEqual(@as(u64, 0), trace.direct);
    trace = .{ .enabled = true };
    trace.submit(false);
    try t.expect(trace.front == null);
    try t.expectEqual(ScanoutTrace.Kind.composed, trace.presented().?);
    trace.submit(true);
    try t.expectEqual(@as(u64, 0), trace.direct);
    try t.expectEqual(ScanoutTrace.Kind.direct, trace.presented().?);
    trace.submit(true);
    try t.expect(trace.presented() == null);
    trace.submit(false);
    try t.expectEqual(ScanoutTrace.Kind.composed, trace.presented().?);
    trace.submit(true);
    try t.expectEqual(ScanoutTrace.Kind.direct, trace.presented().?);
    try t.expect(trace.presented() == null);
    trace.submit(false); // abandoned during teardown
    try t.expectEqual(@as(u64, 2), trace.composed);
    try t.expectEqual(@as(u64, 3), trace.direct);
    trace = .{ .enabled = true };
    trace.submit(false);
    try t.expectEqual(ScanoutTrace.Kind.composed, trace.presented().?);
    // A held admission still has no completed flip, even after DRM queues it.
    trace.deferred_admission.hold(.{ .draws = 1 });
    trace.submit(true);
    try t.expectEqual(@as(u64, 0), trace.direct);
    try t.expectEqual(Admission.Reason.accepted, trace.deferred_admission.resolve(true).?.reason);
    try t.expectEqual(@as(u64, 0), trace.direct);
    try t.expectEqual(ScanoutTrace.Kind.direct, trace.presented().?);
    trace.deferred_admission.hold(.{ .draws = 1 });
    trace.submit(true);
    try t.expectEqual(Admission.Reason.flip_refused, trace.deferred_admission.resolve(false).?.reason);
    // No callback for this refusal: the summary will count it as abandoned.
    try t.expect(trace.queued != null);
    try t.expectEqual(@as(u64, 1), trace.direct);
}

pub const Controller = struct {
    kms: *Kms,
    index: c_uint,
    path: c.struct_kms_path,
    buffers: [2]Scanout = @splat(.{}),
    gpu: Gpu = null,
    hdr: Hdr = null,
    limits: c.struct_hdr_limits = .{},
    gpu_front: bool = false,
    gpu_pending: bool = false,
    bypass: bool = false,
    scanout_trace: ScanoutTrace = .{},
    disabled: bool = false,
    hardware_cursor: bool = false,
    hardware_front: bool = false,
    cursor_diagnostics: bool = false,
    cursor_hardware_frames: u64 = 0,
    cursor_software_frames: u64 = 0,
    cursor_hidden_frames: u64 = 0,
    cursor_promoted_frames: u64 = 0,
    cursor_demoted_frames: u64 = 0,
    live: LiveOverlay = .{},
    overlay_window_gate: @import("native_overlay_window.zig").Gate = .{},
    cursor_latency: CursorLatency.Trace = .{},
    previous: Image = null,
    rotated: Image = null,
    to_device: c.pixman_transform_t = .{},
    repair: Box = .{},
    pending_damage: Box = .{},
    front: u1 = 0,
    enabled: bool = false,
    // A blank frame proved the mode, before the first real one.
    tried: bool = false,
    // The driver took neither the mode nor this display's first frame.
    refused: bool = false,
    // From the settings; the controller may not have it.
    wanted_white: f32 = 0,
    pending: bool = false,
    dirty: bool = false,
    // The controller keeps a table when we leave.
    gamma: Gamma = .{},
    vrr: Vrr = .{},
    route: ?Frame.Route = null,
    was_busy: bool = false,
    // The rate that the timing samples are about.
    timed_variable: bool = false,
    // The display went from HDR to SDR, which has a table again.
    gamma_due: bool = false,
    // A frame the controller had no time for. It counts as pending, and its
    // flip is asked for again by a one-shot timer.
    held: ?u32 = null,
    held_left: u8 = 0,
    held_timer: ?*c.wl_event_source = null,
    feedback: c.struct_wl_list = .{},
    sequence: u64 = 0,
    lock_epoch: u64 = 0,
    covered_epoch: u64 = 0,
    capture_ticket: u64 = 0,
    barrier_serial: u64 = 0,
    frame_receipt: @import("native_frame_receipt.zig").Ticket = .{},
    sample_submitted: ?SampleReceipt = null,
    sample_front: ?SampleReceipt = null,
    timing: Timing.Trace = .{},
    move_latency: @import("native_kms_move_latency.zig").Trace = .{},
    move_queue_ns: u64 = 0,
    probe_fences: [2]?c_int = @splat(null),
    // Drivers may refuse to tear with some buffers, or always.
    tearing: Backoff = .{},
    // The queued frame does not wait for the refresh. Whether the picture
    // tears then, nobody tells.
    immediate: bool = false,
    // The game in the last frame, and how many pictures it had made.
    game: u64 = 0,
    game_pictures: u64 = 0,
    hurried: u64 = 0,
    hurry_refused: u64 = 0,

    pub fn samplePresented(self: *Controller, x: i32, y: i32, width: u32, height: u32, result: []u32, epoch: u64, layout: u64) bool {
        const front = self.sample_front orelse return false;
        if (front.epoch != epoch or front.layout != layout or !self.enabled or self.refused or self.disabled or self.pending or
            self.gpu_front or self.hardware_front or self.bypass or self.hdr != null or self.path.mode.transform != 0) return false;
        return sampleCopy(self.buffers[self.front].target, x, y, width, height, result);
    }

    fn head(self: *Controller) *c.struct_output_head {
        return &self.kms.server.heads[self.index];
    }

    pub fn prepare(self: *Controller) bool {
        const fd = self.kms.fd;
        const cursor_diag = c.getenv("REDIWM_NATIVE_CURSOR_DIAGNOSTICS");
        self.cursor_diagnostics = cursor_diag != null and c.strcmp(cursor_diag, "1") == 0;
        const scanout_trace = c.getenv("REDIWM_NATIVE_SCANOUT_TRACE");
        self.scanout_trace = .{ .enabled = scanout_trace != null and c.strcmp(scanout_trace, "1") == 0 };
        if (self.kms.timing_enabled) self.startTiming();
        if (has_gpu) {
            self.hdr = c.kms_hdr_create(fd, &self.path, &self.limits);
            self.path.hdr_white = if (self.hdr != null) self.limits.white else 0;
            self.gpu = c.kms_gpu_create(self.kms.server, fd, &self.path, self.index);
            if (self.gpu == null and self.hdr != null) {
                self.dropHdr();
                self.path.hdr_white = 0;
                self.gpu = c.kms_gpu_create(self.kms.server, fd, &self.path, self.index);
            }
        }
        const mode = &self.path.mode;
        return self.prepareImage() and
            self.buffers[0].allocate(fd, @intCast(mode.width), @intCast(mode.height)) and
            self.buffers[1].allocate(fd, @intCast(mode.width), @intCast(mode.height));
    }

    fn startTiming(self: *Controller) void {
        self.move_latency = .{};
        // A variable rate has no period and no next refresh to be late for.
        const variable = self.timed_variable;
        self.timing = Timing.Trace.init(nowNs(), if (variable) 0 else @intCast(@max(0, self.path.mode.refresh_mhz)));
        self.timing.target_enabled = self.kms.target_timing_enabled and !variable;
        if (self.kms.move_probe_enabled and self.path.mode.refresh_mhz > 0 and !variable)
            self.move_latency.period_ns = 1_000_000_000_000 / @as(u64, @intCast(self.path.mode.refresh_mhz));
        self.timing.fence_enabled = self.kms.fence_timing_enabled;
        self.timing.causal_enabled = self.kms.causal_enabled;
        self.timing.availability_enabled = self.kms.availability_enabled;
        self.timing.origin_enabled = self.kms.origin_enabled;
    }

    fn reportTiming(self: *Controller) void {
        if (!self.kms.timing_enabled or self.timing.started_ns == 0) return;
        if (self.kms.move_probe_enabled) {
            self.move_latency.stop();
            self.move_latency.report(self.index, self.path.connector);
        }
        self.timing.stop();
        self.timing.report(self.index, self.path.connector, nowNs());
        self.timing.started_ns = 0;
        if (self.hurried != 0 or self.hurry_refused != 0)
            std.debug.print("clint-async-flips head={d} variable={d} accepted={d} refused={d}\n", .{ self.index, @intFromBool(self.timed_variable), self.hurried, self.hurry_refused });
        self.hurried = 0;
        self.hurry_refused = 0;
    }

    // Keep the desktop and its capture upright. The rotated source aliases
    // the same CPU pixels, with the inverse matrix used to map damage.
    fn prepareImage(self: *Controller) bool {
        const box = self.head().pixels;
        self.previous = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, box.width, box.height, null, 0) orelse return false;
        const mode = &self.path.mode;
        if (mode.transform == 0) return true;
        var matrix: c.pixman_transform_t = undefined;
        const view: c.struct_rediwm_source_box = .{ .width = @floatFromInt(mode.width), .height = @floatFromInt(mode.height) };
        if (!c.pixel_mapping(mode.transform, box.width, box.height, view, mode.width, mode.height, &matrix, null) or
            c.pixman_transform_invert(&self.to_device, &matrix) == 0) return false;
        self.rotated = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, box.width, box.height, c.pixman_image_get_data(self.previous), c.pixman_image_get_stride(self.previous)) orelse return false;
        return c.pixman_image_set_transform(self.rotated, &matrix) != 0;
    }

    pub fn startPrimaryModifier(self: *Controller) bool {
        if (!has_gpu) return false;
        if (!self.enabled or self.pending or !self.gpu_front or self.hdr != null or self.bypass or self.path.mode.transform != 0) return false;
        const cursor = c.direct_input_cursor(self.kms.input, self.head(), null);
        return c.kms_gpu_start_primary_modifier(self.gpu, &self.path, self.front, if (self.hardware_front) null else &cursor);
    }

    pub fn probeModifiers(self: *Controller) bool {
        if (!has_gpu) return false;
        if (!self.enabled or self.pending or !self.gpu_front or self.hdr != null or self.bypass or self.path.mode.transform != 0) return false;
        return c.kms_gpu_probe_modifiers(self.gpu, &self.path, self.front);
    }

    pub fn probeOverlay(self: *Controller, pointer: bool) bool {
        if (!has_gpu) return false;
        if (!self.enabled or self.pending or !self.gpu_front or self.hdr != null or self.bypass or self.path.mode.transform != 0) return false;
        if (!c.kms_cursor_hide(self.gpu)) return false;
        self.hardware_cursor = false;
        self.hardware_front = false;
        self.buffers[self.front].cursor = .{};
        const probe = @import("native_kms_overlay_probe.zig");
        return if (pointer) probe.runPointer(self.kms.fd, &self.path, self.kms.input, self.head()) else probe.run(self.kms.fd, &self.path);
    }

    fn gammaSource(self: *const Controller, leaving: bool) Gamma.Source {
        return .{ .host = self.kms.host, .enabled = !leaving and self.enabled and self.hdr == null };
    }

    /// After the first frame of a mode, which waited for the hardware too.
    pub fn startExtras(self: *Controller) void {
        self.route = Frame.Route.init(self.kms.fd, &self.path);
        // A controller can start while locked (software first frame). Read
        // its physical capability now; feedback itself stays off until
        // unlock. usesGpu() deliberately excludes a locked SDR output.
        if (has_gpu and self.gpu != null and !self.disabled and self.hdr == null and !self.kms.primary_modifier) {
            if (self.route) |route| @import("native_kms_gpu.zig").scanoutOffer(self.gpu, route.plane);
        }
        Frame.startRate(&self.vrr, self.kms.fd, &self.path, @fromBackingInt(@intCast(self.path.vrr)), self.route != null);
        if (self.vrr.on) self.segmentTiming();
        self.gamma.init(self.kms.fd, &self.path, self.route != null);
        if (self.hdr != null) self.gamma.cleared(self.kms.fd) else self.gamma.setNow(self.kms.fd, &self.path, self.gammaSource(false));
    }

    /// The colors changed. The next frame takes them along.
    pub fn updateGamma(self: *Controller) void {
        if (!self.enabled or self.hdr != null) return;
        if (self.gamma.prepare(self.kms.fd, &self.path, self.gammaSource(false))) self.dirty = true;
    }

    pub fn gammaState(self: *Controller) ?c.struct_desktop_gamma {
        return self.gamma.state(&self.path, self.gammaSource(false));
    }

    fn dropHdr(self: *Controller) void {
        c.kms_hdr_destroy(self.hdr);
        self.hdr = null;
    }

    // Leave scanout before any controller releases its buffers.
    pub fn stop(self: *Controller) void {
        const server = self.kms.server;
        if (self.held_timer) |timer| _ = c.wl_event_source_remove(timer);
        self.held_timer = null;
        self.held = null;
        // The next session must not inherit our colors, nor our rate. A card that
        // is gone takes nothing any more; whoever has it sets its own.
        const ours = self.enabled and !self.kms.lost();
        if (ours) Frame.stopRate(&self.vrr, self.kms.fd, &self.path) else self.vrr = .{};
        self.gamma.forget(self.kms.fd);
        if (ours and self.hdr == null and self.gamma.tinted()) self.gamma.setNow(self.kms.fd, &self.path, self.gammaSource(true));
        self.closeProbe();
        if (self.scanout_trace.enabled) {
            std.debug.print("clint-scanout-summary head={d} connector={d} completed_direct={d} completed_composed={d} abandoned={d}\n", .{ self.index, self.path.connector, self.scanout_trace.direct, self.scanout_trace.composed, @intFromBool(self.scanout_trace.queued != null) });
            self.scanout_trace = .{};
        }
        if (self.cursor_diagnostics) {
            const mode = self.path.mode;
            std.debug.print("clint-cursor-frames head={d} width={d} height={d} scale120={d} hardware={d} software={d} hidden={d} promoted={d} demoted={d}\n", .{
                self.index,                mode.width,                  mode.height,                mode.scale, self.cursor_hardware_frames, self.cursor_software_frames,
                self.cursor_hidden_frames, self.cursor_promoted_frames, self.cursor_demoted_frames,
            });
        }
        if (self.kms.cursor_probe) {
            self.cursor_latency.stop();
            self.cursor_latency.report(self.index, self.path.connector, self.kms.cursor_immediate);
        }
        self.reportTiming();
        if (has_gpu and self.kms.overlay_live and !self.live.stop(self.kms.fd)) self.kms.cardRefused();
        self.frame_receipt = .{};
        self.sample_front = null;
        self.sample_submitted = null;
        c.complete_frames(server, self.index, false);
        c.discard_samples(&self.feedback, false);
        if (has_gpu and self.hdr != null) {
            if (self.enabled) {
                if (!c.kms_hdr_restore(self.hdr, 0, null)) self.kms.cardRefused();
                c.color_output_hdr(self.head(), 0, 0);
            } else if (self.tried and c.drmModeSetCrtc(self.kms.fd, self.path.crtc, 0, 0, 0, null, 0, null) != 0) self.kms.cardRefused();
            return self.dropHdr();
        }
        if ((self.enabled or self.tried) and c.drmModeSetCrtc(self.kms.fd, self.path.crtc, 0, 0, 0, null, 0, null) != 0) self.kms.cardRefused();
    }

    pub fn release(self: *Controller) void {
        self.closeProbe();
        if (has_gpu and self.kms.overlay_live) self.live.release(self.kms.fd, self.gpu);
        if (has_gpu) c.kms_gpu_destroy(self.gpu);
        self.gpu = null;
        if (self.rotated) |image| _ = c.pixman_image_unref(image);
        if (self.previous) |image| _ = c.pixman_image_unref(image);
        self.rotated = null;
        self.previous = null;
        self.buffers[1].discard(self.kms.fd);
        self.buffers[0].discard(self.kms.fd);
    }

    fn updateImage(self: *Controller, area: Box) void {
        const box = self.head().pixels;
        if (area.width != 0 and area.height != 0)
            c.pixman_image_composite32(c.PIXMAN_OP_SRC, self.kms.server.output, null, self.previous, box.x + area.x, box.y + area.y, 0, 0, area.x, area.y, area.width, area.height);
    }

    fn copyArea(self: *Controller, target: Image, requested: Box) void {
        var area = requested;
        if (area.width == 0 or area.height == 0) return;
        const source = self.rotated orelse self.previous;
        if (self.rotated != null) {
            // Cursor rectangles can extend outside this head. Clip before
            // narrowing to Pixman's signed 16-bit bounds.
            const w = c.pixman_image_get_width(source);
            const h = c.pixman_image_get_height(source);
            var box: c.pixman_box16_t = .{
                .x1 = @intCast(std.math.clamp(area.x, 0, w)),
                .y1 = @intCast(std.math.clamp(area.y, 0, h)),
                .x2 = @intCast(std.math.clamp(area.x + area.width, 0, w)),
                .y2 = @intCast(std.math.clamp(area.y + area.height, 0, h)),
            };
            area = if (c.pixman_transform_bounds(&self.to_device, &box) == 0)
                .{ .width = c.pixman_image_get_width(target), .height = c.pixman_image_get_height(target) }
            else
                .{ .x = box.x1, .y = box.y1, .width = box.x2 - box.x1, .height = box.y2 - box.y1 };
        }
        c.pixman_image_composite32(c.PIXMAN_OP_SRC, source, null, target, area.x, area.y, 0, 0, area.x, area.y, area.width, area.height);
    }

    fn paint(self: *Controller, buffer: *Scanout, cursor: *const Cursor, damage: Box) bool {
        const box = self.head().pixels;
        const position = cursor.stamp.position;
        self.updateImage(damage);
        if (self.rotated != null and !c.direct_cursor_paint(cursor, self.previous)) return false;
        if (same(damage, box)) {
            self.copyArea(buffer.target, damage);
        } else if (same(self.repair, box)) {
            self.copyArea(buffer.target, self.repair);
        } else {
            // The other slot missed the last update and still contains its own
            // old cursor, including any clipped edges.
            self.copyArea(buffer.target, self.repair);
            self.copyArea(buffer.target, buffer.cursor.position);
            self.copyArea(buffer.target, damage);
            if (self.rotated != null) self.copyArea(buffer.target, position);
        }
        if (self.rotated != null) {
            // The next comparison must see the cursor-free desktop.
            self.updateImage(position);
        } else if (!c.direct_cursor_paint(cursor, buffer.target)) return false;
        buffer.cursor = cursor.stamp;
        self.repair = damage;
        return true;
    }

    pub fn usesGpu(self: *const Controller) bool {
        return self.gpu != null and !self.disabled and (self.hdr != null or self.kms.server.locker == null);
    }

    fn modeset(self: *Controller, fb: u32) bool {
        const path = &self.path;
        if (c.drmModeSetCrtc(self.kms.fd, path.crtc, fb, 0, 0, &path.connector, 1, &path.timing) == 0) {
            self.refused = false;
            return true;
        }
        // Losing the card is not about the mode.
        self.refused = switch (std.c.errno(@as(c_int, -1))) {
            .ACCES, .PERM, .NODEV, .BADF => false,
            else => true,
        };
        return false;
    }

    // Asks the driver for the mode with a buffer nobody has drawn to, so that
    // a change someone asked for is shown whole or not at all.
    pub fn tryMode(self: *Controller) bool {
        self.tried = self.modeset(self.buffers[0].fb);
        return self.tried;
    }

    // As in the classic session (`output/tearing.zig`): the setting, the game
    // and the driver all have to agree. Only the picture may change with such
    // a frame, so colors, a rate or the overlay go first, with a refresh. A
    // capture wants whole pictures.
    fn mayHurry(self: *Controller) bool {
        if (!self.kms.async_flips or self.tearing.gaveUp() or self.hdr != null or self.gamma.pending() or self.vrr.next != null) return false;
        if (has_gpu and self.kms.overlay_live and self.live.active) return false;
        const server = self.kms.server;
        const window = native_game.shown(server, self.head()) orelse return false;
        // Not while a dialog of the game has the keyboard.
        if (!window.hints.tearing or server.seat.*.focus != window) return false;
        // Nor for our own animations: they would run as fast as they can.
        if (window.map_id != self.game or window.pictures == self.game_pictures) return false;
        const allowed = self.kms.host.allow_tearing orelse return false;
        if (!allowed(self.kms.host.context)) return false;
        if (server.capture_suspended or c.desktop_capturing(server) or c.capture_requested(server, self.index)) return false;
        return self.tearing.paused_until_ns == 0 or !self.tearing.paused(nowNs());
    }

    // The legacy flip, which the card's capability is about. A refusal costs
    // this frame nothing but the call: it waits as usual.
    fn hurry(self: *Controller, fb: u32, busy: *bool) bool {
        if (!self.mayHurry()) return false;
        const result = c.drmModePageFlip(self.kms.fd, self.path.crtc, fb, c.DRM_MODE_PAGE_FLIP_EVENT | c.DRM_MODE_PAGE_FLIP_ASYNC, self);
        if (result == 0) {
            self.tearing.succeeded();
            self.hurried +|= 1;
            return true;
        }
        busy.* = result == Frame.busy;
        // A card that another session has taken says nothing about the driver.
        if (self.kms.lost()) return false;
        self.hurry_refused +|= 1;
        const known = self.tearing.ever_paused;
        if (self.tearing.failed(nowNs()) != null and !known)
            std.debug.print("native KMS: {s} refuses frames that do not wait for the refresh, error {d}; {s}\n", .{ std.mem.sliceTo(&self.path.mode.name, 0), -result, if (self.tearing.gaveUp()) "not tried again" else "trying again later" });
        return false;
    }

    fn pageFlip(self: *Controller, fb: u32) bool {
        var busy = false;
        self.immediate = self.hurry(fb, &busy);
        const game = native_game.shown(self.kms.server, self.head());
        self.game = if (game) |window| window.map_id else 0;
        self.game_pictures = if (game) |window| window.pictures else 0;
        if (self.immediate) return true;
        // Extra ioctl is opt-in and read-only. Never change the actual flip
        // request or wait for a vblank when measuring the next sequence.
        const sample: ?Timing.SequenceSample = if (self.timing.target_enabled) probe: {
            var sequence: u64 = 0;
            var vblank_ns: u64 = 0;
            const started = nowNs();
            const queried = c.drmCrtcGetSequence(self.kms.fd, self.path.crtc, &sequence, &vblank_ns) == 0;
            const returned = nowNs();
            self.timing.recordTargetQuery(started, returned, queried);
            break :probe if (queried) .{ .sequence = sequence, .vblank_ns = vblank_ns, .queried_ns = returned } else null;
        } else null;
        const queued_at = if (self.kms.timing_enabled) nowNs() else 0;
        const ok = Frame.flip(self.kms.fd, &self.path, self.route, fb, &self.gamma, &self.vrr, &self.was_busy, self) or ordinary: {
            const result = c.drmModePageFlip(self.kms.fd, self.path.crtc, fb, c.DRM_MODE_PAGE_FLIP_EVENT, self);
            if (result == 0) break :ordinary true;
            if (result != Frame.busy or !(self.was_busy or busy) or !self.hold(fb)) break :ordinary false;
            // Not in the controller yet, so there is no refresh to expect.
            if (self.kms.timing_enabled) self.timing.accepted(queued_at);
            if (self.kms.move_probe_enabled) self.move_queue_ns = queued_at;
            return true;
        };
        if (ok and self.kms.move_probe_enabled) self.move_queue_ns = queued_at;
        if (ok and self.kms.timing_enabled) {
            if (self.timing.target_enabled) self.timing.acceptedTarget(sample, queued_at, nowNs()) else self.timing.accepted(queued_at);
        }
        return ok;
    }

    // Busy for the color and for the ordinary flip too. No event tells when
    // that is over, and losing the frame would end the session.
    fn hold(self: *Controller, fb: u32) bool {
        if (self.held_timer == null)
            self.held_timer = c.wl_event_loop_add_timer(c.wl_display_get_event_loop(self.kms.server.display), heldAgain, self);
        const timer = self.held_timer orelse return false;
        if (c.wl_event_source_timer_update(timer, 2) != 0) return false;
        self.held = fb;
        self.held_left = 50;
        return true;
    }

    fn heldAgain(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Controller = @ptrCast(@alignCast(data.?));
        const fb = self.held orelse return 0;
        const at = if (self.kms.timing_enabled) nowNs() else 0;
        const result = c.drmModePageFlip(self.kms.fd, self.path.crtc, fb, c.DRM_MODE_PAGE_FLIP_EVENT, self);
        if (result == 0) {
            self.finishHeldAdmission(true);
            self.held = null;
            if (self.timing.pending) |*frame| frame.queue_ns = at;
            return 0;
        }
        self.held_left -= 1;
        if (result == Frame.busy and self.held_left != 0 and c.wl_event_source_timer_update(self.held_timer, 2) == 0) return 0;
        self.finishHeldAdmission(false);
        self.held = null;
        // Refused because the session is not ours now: the seat says more.
        if (self.kms.awaitSeat()) return 0;
        std.debug.print("native KMS: {s} took no frame, error={d}\n", .{ std.mem.sliceTo(&self.path.mode.name, 0), result });
        c.desktop_session_failed(self.kms.server);
        return 0;
    }

    fn submitGpu(self: *Controller, fb: u32) bool {
        if (fb == 0) return false;
        if (self.hdr == null) return if (self.enabled) self.pageFlip(fb) else self.modeset(fb);
        const queued_at = if (self.kms.timing_enabled and self.enabled) nowNs() else 0;
        if (!c.kms_hdr_submit(self.hdr, fb, if (self.enabled) self else null)) return false;
        if (self.kms.timing_enabled and self.enabled) self.timing.accepted(queued_at);
        c.color_output_hdr(self.head(), self.limits.white, self.limits.peak);
        return true;
    }

    fn closeProbe(self: *Controller) void {
        for (&self.probe_fences) |*probe| {
            if (probe.*) |fd| _ = c.close(fd);
            probe.* = null;
        }
    }

    fn exportWriter(fd: c_int) ?c_int {
        if (fd < 0) return null;
        defer _ = c.close(fd);
        return dmabuf_sync.exportFence(fd, false);
    }

    // A rendered atomic update can have two distinct new writers. Read
    // both reservations only after acceptance; never wait or mutate them.
    fn probeAcceptedWriters(self: *Controller, primary: bool, window: bool, slot: c_uint) void {
        self.closeProbe();
        const started = nowNs();
        if (primary) self.probe_fences[0] = exportWriter(c.kms_gpu_probe_fd(self.gpu, slot));
        if (window) self.probe_fences[1] = exportWriter(self.live.probeWindowFd());
        const ok = (primary or window) and (!primary or self.probe_fences[0] != null) and
            (!window or self.probe_fences[1] != null);
        if (!ok) self.closeProbe();
        self.timing.fenceExport(started, nowNs(), ok);
    }

    fn cursorKey(stamp: c.struct_cursor_stamp) CursorLatency.Key {
        return .{ .x = stamp.position.x, .y = stamp.position.y, .width = stamp.position.width, .height = stamp.position.height, .revision = stamp.revision };
    }

    fn updateHardwareCursor(self: *Controller, cursor: *const Cursor) bool {
        if (!(self.kms.cursor_probe and self.kms.cursor_immediate and c.kms_cursor_move_only(self.gpu, cursor)) and
            !c.kms_cursor_update(self.gpu, cursor)) return false;
        if (self.kms.cursor_probe) self.cursor_latency.accepted(cursorKey(cursor.stamp), nowNs(), false, false);
        return true;
    }

    pub fn pointerMotion(self: *Controller, event_ns: u64, dispatch_ns: u64, seated_ns: u64) void {
        if (!has_gpu) return;
        if (self.kms.overlay_live) return; // Never mix legacy cursor IO with a live atomic pair.
        const kms = self.kms;
        const cursor = c.direct_input_cursor(kms.input, self.head(), null);
        // Both primary buffers must be cursor-free before bypassing their
        // lifecycle. Never cross a software/hardware or capture transition.
        const eligible = self.enabled and self.gpu_front and self.hardware_front and
            self.hardware_cursor and self.usesGpu() and self.hdr == null and
            self.path.mode.transform == 0 and !kms.server.capture_suspended and
            kms.server.locker == null and cursor.image != null and
            (!self.pending or (self.gpu_pending and self.capture_ticket == 0)) and
            !c.capture_requested(kms.server, self.index);
        const slot = if (self.pending) 1 - self.front else self.front;
        const applied = self.buffers[slot].cursor;
        const same_image = applied.revision == cursor.stamp.revision and
            applied.position.width == cursor.stamp.position.width and applied.position.height == cursor.stamp.position.height;
        const dragging = kms.server.seat.*.grab.target != null;
        const marked = self.cursor_latency.observe(if (eligible and same_image) cursorKey(cursor.stamp) else null, cursorKey(applied), event_ns, dispatch_ns, seated_ns, dragging);
        if (!marked or !kms.cursor_immediate) return;
        if (!c.kms_cursor_move_only(self.gpu, &cursor)) {
            self.cursor_latency.rejected();
            return;
        }
        // Keep the bookkeeping consistent with the actual cursor plane. The
        // scanout buffers remain untouched; their primary pixels lack a cursor.
        self.buffers[self.front].cursor = cursor.stamp;
        if (self.pending) self.buffers[1 - self.front].cursor = cursor.stamp;
        self.cursor_latency.accepted(cursorKey(cursor.stamp), nowNs(), true, self.pending);
    }

    // Read-only diagnostic eligibility, not a promise that the real atomic
    // ioctl succeeds. A rejected position request still uses the writer path.
    pub fn positionCandidate(self: *Controller) bool {
        if (!has_gpu) return false;
        const kms = self.kms;
        const server = kms.server;
        const seat = server.seat;
        if (!kms.overlay_live or !kms.overlay_reuse or seat == null or seat.*.grab.edges != 0 or
            seat.*.grab.target == null or seat.*.grab.restore_mode or server.snap_preview.kind != 0 or kms.session == null or kms.count != 1 or !self.enabled or
            !self.usesGpu() or !self.gpu_front or self.hdr != null or self.bypass or server.capture_suspended or
            server.locker != null or c.desktop_capturing(server) or c.capture_requested(server, self.index) or
            seat.*.transfer != null or c.popup_grab(server) != null) return false;
        const cursor = c.direct_input_cursor(kms.input, self.head(), null);
        return self.live.positionCandidate(&self.path, self.head(), kms.overlay_window_clip, kms.overlay_edge_cursor, seat.*.grab.target, &cursor);
    }

    // Return null for the legacy path, true for a queued atomic frame,
    // false for an unrecoverable demotion failure.
    fn tryLive(self: *Controller, cursor: *const Cursor) ?bool {
        if (!has_gpu or !self.kms.overlay_live) return null;
        const kms = self.kms;
        const server = kms.server;
        const seat = server.seat;
        const resizing = kms.overlay_resize and seat != null and seat.*.grab.edges != 0 and seat.*.grab.target != null;
        const target = if (seat != null and !seat.*.grab.restore_mode and server.snap_preview.kind == 0 and (seat.*.grab.edges == 0 or resizing)) seat.*.grab.target else null;
        if (!resizing) self.live.resize_id = 0;
        const slot = 1 - self.front;
        if (target != null and !@import("native_pair_presentation.zig").active(server) and kms.session != null and kms.count == 1 and self.enabled and self.usesGpu() and self.gpu_front and
            self.hdr == null and !self.bypass and !server.capture_suspended and server.locker == null and
            !c.desktop_capturing(server) and !c.capture_requested(server, self.index) and
            seat.*.transfer == null and c.popup_grab(server) == null)
        {
            const sample = if (resizing) self.live.resizeCandidate(&seat.*.grab) else null;
            if (!resizing or sample != null) {
                c.kms_gpu_invalidate_repair(self.gpu);
                if (self.live.promote(.{
                    .fd = kms.fd,
                    .path = &self.path,
                    .head = self.head(),
                    .gpu = self.gpu,
                    .front = self.front,
                    .resizing = resizing,
                    .window = target,
                    .arrow = cursor,
                    .cookie = self,
                    .timing = if (kms.timing_enabled) &self.timing else null,
                    .options = .{
                        .reuse = kms.overlay_reuse,
                        .edge_cursor = kms.overlay_edge_cursor,
                        .window_clip = kms.overlay_window_clip,
                        .background_reuse = kms.overlay_background_reuse,
                        .window_reuse = kms.overlay_window_reuse,
                        .validation_probe = kms.overlay_validation_probe,
                        .resize_commit_only = kms.overlay_resize_commit_only,
                        .resize_capacity = kms.overlay_resize_capacity,
                        .resize_padded = kms.overlay_resize_padded,
                        .background_damage = kms.overlay_background_damage,
                        .background_proof = kms.overlay_background_proof,
                    },
                })) {
                    if (sample) |frame| self.live.resizeAccepted(frame);
                    self.hardware_cursor = true;
                    self.noteAtomicQueue();
                    if (self.timing.fence_enabled and !self.live.position_only_pending)
                        self.probeAcceptedWriters(!self.live.background_held_pending, !self.live.window_held_pending, slot);
                    return true;
                }
                self.live.rejected += 1;
                if (resizing) self.live.resize_rejected += 1;
            }
        }
        if (!self.live.active) return null;
        // Restore all scene content before detaching the overlay. The cursor
        // is in this primary image, so there can be no one-frame cursor gap.
        if (!self.live.demote(kms.fd, self.path.crtc, c.kms_gpu_frame(self.gpu, slot, cursor), self, if (kms.timing_enabled) &self.timing else null)) {
            std.debug.print("clint-live-overlay FAIL atomic demotion errno={d}\n", .{std.c._errno().*});
            kms.cardRefused();
            return false;
        }
        self.hardware_cursor = false;
        self.noteAtomicQueue();
        if (self.timing.fence_enabled) self.probeAcceptedWriters(true, false, slot);
        return true;
    }

    fn noteAtomicQueue(self: *Controller) void {
        if (self.kms.move_probe_enabled) self.move_queue_ns = self.live.queued_ns;
    }

    fn finishHeldAdmission(self: *Controller, queued: bool) void {
        const result = self.scanout_trace.deferred_admission.resolve(queued) orelse return;
        const detail = result.detail;
        self.admissionReason(result.reason, detail.draws, detail.pixel, detail.drm, detail.modifier);
    }

    fn admissionReason(self: *Controller, reason: Admission.Reason, draws: u32, pixel: u32, drm: u32, modifier: u64) void {
        if (!self.scanout_trace.enabled or !self.scanout_trace.admission.changed(reason)) return;
        std.debug.print("clint-scanout-admission head={d} connector={d} reason={s} draws_at_least={d} pixel_format={x} drm_format={x} modifier={x}\n", .{
            self.index, self.path.connector, @tagName(reason), draws, pixel, drm, modifier,
        });
    }

    fn tryGpu(self: *Controller, cursor: *const Cursor, damage: Box) bool {
        const kms = self.kms;
        const server = kms.server;
        const slot = 1 - self.front;
        const hardware = self.hdr == null and self.updateHardwareCursor(cursor);
        if (!hardware and !c.kms_cursor_hide(self.gpu)) {
            self.admissionReason(.cursor_hide_failed, 0, 0, 0, 0);
            kms.cardRefused();
            return false;
        }
        self.hardware_cursor = hardware;
        const gate: ?Admission.Reason = if (!hardware)
            (if (self.hdr != null) .hdr else .cursor_not_hardware)
        else if (!self.enabled)
            .initial_modeset
        else if (kms.primary_modifier and c.kms_gpu_primary_experiment(self.gpu))
            .primary_modifier_experiment
        else if (c.capture_requested(server, self.index))
            .capture_requested
        else if (server.move_perimeter != null)
            .multiple_draws
        else
            null;
        if (gate) |reason| {
            self.admissionReason(reason, 0, 0, 0, 0);
        } else {
            var detail: c.struct_kms_scanout_admission = .{};
            const fb = if (self.scanout_trace.enabled) c.kms_client_frame_diagnose(self.gpu, slot, &detail) else c.kms_client_frame(self.gpu, slot);
            if (self.submitGpu(fb)) {
                if (self.scanout_trace.enabled and self.held != null) {
                    self.scanout_trace.deferred_admission.hold(.{ .draws = detail.draws_at_least, .pixel = detail.pixel_format, .drm = detail.drm_format, .modifier = detail.modifier });
                    self.admissionReason(.deferred, detail.draws_at_least, detail.pixel_format, detail.drm_format, detail.modifier);
                } else self.admissionReason(.accepted, detail.draws_at_least, detail.pixel_format, detail.drm_format, detail.modifier);
                self.bypass = true;
                c.kms_gpu_invalidate_repair(self.gpu);
                return true;
            }
            if (self.scanout_trace.enabled) {
                const reason: Admission.Reason = if (fb == 0) @fromBackingInt(@intCast(detail.reason)) else .flip_refused;
                self.admissionReason(reason, detail.draws_at_least, detail.pixel_format, detail.drm_format, detail.modifier);
            }
            c.kms_gpu_release(self.gpu, slot);
        }
        const render_started = if (self.timing.target_enabled) nowNs() else 0;
        const rendered = if (kms.repair_enabled and self.hdr == null and self.path.mode.transform == 0)
            c.kms_gpu_repair_frame(self.gpu, slot, if (hardware) null else cursor, damage)
        else
            c.kms_gpu_frame(self.gpu, slot, if (hardware) null else cursor);
        if (render_started != 0) self.timing.stages.gpu_render_ns = nowNs() -| render_started;
        if (self.submitGpu(rendered)) {
            if (self.timing.fence_enabled and self.enabled and self.hdr == null) self.probeAcceptedWriters(true, false, slot);
            return true;
        }
        if (c.kms_gpu_primary_fallback(self.gpu)) {
            const replacement = c.kms_gpu_frame(self.gpu, slot, if (hardware) null else cursor);
            if (self.submitGpu(replacement)) {
                if (self.timing.fence_enabled and self.enabled and self.hdr == null) self.probeAcceptedWriters(true, false, slot);
                return true;
            }
        }
        const reason: []const u8 = if (rendered == 0) "renderer could not produce a target" else "DRM rejected the rendered framebuffer";
        std.debug.print("native KMS GPU head={d} disabled: {s}; using software scanout\n", .{ self.index, reason });
        self.disabled = true;
        if (has_gpu) c.dma_scanout_remove(server, self.index);
        if (self.hdr != null and !self.enabled) self.dropHdr();
        if (kms.cpu_stale) {
            server.damage = c.full_frame(server);
            c.software_frame(server);
            kms.cpu_stale = false;
        }
        return false;
    }

    // Protocol work that needs a frame even when no pixel changed.
    fn hasObligations(self: *Controller) bool {
        const server = self.kms.server;
        const epoch = c.lock_ticket(server);
        return c.wl_list_empty(&self.feedback) == 0 or
            server.frame_pending & (@as(u32, 1) << @intCast(self.index)) != 0 or
            (epoch != 0 and epoch != self.covered_epoch) or
            c.pacing_ticket(server, self.index) != 0 or
            c.capture_requested(server, self.index);
    }

    fn keepsFrame(self: *Controller, cursor: *const Cursor) bool {
        const previous = &self.buffers[self.front].cursor;
        if (std.meta.eql(previous.*, cursor.stamp)) return true;
        // Moving a hardware cursor does not consume a primary-plane slot.
        if (has_gpu and self.gpu_front and self.hardware_cursor and self.usesGpu() and self.updateHardwareCursor(cursor)) {
            previous.* = cursor.stamp;
            return true;
        }
        return false;
    }

    fn submitSoftware(self: *Controller, buffer: *Scanout, cursor: *const Cursor, damage: Box) bool {
        if (!self.paint(buffer, cursor, damage)) return false;
        if (has_gpu and self.hdr != null and self.enabled) {
            const queued_at = if (self.kms.timing_enabled) nowNs() else 0;
            if (!c.kms_hdr_restore(self.hdr, buffer.fb, self)) return false;
            if (self.kms.timing_enabled) self.timing.accepted(queued_at);
            c.color_output_hdr(self.head(), 0, 0);
            self.dropHdr();
            self.gamma_due = true;
            return true;
        }
        if (!self.enabled) return self.modeset(buffer.fb);
        if (self.pageFlip(buffer.fb)) return true;
        c.discard_samples(&self.feedback, false);
        return false;
    }

    fn preflightOverlayWindow(self: *Controller) void {
        if (!has_gpu or !self.kms.overlay_window_probe) return;
        const server = self.kms.server;
        const seat = server.seat;
        const target = if (seat != null and !seat.*.grab.restore_mode and server.snap_preview.kind == 0 and seat.*.grab.edges == 0) seat.*.grab.target else null;
        const id = if (target != null) target.*.map_id else 0;
        if (!self.overlay_window_gate.observe(id)) return;
        if (!self.enabled or !self.gpu_front or !self.hardware_front or self.hdr != null or self.bypass or
            self.kms.count != 1 or server.locker != null or server.capture_suspended or c.desktop_capturing(server) or
            c.capture_requested(server, self.index))
        {
            std.debug.print("clint-window-overlay SKIP id={d} reason=output-or-capture-state\n", .{id});
            return;
        }
        @import("native_kms_overlay_probe.zig").windowPreflight(self.kms.fd, &self.path, self.head(), target, self.gpu, self.kms.overlay_window_gpu);
    }

    pub fn submit(self: *Controller) bool {
        self.preflightOverlayWindow();
        const kms = self.kms;
        if (kms.server.failed != 0) return false;
        var outcome: Timing.Outcome = .failed;
        if (kms.timing_enabled) {
            self.timing.begin(nowNs());
            if (kms.causal_enabled) self.timing.attachSchedule(kms.causal);
        }
        defer if (kms.timing_enabled) self.timing.finish(nowNs(), outcome);
        const server = kms.server;
        if (self.timing.target_enabled) self.timing.stages.capture_requested = c.capture_requested(server, self.index);
        const box = self.head().pixels;
        const whole: Box = .{ .width = box.width, .height = box.height };
        const buffer = &self.buffers[1 - self.front];
        const cursor = c.direct_input_cursor(kms.input, self.head(), null);
        defer if (cursor_trace.active()) cursor_trace.record("output_submit", "head={d} result={s} image={d} revision={d} size={d}x{d} source_size={d}x{d} hardware_front={d} hardware_request={d} gpu_pending={d} flip_pending={d}", .{
            self.index,          @tagName(outcome),    @intFromBool(cursor.image != null), cursor.stamp.revision,              cursor.stamp.position.width,    cursor.stamp.position.height,
            cursor.source.width, cursor.source.height, @intFromBool(self.hardware_front),  @intFromBool(self.hardware_cursor), @intFromBool(self.gpu_pending), @intFromBool(self.pending),
        });
        var damage = whole;
        if (self.enabled) {
            if (!c.sample_feedback(server, &self.feedback, self.index)) return false;
            damage = if (self.gpu_front or kms.cpu_stale)
                self.pending_damage
            else
                c.output_damage(c.pixman_image_get_data(self.previous), server.output, box, self.pending_damage);
            self.pending_damage = .{};
            if (self.hdr == null) {
                self.vrr.decide(native_game.shown(server, self.head()) != null, nowNs());
                if (self.vrr.wake_ns) |at| self.kms.wakeAt(at);
            }
            if (damage.width == 0 and !(has_gpu and self.kms.overlay_live and self.live.active) and !self.gamma.pending() and self.vrr.next == null and !self.hasObligations() and self.keepsFrame(&cursor)) {
                if (kms.move_probe_enabled) self.move_latency.accepted(false, 0);
                outcome = .kept;
                return true;
            }
        }
        self.bypass = false;
        if (has_gpu) {
            if (self.tryLive(&cursor)) |handled| {
                self.admissionReason(.overlay_handled, 0, 0, 0, 0);
                self.gpu_pending = handled;
            } else if (self.usesGpu()) {
                self.gpu_pending = self.tryGpu(&cursor, damage);
            } else {
                self.admissionReason(.gpu_unavailable, 0, 0, 0, 0);
                self.gpu_pending = false;
            }
            if (server.failed != 0) return false;
            if (!self.gpu_pending and !c.kms_cursor_hide(self.gpu)) return false;
        } else self.admissionReason(.gpu_unavailable, 0, 0, 0, 0);
        if (self.gpu_pending) {
            if (has_gpu and (self.live.position_only_pending or self.live.background_held_pending)) {
                self.buffers[self.front].cursor = cursor.stamp;
            } else buffer.cursor = cursor.stamp;
        } else {
            // Neither CPU slot tracks damage while GPU buffers are on screen.
            if (self.gpu_front) damage = whole;
            if (!self.submitSoftware(buffer, &cursor, damage)) return false;
        }
        if (self.cursor_diagnostics) {
            const hardware = self.gpu_pending and self.hardware_cursor;
            if (cursor.image == null) {
                self.cursor_hidden_frames += 1;
            } else if (hardware) {
                self.cursor_hardware_frames += 1;
            } else {
                self.cursor_software_frames += 1;
            }
            if (self.enabled and self.hardware_front != hardware) {
                if (hardware) self.cursor_promoted_frames += 1 else self.cursor_demoted_frames += 1;
            }
        }
        if (server.test_sample_presented != null) {
            // Freeze permission and layout at this actual submission.
            // A later unlock or hotplug cannot make an old front readable.
            self.sample_submitted = if (server.locker == null and server.guard_view == null and !server.capture_suspended and
                !c.desktop_capturing(server) and !self.gpu_pending and self.hdr == null and
                self.path.mode.transform == 0) .{ .epoch = server.capture_epoch, .layout = server.capture_layout_revision } else null;
        }
        if (!self.enabled) {
            self.pending_damage = .{};
            self.gpu_front = self.gpu_pending;
            self.hardware_front = self.gpu_pending and self.hardware_cursor;
            self.front = 1 - self.front;
            self.enabled = true;
            self.sample_front = self.sample_submitted;
            self.sample_submitted = null;
            outcome = .modeset;
            // Only the successfully rendered modeset, never tryMode's
            // provisional empty buffer. Do not resolve async frame waits.
            if (server.desktop_input) |host| {
                if (host.*.wallpaper_modeset) |observe| observe(host.*.context, self.index);
            }
            return true;
        }
        c.submit_frames(server, self.index);
        if (server.switcher_frame) |row| row(server.seat, c.ROW_SUBMITTED, self.index);
        const capture_started = if (self.timing.target_enabled) nowNs() else 0;
        self.capture_ticket = if (has_gpu and self.live.active) 0 else self.stageCapture(&cursor);
        if (self.timing.target_enabled) {
            self.timing.stages.capture_staged = self.capture_ticket != 0;
            if (capture_started != 0) self.timing.stages.capture_submit_ns = nowNs() -| capture_started;
        }
        self.lock_epoch = c.lock_ticket(server);
        self.barrier_serial = c.pacing_ticket(server, self.index);
        self.frame_receipt = @import("native_frame_receipt.zig").Ticket.submit(server, self.index);
        self.pending = true;
        self.scanout_trace.submit(self.bypass);
        if (kms.move_probe_enabled) self.move_latency.accepted(self.gpu_pending and !self.bypass and damage.width != 0, self.move_queue_ns);
        outcome = if (self.bypass) .bypass else if (self.gpu_pending) .gpu else .software;
        return true;
    }

    fn stageCapture(self: *Controller, cursor: *const Cursor) u64 {
        const server = self.kms.server;
        if (@hasDecl(c, "gles_capture_copy")) {
            if (self.gpu_pending and !self.bypass and self.hdr == null and c.capture_needs_gpu(server, self.index)) {
                const source = c.kms_gpu_capture_image(self.gpu, 1 - self.front);
                // The primary already includes a software cursor. For a
                // separate hardware cursor, snapshot only its small image
                // now; never use a later cursor position on presentation.
                var image: ?*c.pixman_image_t = null;
                defer if (image) |pixels| {
                    _ = c.pixman_image_unref(pixels);
                };
                const box = cursor.stamp.position;
                if (self.hardware_cursor and cursor.image != null) {
                    if (box.width <= 0 or box.height <= 0 or box.width > c.MAX_SIDE or box.height > c.MAX_SIDE)
                        return c.capture_submit(server, self.index);
                    image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, box.width, box.height, null, 0) orelse return c.capture_submit(server, self.index);
                    var local = cursor.*;
                    local.stamp.position.x = 0;
                    local.stamp.position.y = 0;
                    if (!c.direct_cursor_paint(&local, image)) return c.capture_submit(server, self.index);
                }
                return c.capture_submit_gpu(server, self.index, source, image, box);
            }
        }
        return c.capture_submit(server, self.index);
    }

    fn confirmCoverage(self: *Controller) void {
        const kms = self.kms;
        const epoch = self.lock_epoch;
        if (epoch == 0 or epoch != c.lock_ticket(kms.server)) return;
        self.covered_epoch = epoch;
        for (kms.active()) |*output| if (output.covered_epoch != epoch) return;
        c.lock_presented(kms.server, epoch);
    }

    fn flipped(self: *Controller, sequence: u32, seconds: u32, ns: u32) void {
        const callback_ns = if (self.kms.timing_enabled) nowNs() else 0;
        if (self.probe_fences[0] != null or self.probe_fences[1] != null) {
            var observation: Timing.FenceObservation = .not_requested;
            if (self.probe_fences[0] != null and self.probe_fences[1] != null) {
                observation = Timing.mergeWriterEvidence(Fence.observe(self.probe_fences[0].?), Fence.observe(self.probe_fences[1].?), self.timing.attempt_ns);
            } else observation = Fence.observe(self.probe_fences[0] orelse self.probe_fences[1].?);
            self.timing.fenceObserved(observation, callback_ns, nowNs());
            self.closeProbe();
        }
        const server = self.kms.server;
        const position_only = has_gpu and self.live.position_only_pending;
        const hold_primary = has_gpu and (position_only or self.live.background_held_pending);
        self.front = if (has_gpu) @import("native_overlay_reuse.zig").presentedFront(self.front, hold_primary) else 1 - self.front;
        self.pending = false;
        self.sample_front = self.sample_submitted;
        self.sample_submitted = null;
        if (self.timing.availability_enabled) self.timing.last_release_ns = nowNs();
        self.gpu_front = self.gpu_pending;
        self.hardware_front = self.gpu_pending and self.hardware_cursor;
        if (cursor_trace.active()) {
            const stamp = self.buffers[self.front].cursor;
            cursor_trace.record("output_flip", "head={d} revision={d} size={d}x{d} hardware_front={d} gpu_front={d}", .{
                self.index, stamp.revision, stamp.position.width, stamp.position.height, @intFromBool(self.hardware_front), @intFromBool(self.gpu_front),
            });
        }
        if (has_gpu) {
            if (!hold_primary) c.kms_gpu_release(self.gpu, 1 - self.front);
            if (self.gpu_front and self.kms.primary_modifier and c.kms_gpu_primary_experiment(self.gpu) and !c.kms_gpu_primary_presented(self.gpu, self.front)) {
                std.debug.print("clint-primary-modifier FAIL framebuffer readback\n", .{});
                c.desktop_session_failed(server);
            }
            if (position_only and !self.live.reusedPresented(self.kms.fd)) {
                std.debug.print("clint-live-overlay FAIL position-only framebuffer readback\n", .{});
                c.desktop_session_failed(server);
            }
            self.live.position_only_pending = false;
            if (self.kms.overlay_live and self.live.active) {
                self.live.window_slots.complete();
                if (self.live.background_held_pending and self.live.resize_pending != null) self.live.background_completed += 1;
                if (!self.live.moveBackgroundPresented(self.kms.fd)) {
                    std.debug.print("clint-live-overlay FAIL move background framebuffer readback\n", .{});
                    c.desktop_session_failed(server);
                }
                if (!self.live.moveWindowPresented(self.kms.fd)) {
                    std.debug.print("clint-live-overlay FAIL move window framebuffer readback\n", .{});
                    c.desktop_session_failed(server);
                }
                self.live.completed += 1;
                self.live.completeEdge();
                if (!self.live.resizePresented(self.kms.fd)) {
                    std.debug.print("clint-live-overlay FAIL resize plane readback\n", .{});
                    c.desktop_session_failed(server);
                }
            }
            self.live.background_held_pending = false;
            self.live.window_held_pending = false;
            if (self.kms.overlay_live and self.live.demoting) {
                self.live.restored += 1;
                self.live.demoting = false;
                self.live.retireCapacity(self.gpu);
                // Drop the old legacy cursor only after the atomic detach
                // is presented; the primary already shows the correct cursor.
                if (!c.kms_cursor_hide(self.gpu) and !self.kms.lost()) c.desktop_session_failed(server);
            }
        }
        // Extend the kernel's wrapping 32-bit counter.
        self.sequence += sequence -% @as(u32, @truncate(self.sequence));
        if (self.scanout_trace.presented()) |kind| {
            std.debug.print("clint-scanout head={d} connector={d} seq={d} mode={s} completed_direct={d} completed_composed={d}\n", .{ self.index, self.path.connector, self.sequence, @tagName(kind), self.scanout_trace.direct, self.scanout_trace.composed });
        }
        const kernel_ns = @as(u64, seconds) * std.time.ns_per_s + ns;
        // The frame that switched the rate belongs to neither: it is reported
        // as abandoned, just before the marker of the new rate. A frame that did
        // not wait for a refresh has no deadline to be measured against.
        const switched = self.timed_variable != self.vrr.on;
        const immediate = self.immediate;
        self.immediate = false;
        if (self.kms.timing_enabled and !switched) if (immediate) self.timing.immediate() else self.timing.presented(self.sequence, kernel_ns, callback_ns);
        if (self.kms.move_probe_enabled and !switched and !immediate) self.move_latency.presented(kernel_ns, callback_ns);
        const rate = self.path.mode.refresh_mhz;
        // Without a fixed rate there is no interval to announce.
        const interval: u32 = if (rate > 0 and !self.vrr.on) @truncate(1_000_000_000_000 / @as(u64, @intCast(rate))) else 0;
        const kind: c_int = (if (immediate) 0 else c.WP_PRESENTATION_FEEDBACK_KIND_VSYNC) | if (self.bypass) c.WP_PRESENTATION_FEEDBACK_KIND_ZERO_COPY else 0;
        c.presented(server, &self.feedback, 0, seconds, ns, interval, @intCast(self.sequence >> 32), sequence, @intCast(kind));
        c.capture_presented(server, self.capture_ticket, 0, seconds, ns);
        if (self.gamma_due) {
            self.gamma_due = false;
            self.updateGamma();
        }
        // This frame could not take the table or the switch: it was a frame of the overlay,
        // or the controller was busy. During a move the overlay goes first.
        if ((self.gamma.pending() or self.vrr.next != null) and !(has_gpu and self.kms.overlay_live and self.live.active)) self.dirty = true;
        self.confirmCoverage();
        c.pacing_latched(server, self.index, self.barrier_serial);
        c.complete_frames(server, self.index, true);
        self.frame_receipt.presented(server);
        self.frame_receipt = .{};
        c.desktop_animation_presented(server, self.index);
        if (self.timing.availability_enabled) self.timing.last_callback_done_ns = nowNs();
        if (self.timed_variable != self.vrr.on) {
            if (server.outputs_changed) |tell| tell(server);
            self.segmentTiming();
        } else self.vrr.settling = false;
    }

    // Samples at a variable rate say nothing about missed refreshes at a fixed
    // one, so each has counters of its own. No frame is on its way here.
    fn segmentTiming(self: *Controller) void {
        // Reported with the rate it was measured at.
        self.reportTiming();
        self.timed_variable = self.vrr.on;
        if (!self.kms.timing_enabled) return;
        std.debug.print("clint-refresh-rate head={d} variable={d}\n", .{ self.index, @intFromBool(self.vrr.on) });
        self.startTiming();
        self.kms.timingRestarted();
    }

    pub fn pageFlipped(fd: c_int, sequence: c_uint, seconds: c_uint, usec: c_uint, data: ?*anyopaque) callconv(.c) void {
        const self: *Controller = @ptrCast(@alignCast(data.?));
        if (fd == self.kms.fd and self.pending) self.flipped(sequence, seconds, usec *% 1000);
    }
};
