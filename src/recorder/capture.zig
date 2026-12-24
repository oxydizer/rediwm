//! Wayland output or isolated window capture. One SHM buffer and one request in flight, with a
//! frame rate ceiling. The compositor can leave the request waiting for damage.
//! When the recorder runs with GPU-resident capture enabled
//! (`REDIWM_RECORDER_GPU_CAPTURE=1`, the C2 opt-in gate), the session's
//! DMA-BUF constraints are negotiated and probed as well; see
//! docs/plans/recording-gpu-resident-capture.md.
const std = @import("std");
const c = @import("c");
const av = @import("c_av");
const wayland = @import("wayland").client;
const wl = wayland.wl;
const ext = wayland.ext;
const zwp = wayland.zwp;
const clock = @import("platform").clock;
const c_gbm = @import("c_gbm");
const dmabuf = @import("dmabuf.zig");
const Encoder = @import("encoder.zig");
const vaapi = @import("vaapi.zig");
const a = std.heap.c_allocator;

const cadence = @import("cadence.zig");
const frame_interval_ms = cadence.interval_ms;
// FFmpeg SIMD reads may reach past the last input pixel.
const padding_bytes = av.AV_INPUT_BUFFER_PADDING_SIZE;

pub const Target = union(enum) { output: []const u8, window: []const u8 };

pub const Region = struct {
    x: u31,
    y: u31,
    width: u31,
    height: u31,
    scale: f64,
};

const Output = struct {
    proxy: *wl.Output,
    id: u32,
    matches: bool = false,
    owner: *Capture,

    fn event(_: *wl.Output, message: wl.Output.Event, self: *Output) void {
        if (self.owner.target == .output and message == .name) self.matches = std.mem.eql(u8, self.owner.target.output, std.mem.span(message.name.name));
    }
};

const Size = struct { width: i32, height: i32 };
const Buffer = struct {
    proxy: *wl.Buffer,
    pixels: []u8,
    stride: i32,
    size: Size,
    format: wl.Shm.Format,

    fn init(shm: *wl.Shm, size: Size, format: wl.Shm.Format) !Buffer {
        if (size.width == 0 or size.height == 0 or size.width > 16384 or size.height > 16384 or
            @as(i64, size.width) * size.height > 100_000_000) return error.InvalidBufferSize;
        const stride = size.width * bytesPerPixel(format);
        const len = stride * size.height + padding_bytes;
        const fd = c.memfd_create("rediwm-recorder", c.MFD_CLOEXEC);
        if (fd < 0) return error.CannotAllocateCaptureBuffer;
        defer _ = c.close(fd);
        if (c.ftruncate(fd, len) != 0) return error.CannotAllocateCaptureBuffer;
        const mapping = c.mmap(null, @intCast(len), c.PROT_READ, c.MAP_SHARED, fd, 0);
        if (mapping == c.MAP_FAILED) return error.CannotMapCaptureBuffer;
        errdefer _ = c.munmap(mapping, @intCast(len));

        const pool = try shm.createPool(fd, len);
        defer pool.destroy();
        const proxy = try pool.createBuffer(0, size.width, size.height, stride, format);
        const pixels: [*]u8 = @ptrCast(mapping.?);
        return .{ .proxy = proxy, .pixels = pixels[0..@intCast(len)], .stride = stride, .size = size, .format = format };
    }

    fn deinit(self: Buffer) void {
        self.proxy.destroy();
        _ = c.munmap(self.pixels.ptr, self.pixels.len);
    }
};

const GpuImports = struct {
    display: av.VADisplay,
    surfaces: [dmabuf.pool_limit]av.VASurfaceID = undefined,
    count: usize = 0,

    fn init(display: av.VADisplay, pool: *const dmabuf.Pool) !GpuImports {
        var imports: GpuImports = .{ .display = display };
        errdefer imports.deinit();
        for (pool.entries) |entry| {
            const buffer = entry.buffer;
            imports.surfaces[entry.index] = vaapi.importBuffer(display, buffer.bo, @intCast(buffer.width), @intCast(buffer.height)) orelse
                return error.VaapiPrimeImportRejected;
            imports.count += 1;
        }
        return imports;
    }

    fn deinit(self: *GpuImports) void {
        if (self.count > 0) _ = av.vaDestroySurfaces(self.display, &self.surfaces, @intCast(self.count));
    }
};

