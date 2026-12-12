//! Wayland output capture. One SHM buffer and one request in flight, with a
//! frame rate ceiling. The compositor can leave the request waiting for damage.
const std = @import("std");
const c = @import("c");
const av = @import("c_av");
const wayland = @import("wayland").client;
const wl = wayland.wl;
const ext = wayland.ext;
const clock = @import("platform").clock;
const Encoder = @import("encoder.zig");
const a = std.heap.c_allocator;

const frame_interval_ms = 33;
// FFmpeg SIMD reads may reach past the last input pixel.
const padding_bytes = av.AV_INPUT_BUFFER_PADDING_SIZE;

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
        if (message == .name) self.matches = std.mem.eql(u8, self.owner.name, std.mem.span(message.name.name));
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

const Capture = struct {
    name: []const u8,
    outputs: std.ArrayList(*Output) = .empty,
    output: ?*Output = null,
    shm: ?*wl.Shm = null,
    sources: ?*ext.OutputImageCaptureSourceManagerV1 = null,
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

    fn deinit(self: *Capture) void {
        if (self.frame) |frame| frame.destroy();
        if (self.session) |session| session.destroy();
        if (self.buffer) |buffer| buffer.deinit();
        if (self.manager) |manager| manager.destroy();
        if (self.sources) |sources| sources.destroy();
        if (self.shm) |shm| shm.destroy();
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
        } else if (std.mem.eql(u8, interface, std.mem.span(ext.OutputImageCaptureSourceManagerV1.interface.name))) {
            self.sources = try registry.bind(id, ext.OutputImageCaptureSourceManagerV1, 1);
        } else if (std.mem.eql(u8, interface, std.mem.span(ext.ImageCopyCaptureManagerV1.interface.name))) {
            self.manager = try registry.bind(id, ext.ImageCopyCaptureManagerV1, 1);
        }
    }

    fn sessionEvent(_: *ext.ImageCopyCaptureSessionV1, message: ext.ImageCopyCaptureSessionV1.Event, self: *Capture) void {
        switch (message) {
            .buffer_size => |size| {
                self.constraints_ready = false;
                self.format = null;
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
            .done => {
                self.constraints_ready = true;
                if (self.format) |format| {
                    std.log.info("recording from {s} capture buffers", .{formatName(format)});
                } else {
                    std.log.warn("no supported capture format; see the formats offered above", .{});
                    self.failure = error.NoSupportedCaptureFormat;
                }
            },
            .stopped => self.stopped = true,
            .dmabuf_device, .dmabuf_format => {},
        }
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
                self.ready = true;
            },
            .failed => |info| {
                frame.destroy();
                self.frame = null;
                self.stopped = true;
                const reason = @backingInt(info.reason);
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

/// Captures `name` into the staging file for `path` and returns the
/// destination actually published. `path` is the frozen default-destination
/// base when `auto_destination` is set (the publication suffixes around
/// collisions and reports the real name), or the exact destination
/// otherwise.
pub fn run(name: []const u8, path: [:0]const u8, region: ?Region, display_fd: c_int, stop_fd: c_int, auto_destination: bool) ![]const u8 {
    const display = try wl.Display.connectToFd(display_fd);
    defer display.disconnect();
    var capture: Capture = .{ .name = name };
    defer capture.deinit();
    const registry = try display.getRegistry();
    defer registry.destroy();
    registry.setListener(*Capture, Capture.registryEvent, &capture);
    if (display.roundtrip() != .SUCCESS or display.roundtrip() != .SUCCESS) return error.DisplayFailed;
    if (capture.failure) |err| return err;
    for (capture.outputs.items) |output| {
        if (output.matches) {
            capture.output = output;
            break;
        }
    }
    const output = capture.output orelse return error.OutputNotFound;
    const sources = capture.sources orelse return error.CaptureUnavailable;
    const manager = capture.manager orelse return error.CaptureUnavailable;
    if (capture.shm == null) return error.CaptureUnavailable;
    const source = try sources.createSource(output.proxy);
    defer source.destroy();
    const session = try manager.createSession(source, .{ .paint_cursors = true });
    capture.session = session;
    session.setListener(*Capture, Capture.sessionEvent, &capture);

    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(a);
    var encoder: Encoder = undefined;
    var transform: ?wl.Output.Transform = null;
    defer if (transform != null) encoder.deinit();
    while (!capture.stopped) {
        if (display.dispatchPending() != .SUCCESS) break;
        if (capture.failure) |err| {
            if (transform == null) return err;
            std.log.warn("screen capture stopped: {}", .{err});
            break;
        }
        if (capture.stopped) break;
        const now = clock.monotonicMs();
        if (capture.ready) {
            capture.ready = false;
            if (transform) |previous| {
                if (previous != capture.transform) break;
            }
            const buffer = capture.buffer.?;
            const frame = try view(buffer, capture.transform, region, &scratch);
            if (transform == null) {
                try encoder.init(path, frame.size.width, frame.size.height, auto_destination);
                transform = capture.transform;
            }
            try encoder.add(frame.pixels, frame.stride, frame.size.width, frame.size.height, pixelFormat(buffer.format).?, capture.presentation_ms orelse now);
        }
        const wait: ?i64 = if (capture.constraints_ready and capture.frame == null) @max(0, capture.next_request_ms - now) else null;
        if (wait == 0) try capture.request(now);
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

fn view(buffer: Buffer, transform: wl.Output.Transform, region: ?Region, scratch: *std.ArrayList(u8)) !View {
    const source = buffer.size;
    const rotated = switch (transform) {
        .@"90", .@"270", .flipped_90, .flipped_270 => true,
        else => false,
    };
    const upright: Size = if (rotated) .{ .width = source.height, .height = source.width } else source;
    const left = if (region) |box| mapEdge(box.x, box.scale, upright.width) else 0;
    const top = if (region) |box| mapEdge(box.y, box.scale, upright.height) else 0;
    const right = if (region) |box| mapEdge(@as(u32, box.x) + box.width, box.scale, upright.width) else upright.width;
    const bottom = if (region) |box| mapEdge(@as(u32, box.y) + box.height, box.scale, upright.height) else upright.height;
    const size: Size = .{ .width = right - left, .height = bottom - top };
    if (size.width <= 0 or size.height <= 0) return error.InvalidRegion;
    const pixel_bytes = bytesPerPixel(buffer.format);
    if (transform == .normal) {
        const offset: usize = @intCast(top * buffer.stride + left * pixel_bytes);
        return .{ .pixels = buffer.pixels.ptr + offset, .stride = buffer.stride, .size = size };
    }

    const stride = size.width * pixel_bytes;
    const len: usize = @intCast(stride * size.height);
    try scratch.resize(a, len + padding_bytes);
    @memset(scratch.items[len..], 0);
    // Keep each rotated pixel copy a fixed size, including packed RGB24.
    switch (pixel_bytes) {
        inline 3, 4 => |step| {
            var offset: usize = 0;
            for (@intCast(top)..@intCast(bottom)) |y| {
                for (@intCast(left)..@intCast(right)) |x| {
                    const source_x, const source_y = sourcePoint(@intCast(x), @intCast(y), source, transform);
                    const start: usize = @intCast(source_y * buffer.stride + source_x * step);
                    @memcpy(scratch.items[offset..][0..step], buffer.pixels[start..][0..step]);
                    offset += step;
                }
            }
        },
        else => unreachable,
    }
    return .{ .pixels = scratch.items.ptr, .stride = stride, .size = size };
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