const Capture = struct {
    target: Target,
    outputs: std.ArrayList(*Output) = .empty,
    output: ?*Output = null,
    shm: ?*wl.Shm = null,
    dmabuf: ?*zwp.LinuxDmabufV1 = null,
    sources: ?*ext.OutputImageCaptureSourceManagerV1 = null,
    window_list: ?*ext.ForeignToplevelListV1 = null,
    window_sources: ?*ext.ForeignToplevelImageCaptureSourceManagerV1 = null,
    window_handles: std.ArrayList(*ext.ForeignToplevelHandleV1) = .empty,
    window_handle: ?*ext.ForeignToplevelHandleV1 = null,
    manager: ?*ext.ImageCopyCaptureManagerV1 = null,
    size: Size = .{ .width = 0, .height = 0 },
    format: ?wl.Shm.Format = null,
    constraints_ready: bool = false,
    session: ?*ext.ImageCopyCaptureSessionV1 = null,
    frame: ?*ext.ImageCopyCaptureFrameV1 = null,
    buffer: ?Buffer = null,
    transform: wl.Output.Transform = .normal,
    presentation_ms: ?i64 = null,
    ready: bool = false,
    stopped: bool = false,
    failure: ?anyerror = null,
    next_request_ms: i64 = 0,
    cadence_probe: ?cadence.Probe = null,
    grid_cadence: bool = false,
    /// The C2 opt-in gate: GPU-resident capture is enabled by the caller's
    /// environment until its qualification completes.
    gpu_wanted: bool = false,
    gpu_refused: bool = false,
    /// What the session's DMA-BUF constraints offered (`dmabuf_format`).
    gpu_offers: std.ArrayList(dmabuf.Offered) = .empty,
    /// The device wlroots named for DMA-BUF allocation (`dmabuf_device`).
    gpu_device: ?u64 = null,
    /// Storage for `gpu.node`; set once `done` proves the transport.
    gpu_node: [32]u8 = undefined,
    /// The negotiated GPU-resident transport, when the probe passed.
    gpu: ?dmabuf.Negotiated = null,
    /// Set by the session's `done` when the opt-in gate is on: the run loop
    /// negotiates outside the listener, where roundtrips are safe.
    gpu_pending: bool = false,
    gpu_setup_started: bool = false,
    /// The bounded capture pool, when negotiation succeeded.
    gpu_pool: ?dmabuf.Pool = null,
    /// Imported once per buffer, retired before either VAAPI or GBM closes.
    gpu_imports: ?GpuImports = null,
    /// The pool buffer attached to the outstanding frame request.
    attached: ?*dmabuf.Pool.Entry = null,
    /// The pool buffer the last `ready` delivered.
    ready_entry: ?*dmabuf.Pool.Entry = null,
    /// The connection the DMA-BUF probe roundtrips.
    display: *wl.Display = undefined,

    fn deinit(self: *Capture) void {
        if (self.frame) |frame| frame.destroy();
        if (self.session) |session| session.destroy();
        if (self.buffer) |buffer| buffer.deinit();
        if (self.manager) |manager| manager.destroy();
        if (self.sources) |sources| sources.destroy();
        if (self.window_sources) |sources| sources.destroy();
        for (self.window_handles.items) |handle| handle.destroy();
        self.window_handles.deinit(a);
        if (self.window_list) |list| list.destroy();
        if (self.shm) |shm| shm.destroy();
        if (self.dmabuf) |dmabuf_proxy| dmabuf_proxy.destroy();
        for (self.gpu_offers.items) |*offer| offer.modifiers.deinit(a);
        self.gpu_offers.deinit(a);
        for (self.outputs.items) |output| {
            output.proxy.release();
            a.destroy(output);
        }
        self.outputs.deinit(a);
    }

    fn registryEvent(registry: *wl.Registry, message: wl.Registry.Event, self: *Capture) void {
        switch (message) {
            .global => |global| self.bind(registry, global.name, std.mem.span(global.interface), global.version) catch |err| {
                self.failure = err;
            },
            .global_remove => |removed| for (self.outputs.items) |output| {
                if (output.id != removed.name) continue;
                output.matches = false;
                if (self.output == output) self.stopped = true;
                break;
            },
        }
    }

    fn bind(self: *Capture, registry: *wl.Registry, id: u32, interface: []const u8, version: u32) !void {
        if (std.mem.eql(u8, interface, std.mem.span(wl.Output.interface.name)) and version >= 4) {
            try self.outputs.ensureUnusedCapacity(a, 1);
            const output = try a.create(Output);
            errdefer a.destroy(output);
            output.* = .{ .proxy = try registry.bind(id, wl.Output, 4), .id = id, .owner = self };
            output.proxy.setListener(*Output, Output.event, output);
            self.outputs.appendAssumeCapacity(output);
        } else if (std.mem.eql(u8, interface, std.mem.span(wl.Shm.interface.name))) {
            self.shm = try registry.bind(id, wl.Shm, 1);
        } else if (std.mem.eql(u8, interface, std.mem.span(zwp.LinuxDmabufV1.interface.name)) and version >= 4) {
            self.dmabuf = try registry.bind(id, zwp.LinuxDmabufV1, @min(version, 4));
        } else if (std.mem.eql(u8, interface, std.mem.span(ext.OutputImageCaptureSourceManagerV1.interface.name))) {
            self.sources = try registry.bind(id, ext.OutputImageCaptureSourceManagerV1, 1);
        } else if (self.target == .window and std.mem.eql(u8, interface, std.mem.span(ext.ForeignToplevelListV1.interface.name))) {
            self.window_list = try registry.bind(id, ext.ForeignToplevelListV1, 1);
            self.window_list.?.setListener(*Capture, Capture.windowListEvent, self);
        } else if (self.target == .window and std.mem.eql(u8, interface, std.mem.span(ext.ForeignToplevelImageCaptureSourceManagerV1.interface.name))) {
            self.window_sources = try registry.bind(id, ext.ForeignToplevelImageCaptureSourceManagerV1, 1);
        } else if (std.mem.eql(u8, interface, std.mem.span(ext.ImageCopyCaptureManagerV1.interface.name))) {
            self.manager = try registry.bind(id, ext.ImageCopyCaptureManagerV1, 1);
        }
    }

    fn windowListEvent(_: *ext.ForeignToplevelListV1, message: ext.ForeignToplevelListV1.Event, self: *Capture) void {
        switch (message) {
            .toplevel => |event| {
                const handle = event.toplevel;
                self.window_handles.append(a, handle) catch |err| {
                    handle.destroy();
                    self.failure = err;
                    return;
                };
                handle.setListener(*Capture, Capture.windowHandleEvent, self);
            },
            .finished => {},
        }
    }

    fn windowHandleEvent(handle: *ext.ForeignToplevelHandleV1, message: ext.ForeignToplevelHandleV1.Event, self: *Capture) void {
        switch (message) {
            .identifier => |event| {
                if (std.mem.eql(u8, self.target.window, std.mem.span(event.identifier))) {
                    if (self.window_handle != null and self.window_handle != handle) {
                        self.failure = error.AmbiguousWindow;
                        return;
                    }
                    self.window_handle = handle;
                }
            },
            .done => {
                if (self.window_handle != handle) {
                    self.retireWindowHandle(handle);
                }
            },
            .closed => {
                if (self.window_handle == handle) {
                    self.stopped = true;
                } else self.retireWindowHandle(handle);
            },
            else => {},
        }
    }

    fn retireWindowHandle(self: *Capture, handle: *ext.ForeignToplevelHandleV1) void {
        for (self.window_handles.items, 0..) |known, idx| {
            if (known != handle) continue;
            _ = self.window_handles.swapRemove(idx);
            handle.destroy();
            break;
        }
    }

    fn sessionEvent(_: *ext.ImageCopyCaptureSessionV1, message: ext.ImageCopyCaptureSessionV1.Event, self: *Capture) void {
        switch (message) {
            .buffer_size => |size| {
                self.constraints_ready = false;
                self.format = null;
                for (self.gpu_offers.items) |*offer| offer.modifiers.deinit(a);
                self.gpu_offers.clearRetainingCapacity();
                self.gpu_device = null;
                if (size.width <= 16384 and size.height <= 16384) {
                    self.size = .{ .width = @intCast(size.width), .height = @intCast(size.height) };
                } else self.failure = error.InvalidBufferSize;
            },
            .shm_format => |shm| {
                if (pixelFormat(shm.format)) |_| {
                    // Prefer 8-bit where offered; an HDR output offers only
                    // its packed 10-bit swapchain format, holding the
                    // compositor's tone-mapped SDR encode, not PQ.
                    if (self.format == null or shm.format == .xrgb8888) self.format = shm.format;
                    std.log.info("capture offers {s}, supported", .{formatName(shm.format)});
                } else std.log.info("capture offers {s}, unsupported", .{formatName(shm.format)});
            },
            .dmabuf_device => |device| self.gpu_device = deviceValue(device.device.slice(u8)),
            .dmabuf_format => |format| {
                if (!self.gpu_wanted) return;
                // The modifiers arrive as an array of host-endian 64-bit
                // values; collect them per offered fourcc.
                const modifiers = format.modifiers.slice(u8);
                var offset: usize = 0;
                while (offset + @sizeOf(u64) <= modifiers.len) : (offset += @sizeOf(u64)) {
                    const modifier = std.mem.readInt(u64, modifiers[offset..][0..@sizeOf(u64)], native_endian);
                    dmabuf.offer(&self.gpu_offers, format.format, modifier) catch {
                        self.failure = error.OutOfMemory;
                        return;
                    };
                }
            },
            .done => {
                self.constraints_ready = true;
                // A new batch of constraints invalidates the active pool.
                // Finalize this clip and retire it through normal teardown.
                if (self.gpu_pool != null or (self.gpu_pending and self.gpu_setup_started)) {
                    self.stopped = true;
                    return;
                }
                if (self.format) |format| {
                    std.log.info("recording from {s} capture buffers", .{formatName(format)});
                } else if (self.gpu_wanted) {
                    // The SHM offer may be unusable while the DMA-BUF offer
                    // is not; decide after the pool is established.
                    std.log.info("no supported SHM format; trying the dmabuf transport", .{});
                } else {
                    std.log.warn("no supported capture format; see the formats offered above", .{});
                    self.failure = error.NoSupportedCaptureFormat;
                }
                if (self.gpu_wanted and !self.gpu_setup_started) self.gpu_pending = true;
            },
            .stopped => self.stopped = true,
        }
    }

    /// Allocates the pool from the run loop, where Wayland roundtrips are safe.
    fn establishGpu(self: *Capture) !void {
        if (self.size.width < 1 or self.size.height < 1) return error.InvalidBufferSize;
        const chosen = dmabuf.select(self.gpu_offers.items, vaapi.supportsFormat) orelse return error.NoSupportedDmabufFormat;
        const proxy = self.dmabuf orelse return error.LinuxDmabufUnavailable;
        const device = self.gpu_device orelse return error.CaptureDeviceNotAdvertised;
        const node = dmabuf.resolveDevice(device, &self.gpu_node) orelse return error.CaptureRenderNodeUnavailable;
        const negotiated = dmabuf.Negotiated{ .node = node, .fourcc = chosen.fourcc, .modifier = chosen.modifier };
        const size = dmabuf.Size{ .width = @intCast(self.size.width), .height = @intCast(self.size.height) };
        self.gpu_pool = try dmabuf.Pool.init(self.display, proxy, negotiated, size);
        self.gpu = negotiated;
    }

    fn retireGpu(self: *Capture) void {
        const pool = if (self.gpu_pool) |*pool| pool else return;
        if (self.frame) |frame| frame.destroy();
        self.frame = null;
        self.attached = null;
        self.ready_entry = null;
        if (self.gpu_imports) |*imports| imports.deinit();
        self.gpu_imports = null;
        pool.deinit();
        self.gpu_pool = null;
        self.gpu = null;
    }

    fn startSession(self: *Capture, source: *ext.ImageCaptureSourceV1) !void {
        const session = try self.manager.?.createSession(source, .{ .paint_cursors = self.target == .output });
        self.session = session;
        session.setListener(*Capture, Capture.sessionEvent, self);
    }

    fn fallBack(self: *Capture, source: *ext.ImageCaptureSourceV1, reason: []const u8) !void {
        std.log.info("gpu capture unavailable: {s}; using SHM", .{reason});
        const restart = self.gpu_pool != null;
        self.retireGpu();
        self.gpu_wanted = false;
        if (restart) {
            // After the first DMA-BUF capture, the old session can wait
            // indefinitely for damage. A fresh session gives SHM a first frame.
            self.constraints_ready = false;
            self.session.?.destroy();
            self.session = null;
            try self.startSession(source);
        } else if (self.format == null) self.failure = error.NoSupportedCaptureFormat;
    }

    /// One frame request on the GPU-resident transport. Never blocks: with
    /// every pool buffer busy the tick is skipped and the next one retries,
    /// so recorder backpressure cannot reach the compositor.
    fn requestGpu(self: *Capture, now: i64) !void {
        var pool = &self.gpu_pool.?;
        // A constraint change ends the clip, as the SHM transport does: the
        // recording keeps its size and aspect.
        if (pool.entries[0].buffer.width != @as(u32, @intCast(self.size.width)) or
            pool.entries[0].buffer.height != @as(u32, @intCast(self.size.height)))
        {
            self.stopped = true;
            return;
        }
        const entry = pool.acquire() orelse {
            if (self.cadence_probe) |*probe| probe.pool_busy += 1;
            return;
        };
        const frame = try self.session.?.createFrame();
        self.frame = frame;
        self.attached = entry;
        self.presentation_ms = null;
        if (self.cadence_probe) |*probe| {
            const at = if (self.grid_cadence) clock.monotonicMs() else now;
            self.next_request_ms = probe.issued(self.next_request_ms, at, self.grid_cadence);
        } else self.next_request_ms = now + frame_interval_ms;
        frame.setListener(*Capture, Capture.frameEvent, self);
        frame.attachBuffer(entry.buffer.buffer);
        // We don't accumulate per-buffer damage. Capture still waits for
        // presentation damage on an unchanged source after its first frame.
        frame.damageBuffer(0, 0, @intCast(entry.buffer.width), @intCast(entry.buffer.height));
        frame.capture();
    }

    fn frameEvent(frame: *ext.ImageCopyCaptureFrameV1, message: ext.ImageCopyCaptureFrameV1.Event, self: *Capture) void {
        switch (message) {
            .transform => |value| {
                if (@backingInt(value.transform) > @backingInt(wl.Output.Transform.flipped_270)) {
                    self.failure = error.InvalidBufferTransform;
                } else self.transform = value.transform;
            },
            .presentation_time => |time| {
                const seconds = (@as(u64, time.tv_sec_hi) << 32) | time.tv_sec_lo;
                self.presentation_ms = if (seconds < std.math.maxInt(i64) / std.time.ms_per_s)
                    @intCast(seconds * std.time.ms_per_s + time.tv_nsec / std.time.ns_per_ms)
                else
                    null;
            },
            .ready => {
                frame.destroy();
                self.frame = null;
                if (self.attached) |entry| {
                    // The blit was submitted. The imported surface's implicit
                    // fence orders GPU reads after the compositor's writes.
                    self.gpu_pool.?.delivered(entry);
                    if (self.cadence_probe) |*probe| probe.delivered(self.presentation_ms);
                    self.ready_entry = entry;
                    self.attached = null;
                }
                self.ready = true;
            },
            .failed => |info| {
                frame.destroy();
                self.frame = null;
                const reason = @backingInt(info.reason);
                // Refusal before the first GPU frame may use the existing
                // safe SHM fallback. A stopped source must never be reopened.
                if (self.gpu_pool != null and self.gpu_imports == null and
                    reason == @backingInt(ext.ImageCopyCaptureFrameV1.FailureReason.buffer_constraints)) {
                    self.gpu_refused = true;
                    return;
                }
                self.stopped = true;
                self.failure = switch (reason) {
                    @backingInt(ext.ImageCopyCaptureFrameV1.FailureReason.buffer_constraints) => error.CaptureBufferConstraints,
                    @backingInt(ext.ImageCopyCaptureFrameV1.FailureReason.stopped) => error.CaptureSourceStopped,
                    else => error.CaptureFrameFailed,
                };
                std.log.warn("capture frame failed (reason {d})", .{reason});
            },
            .damage => {},
        }
    }

    fn request(self: *Capture, now: i64) !void {
        if (self.gpu_pool != null) return self.requestGpu(now);
        const format = self.format orelse return error.NoSupportedCaptureFormat;
        if (self.buffer) |buffer| {
            if (buffer.format != format or buffer.size.width != self.size.width or buffer.size.height != self.size.height) {
                // A mode change ends the clip so its aspect ratio and region stay fixed.
                self.stopped = true;
                return;
            }
        } else self.buffer = try Buffer.init(self.shm.?, self.size, format);
        const buffer = self.buffer.?;
        const frame = try self.session.?.createFrame();
        self.frame = frame;
        self.presentation_ms = null;
        self.next_request_ms = now + frame_interval_ms;
        frame.setListener(*Capture, frameEvent, self);
        frame.attachBuffer(buffer.proxy);
        // We don't accumulate per-buffer damage. Capture still waits for
        // presentation damage on an unchanged source after its first frame.
        frame.damageBuffer(0, 0, buffer.size.width, buffer.size.height);
        frame.capture();
    }
};

/// Captures the selected target into the staging file for `path` and returns the
/// destination actually published. `path` is the frozen default-destination
/// base when `auto_destination` is set (the publication suffixes around
/// collisions and reports the real name), or the exact destination
/// otherwise.
pub fn run(target: Target, path: [:0]const u8, region: ?Region, display_fd: c_int, stop_fd: c_int, auto_destination: bool) ![]const u8 {
    const display = try wl.Display.connectToFd(display_fd);
    defer display.disconnect();
    var capture: Capture = .{ .target = target, .display = display };
    // The C2 opt-in gate: GPU-resident capture stays off by default until
    // its qualification completes and the owner accepts it.
    // Window source SHM is the qualified isolated raster path. Keep GPU
    // negotiation confined to monitor/region recordings.
    if (target == .output) {
        if (c.getenv("REDIWM_RECORDER_GPU_CAPTURE")) |value| {
            capture.gpu_wanted = std.mem.eql(u8, std.mem.span(value), "1");
            if (capture.gpu_wanted) {
                if (c.getenv("REDIWM_RECORDER_CADENCE_PROBE")) |probe| {
                    if (std.mem.eql(u8, std.mem.span(probe), "1")) capture.cadence_probe = .{};
                }
                if (c.getenv("REDIWM_RECORDER_GRID_CADENCE")) |grid| {
                    if (std.mem.eql(u8, std.mem.span(grid), "1")) {
                        capture.grid_cadence = true;
                        capture.cadence_probe = .{};
                    }
                }
            }
        }
    }
    defer capture.deinit();
    defer if (capture.cadence_probe) |*probe| probe.report(capture.grid_cadence);
    const registry = try display.getRegistry();
    defer registry.destroy();
    registry.setListener(*Capture, Capture.registryEvent, &capture);
    if (display.roundtrip() != .SUCCESS or display.roundtrip() != .SUCCESS) return error.DisplayFailed;
    if (capture.failure) |err| return err;
    if (capture.window_list) |list| list.stop();
    if (capture.manager == null or capture.shm == null or capture.stopped) return error.CaptureUnavailable;
    const source = switch (target) {
        .output => blk: {
            for (capture.outputs.items) |output| {
                if (output.matches) {
                    capture.output = output;
                    break;
                }
            }
            const output = capture.output orelse return error.OutputNotFound;
            const sources = capture.sources orelse return error.CaptureUnavailable;
            break :blk try sources.createSource(output.proxy);
        },
        .window => blk: {
            const handle = capture.window_handle orelse return error.WindowNotFound;
            const sources = capture.window_sources orelse return error.CaptureUnavailable;
            break :blk try sources.createSource(handle);
        },
    };
    defer source.destroy();
    try capture.startSession(source);

    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(a);
    var encoder: Encoder = undefined;
    var transform: ?wl.Output.Transform = null;
    defer if (transform != null) encoder.deinit();
    defer capture.retireGpu();
    while (!capture.stopped) {
        if (display.dispatchPending() != .SUCCESS) break;
        if (capture.failure) |err| {
            if (transform == null) return err;
            std.log.warn("screen capture stopped: {}", .{err});
            break;
        }
        if (capture.stopped) break;
        if (capture.gpu_refused) {
            capture.gpu_refused = false;
            try capture.fallBack(source, "capture target rejected");
            continue;
        }
        if (capture.gpu_pending) {
            // Outside any Wayland listener: the probe and the pool roundtrip
            // the display here.
            capture.gpu_setup_started = true;
            capture.establishGpu() catch |err| {
                if (err == error.DisplayFailed) return err;
                try capture.fallBack(source, @errorName(err));
            };
            capture.gpu_pending = false;
            if (capture.stopped) break;
            if (capture.failure != null) continue;
        }
        const now = clock.monotonicMs();
        if (capture.ready) {
            capture.ready = false;
            const presentation_ms = capture.presentation_ms orelse now;
            if (transform) |previous| {
                if (previous != capture.transform) break;
            }
            if (capture.ready_entry) |entry| {
                // GPU-resident delivery: when the next tick is already due,
                // issue the capture before reading this frame, so the
                // compositor's blit overlaps our consumption. Both sides
                // stay nonblocking; the configured request cadence is kept.
                if (capture.constraints_ready and now >= capture.next_request_ms) {
                    try capture.requestGpu(now);
                    _ = display.flush();
                }
                const source_size: Size = .{ .width = @intCast(entry.buffer.width), .height = @intCast(entry.buffer.height) };
                const conversion = try gpuConversion(source_size, capture.transform, region);
                var prepared: ?vaapi.Hardware = null;
                defer if (prepared) |*hardware| {
                    capture.retireGpu();
                    hardware.deinit();
                };
                if (transform == null) {
                    const target_size = Encoder.dimensions(conversion.width, conversion.height);
                    const gpu = capture.gpu.?;
                    var reason: []const u8 = "";
                    prepared = vaapi.open(target_size.width, target_size.height, &reason, .{ .node = gpu.node, .fourcc = gpu.fourcc });
                    if (prepared == null) {
                        try capture.fallBack(source, reason);
                        continue;
                    }
                    capture.gpu_imports = GpuImports.init(prepared.?.display, &capture.gpu_pool.?) catch |err| {
                        try capture.fallBack(source, @errorName(err));
                        continue;
                    };
                }
                const hardware = if (prepared) |*device| device else &encoder.hardware.?;
                var converted: ?*av.AVFrame = hardware.convert(capture.gpu_imports.?.surfaces[entry.index], conversion) catch |err| {
                    try capture.fallBack(source, @errorName(err));
                    continue;
                };
                defer av.av_frame_free(&converted);
                if (transform == null) {
                    try encoder.init(path, conversion.width, conversion.height, auto_destination, &prepared);
                    transform = capture.transform;
                    std.log.info("gpu capture recording through {d} dmabuf buffers: {s} modifier 0x{x} on {s}", .{
                        capture.gpu_pool.?.entries.len, fourccName(entry.buffer.fourcc), entry.buffer.modifier, capture.gpu.?.node,
                    });
                }
                capture.gpu_pool.?.release(entry);
                capture.ready_entry = null;
                encoder.addGpu(converted.?, presentation_ms) catch |err| {
                    if (err != error.CannotDownloadVideo) return err;
                    try capture.fallBack(source, @errorName(err));
                    if (encoder.start_ms == null) {
                        encoder.deinit();
                        transform = null;
                    }
                    continue;
                };
            } else {
                const buffer = capture.buffer.?;
                const frame = try view(buffer, capture.transform, region, &scratch);
                if (transform == null) {
                    try encoder.init(path, frame.size.width, frame.size.height, auto_destination, null);
                    transform = capture.transform;
                }
                try encoder.add(frame.pixels, frame.stride, frame.size.width, frame.size.height, pixelFormat(buffer.format).?, presentation_ms);
            }
        }
        const request_now = if (capture.grid_cadence and capture.gpu_pool != null) clock.monotonicMs() else now;
        const wait: ?i64 = if (capture.constraints_ready and capture.frame == null) @max(0, capture.next_request_ms - request_now) else null;
        if (wait == 0) try capture.request(request_now);
        if (capture.stopped or !try poll(display, stop_fd, if (wait == 0) null else wait)) break;
    }
    if (transform == null) return error.NoFramesCaptured;
    return try encoder.finish(clock.monotonicMs());
}

fn poll(display: *wl.Display, stop_fd: c_int, wait: ?i64) !bool {
    if (!display.prepareRead()) return true;
    var fds = [_]c.struct_pollfd{
        .{ .fd = display.getFd(), .events = c.POLLIN, .revents = 0 },
        .{ .fd = stop_fd, .events = c.POLLIN, .revents = 0 },
    };
    switch (display.flush()) {
        .SUCCESS => {},
        .AGAIN => fds[0].events |= c.POLLOUT,
        else => {
            display.cancelRead();
            return false;
        },
    }
    const result = c.poll(&fds, fds.len, if (wait) |ms| @intCast(ms) else -1);
    if (result > 0 and fds[1].revents == 0 and fds[0].revents & c.POLLIN != 0) {
        return display.readEvents() == .SUCCESS;
    }
    display.cancelRead();
    if (result < 0 and std.posix.errno(result) != .INTR) return error.PollFailed;
    return fds[1].revents == 0 and fds[0].revents & (c.POLLERR | c.POLLHUP | c.POLLNVAL) == 0;
}

const View = struct { pixels: [*]const u8, stride: i32, size: Size };
const Crop = struct { left: i32, top: i32, right: i32, bottom: i32 };

fn view(buffer: Buffer, transform: wl.Output.Transform, region: ?Region, scratch: *std.ArrayList(u8)) !View {
    return viewPixels(buffer.pixels.ptr, buffer.stride, buffer.size, bytesPerPixel(buffer.format), transform, region, scratch);
}

fn viewPixels(pixels: [*]const u8, stride: i32, source: Size, pixel_bytes: i32, transform: wl.Output.Transform, region: ?Region, scratch: *std.ArrayList(u8)) !View {
    const crop = try captureCrop(source, transform, region);
    const left = crop.left;
    const top = crop.top;
    const right = crop.right;
    const bottom = crop.bottom;
    const size: Size = .{ .width = right - left, .height = bottom - top };
    if (transform == .normal) {
        const offset: usize = @intCast(top * stride + left * pixel_bytes);
        return .{ .pixels = pixels + offset, .stride = stride, .size = size };
    }

    const output_stride = size.width * pixel_bytes;
    const len: usize = @intCast(output_stride * size.height);
    try scratch.resize(a, len + padding_bytes);
    @memset(scratch.items[len..], 0);
    // Keep each rotated pixel copy a fixed size, including packed RGB24.
    switch (pixel_bytes) {
        inline 3, 4 => |step| {
            var offset: usize = 0;
            for (@intCast(top)..@intCast(bottom)) |y| {
                for (@intCast(left)..@intCast(right)) |x| {
                    const source_x, const source_y = sourcePoint(@intCast(x), @intCast(y), source, transform);
                    const start: usize = @intCast(source_y * stride + source_x * step);
                    @memcpy(scratch.items[offset..][0..step], pixels[start..][0..step]);
                    offset += step;
                }
            }
        },
        else => unreachable,
    }
    return .{ .pixels = scratch.items.ptr, .stride = output_stride, .size = size };
}

fn captureCrop(source: Size, transform: wl.Output.Transform, region: ?Region) !Crop {
    const rotated = switch (transform) {
        .@"90", .@"270", .flipped_90, .flipped_270 => true,
        else => false,
    };
    const upright: Size = if (rotated) .{ .width = source.height, .height = source.width } else source;
    const left = if (region) |box| mapEdge(box.x, box.scale, upright.width) else 0;
    const top = if (region) |box| mapEdge(box.y, box.scale, upright.height) else 0;
    const right = if (region) |box| mapEdge(@as(u32, box.x) + box.width, box.scale, upright.width) else upright.width;
    const bottom = if (region) |box| mapEdge(@as(u32, box.y) + box.height, box.scale, upright.height) else upright.height;
    if (right <= left or bottom <= top) return error.InvalidRegion;
    return .{ .left = left, .top = top, .right = right, .bottom = bottom };
}

fn gpuConversion(source: Size, transform: wl.Output.Transform, region: ?Region) !vaapi.Conversion {
    const crop = try captureCrop(source, transform, region);
    const first_x, const first_y = sourcePoint(crop.left, crop.top, source, transform);
    const last_x, const last_y = sourcePoint(crop.right - 1, crop.bottom - 1, source, transform);
    const rotation: u32 = switch (transform) {
        .@"90", .flipped_90 => av.VA_ROTATION_90,
        .@"180" => av.VA_ROTATION_180,
        .@"270", .flipped_270 => av.VA_ROTATION_270,
        else => av.VA_ROTATION_NONE,
    };
    const mirror: u32 = switch (transform) {
        .flipped, .flipped_90, .flipped_270 => av.VA_MIRROR_HORIZONTAL,
        .flipped_180 => av.VA_MIRROR_VERTICAL,
        else => av.VA_MIRROR_NONE,
    };
    return .{
        .region = .{
            .x = @intCast(@min(first_x, last_x)),
            .y = @intCast(@min(first_y, last_y)),
            .width = @intCast(@abs(last_x - first_x) + 1),
            .height = @intCast(@abs(last_y - first_y) + 1),
        },
        .width = crop.right - crop.left,
        .height = crop.bottom - crop.top,
        .rotation = rotation,
        .mirror = mirror,
    };
}

fn sourcePoint(x: i32, y: i32, source: Size, transform: wl.Output.Transform) struct { i32, i32 } {
    const right = source.width - 1;
    const bottom = source.height - 1;
    return switch (transform) {
        .normal => .{ x, y },
        .@"90" => .{ y, bottom - x },
        .@"180" => .{ right - x, bottom - y },
        .@"270" => .{ right - y, x },
        .flipped => .{ right - x, y },
        .flipped_90 => .{ y, x },
        .flipped_180 => .{ x, bottom - y },
        .flipped_270 => .{ right - y, bottom - x },
        else => unreachable,
    };
}

fn mapEdge(edge: u32, scale: f64, device: i32) i32 {
    const pixels = @round(@as(f64, @floatFromInt(edge)) * scale);
    return @intFromFloat(@min(pixels, @as(f64, @floatFromInt(device))));
}

fn bytesPerPixel(format: wl.Shm.Format) i32 {
    return switch (format) {
        .rgb888, .bgr888 => 3,
        else => 4,
    };
}

const native_endian = @import("builtin").cpu.arch.endian();

/// A `dev_t` carried in a protocol array, in the array's host endianness.
fn deviceValue(bytes: []const u8) u64 {
    if (bytes.len < @sizeOf(u64)) return 0;
    return std.mem.readInt(u64, bytes[0..@sizeOf(u64)], native_endian);
}

/// DRM fourcc names for the negotiation log.
fn fourccName(fourcc: u32) []const u8 {
    return switch (fourcc) {
        c_gbm.DRM_FORMAT_XRGB8888 => "xrgb8888",
        c_gbm.DRM_FORMAT_ARGB8888 => "argb8888",
        c_gbm.DRM_FORMAT_XRGB2101010 => "xrgb2101010",
        c_gbm.DRM_FORMAT_ARGB2101010 => "argb2101010",
        c_gbm.DRM_FORMAT_XBGR2101010 => "xbgr2101010",
        c_gbm.DRM_FORMAT_ABGR2101010 => "abgr2101010",
        else => "an unhandled format",
    };
}

fn pixelFormat(format: wl.Shm.Format) ?av.AVPixelFormat {
    const little = @import("builtin").cpu.arch.endian() == .little;
    return switch (format) {
        // NVIDIA GLES can offer only BGR888. Its little-endian bytes are R, G, B.
        .bgr888 => av.AV_PIX_FMT_RGB24,
        .rgb888 => av.AV_PIX_FMT_BGR24,
        .xrgb8888, .argb8888 => if (little) av.AV_PIX_FMT_BGRA else av.AV_PIX_FMT_ARGB,
        .xbgr8888, .abgr8888 => if (little) av.AV_PIX_FMT_RGBA else av.AV_PIX_FMT_ABGR,
        // The packed 10-bit formats an HDR output's swapchain negotiates.
        // Their capture buffers hold the compositor's tone-mapped SDR
        // encode (src/capture_sdr.c), never PQ-encoded values.
        .xrgb2101010, .argb2101010 => if (little) av.AV_PIX_FMT_X2RGB10LE else av.AV_PIX_FMT_X2RGB10BE,
        .xbgr2101010, .abgr2101010 => if (little) av.AV_PIX_FMT_X2BGR10LE else av.AV_PIX_FMT_X2BGR10BE,
        else => null,
    };
}

fn formatName(format: wl.Shm.Format) []const u8 {
    return switch (format) {
        .bgr888 => "bgr888",
        .rgb888 => "rgb888",
        .xrgb8888 => "xrgb8888",
        .argb8888 => "argb8888",
        .xbgr8888 => "xbgr8888",
        .abgr8888 => "abgr8888",
        .xrgb2101010 => "xrgb2101010",
        .argb2101010 => "argb2101010",
        .xbgr2101010 => "xbgr2101010",
        .abgr2101010 => "abgr2101010",
        else => "an unhandled format",
    };
}
