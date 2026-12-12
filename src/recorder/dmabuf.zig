//! DMA-BUF capture transport: negotiation, format and modifier selection,
//! and the recorder-owned capture buffers; see
//! docs/plans/recording-gpu-resident-capture.md. The compositor names its
//! device and offers formats through the capture session's constraints;
//! this module resolves that device, allocates buffers on it with GBM, and
//! wraps them as wl_buffers through linux-dmabuf. The compositor then
//! blits captures straight into the recorder's buffers (GPU to GPU, no
//! readback), where the SHM transport has it read pixels back into shared
//! memory.
const std = @import("std");
const c = @import("c");
const gbm_c = @import("c_gbm");
const wayland = @import("wayland").client;
const wl = wayland.wl;
const zwp = wayland.zwp;
const a = std.heap.c_allocator;

/// The capture pool's hard limit: the sponsor's C2 invariant.
pub const pool_limit = 4;
/// DRM render-node minors, the range `vaapi.zig` already probes.
const first_render_minor = 128;
const render_minor_count = 64;
/// DRM_FORMAT_MOD_LINEAR: drm_fourcc.h spells the layout modifiers through
/// macro calls the C translation cannot evaluate, so the two the recorder
/// reads are stated here.
pub const modifier_linear: u64 = 0;
/// DRM_FORMAT_MOD_INVALID: same as above.
pub const modifier_invalid: u64 = (1 << 56) - 1;

/// One format the capture session offered, with the modifiers wlroots
/// advertised for it (`dmabuf_format` events).
pub const Offered = struct {
    fourcc: u32,
    modifiers: std.ArrayList(u64) = .empty,
};

/// The negotiated transport: which device to allocate on, and in which
/// format and modifier the compositor will blit.
pub const Negotiated = struct {
    node: [:0]const u8,
    fourcc: u32,
    modifier: u64,
};

pub const Size = struct { width: u32, height: u32 };

/// Adds `format`'s modifier to the offer for `format`, starting one if it
/// is the first seen.
pub fn offer(offers: *std.ArrayList(Offered), format: u32, modifier: u64) !void {
    for (offers.items) |*existing| {
        if (existing.fourcc != format) continue;
        try existing.modifiers.append(a, modifier);
        return;
    }
    var fresh: Offered = .{ .fourcc = format };
    errdefer fresh.modifiers.deinit(a);
    try fresh.modifiers.append(a, modifier);
    try offers.append(a, fresh);
}

/// The format and modifier to capture in, from what the session offered:
/// the 8-bit fallbacks every wlroots source advertises first (their
/// captures come from the same SDR encode the SHM path consumes), a
/// linear layout first (every importer agrees on it), then whatever else
/// the compositor offered. Null when nothing usable was offered.
pub fn select(offers: []const Offered, comptime supportsFormat: fn (u32) bool) ?struct { fourcc: u32, modifier: u64 } {
    const fallbacks = [_]u32{ gbm_c.DRM_FORMAT_XRGB8888, gbm_c.DRM_FORMAT_ARGB8888 };
    for (fallbacks) |fourcc| {
        for (offers) |candidate| {
            if (candidate.fourcc != fourcc) continue;
            for (candidate.modifiers.items) |modifier| {
                if (modifier == modifier_linear) return .{ .fourcc = fourcc, .modifier = modifier };
            }
        }
    }
    for (fallbacks) |fourcc| {
        for (offers) |candidate| {
            if (candidate.fourcc == fourcc and candidate.modifiers.items.len > 0)
                return .{ .fourcc = fourcc, .modifier = candidate.modifiers.items[0] };
        }
    }
    for (offers) |candidate| {
        if (!supportsFormat(candidate.fourcc)) continue;
        for (candidate.modifiers.items) |modifier| {
            if (modifier == modifier_linear) return .{ .fourcc = candidate.fourcc, .modifier = modifier };
        }
    }
    for (offers) |candidate| {
        if (!supportsFormat(candidate.fourcc)) continue;
        if (candidate.modifiers.items.len > 0) return .{ .fourcc = candidate.fourcc, .modifier = candidate.modifiers.items[0] };
    }
    return null;
}

/// The render node wlroots named (`dev_t` of its DRM device), or null when
/// it cannot be found under /dev/dri.
pub fn resolveDevice(dev: u64, path: *[32]u8) ?[:0]const u8 {
    for (first_render_minor..first_render_minor + render_minor_count) |minor| {
        const written = std.fmt.bufPrint(path, "/dev/dri/renderD{d}", .{minor}) catch return null;
        path[written.len] = 0;
        const node = path[0..written.len :0];
        var stats: c.struct_stat = undefined;
        if (c.stat(node.ptr, &stats) != 0) continue;
        if (stats.st_rdev == dev) return node;
    }
    return null;
}

/// One recorder-owned capture buffer: a GBM allocation on the compositor's
/// device, wrapped as a wl_buffer through linux-dmabuf.
pub const Buffer = struct {
    bo: *gbm_c.struct_gbm_bo,
    buffer: *wl.Buffer,
    fourcc: u32,
    modifier: u64,
    width: u32,
    height: u32,

    /// Allocates on `device` in the negotiated format and modifier and
    /// wraps the result for Wayland. The creation roundtrips the display
    /// so a compositor refusal surfaces here, while it is still nameable.
    pub fn init(display: *wl.Display, dmabuf: *zwp.LinuxDmabufV1, device: *gbm_c.struct_gbm_device, size: Size, negotiated: Negotiated) !Buffer {
        const bo = blk: {
            if (negotiated.modifier == modifier_invalid) {
                break :blk gbm_c.gbm_bo_create(device, size.width, size.height, negotiated.fourcc, gbm_c.GBM_BO_USE_RENDERING | gbm_c.GBM_BO_USE_LINEAR);
            }
            const modifier = negotiated.modifier;
            break :blk gbm_c.gbm_bo_create_with_modifiers2(device, size.width, size.height, negotiated.fourcc, &modifier, 1, gbm_c.GBM_BO_USE_RENDERING);
        } orelse return error.CannotAllocateCaptureBuffer;
        errdefer gbm_c.gbm_bo_destroy(bo);
        const count = gbm_c.gbm_bo_get_plane_count(bo);
        if (count < 1 or count > 4) return error.InvalidCapturePlaneCount;
        const plane_count: u32 = @intCast(count);
        var plane_fds: [4]c_int = @splat(-1);
        defer for (plane_fds) |fd| {
            if (fd >= 0) _ = c.close(fd);
        };
        const params = try dmabuf.createParams();
        defer params.destroy();
        for (0..plane_count) |plane| {
            const fd = gbm_c.gbm_bo_get_fd_for_plane(bo, @intCast(plane));
            if (fd < 0) return error.CannotAllocateCaptureBuffer;
            plane_fds[plane] = fd;
            params.add(fd, @intCast(plane), @intCast(gbm_c.gbm_bo_get_offset(bo, @intCast(plane))), @intCast(gbm_c.gbm_bo_get_stride_for_plane(bo, @intCast(plane))), @truncate(negotiated.modifier >> 32), @truncate(negotiated.modifier));
        }
        var result: Import = .{};
        params.setListener(*Import, Import.event, &result);
        params.create(@intCast(size.width), @intCast(size.height), negotiated.fourcc, .{});
        errdefer if (result.buffer) |buffer| buffer.destroy();
        while (!result.done) {
            if (display.roundtrip() != .SUCCESS) return error.DisplayFailed;
        }
        return .{
            .bo = bo,
            .buffer = result.buffer orelse return error.CaptureDmabufRejected,
            .fourcc = negotiated.fourcc,
            .modifier = gbm_c.gbm_bo_get_modifier(bo),
            .width = size.width,
            .height = size.height,
        };
    }

    pub fn deinit(self: *Buffer) void {
        self.buffer.destroy();
        gbm_c.gbm_bo_destroy(self.bo);
    }
};

const Import = struct {
    done: bool = false,
    buffer: ?*wl.Buffer = null,

    fn event(_: *zwp.LinuxBufferParamsV1, message: zwp.LinuxBufferParamsV1.Event, self: *Import) void {
        switch (message) {
            .created => |created| self.buffer = created.buffer,
            .failed => {},
        }
        self.done = true;
    }
};

/// The bounded capture pool (C2a.2): up to `pool_limit` recorder-owned
/// buffers cycling through an explicit lifecycle — free, then capturing
/// (attached to an outstanding frame request), then consuming (the
/// compositor blitted; the recorder is reading) — and back to free when
/// the reader retires it. Acquisition never blocks: with no free buffer
/// the capture tick is simply skipped, so recorder backpressure can never
/// reach the compositor.
pub const Pool = struct {
    fd: c_int,
    device: *gbm_c.struct_gbm_device,
    entries: []Entry,
    free_count: usize,

    pub const State = enum { free, capturing, consuming };

    pub const Entry = struct {
        buffer: Buffer,
        index: usize,
        state: State = .free,
    };

    /// The whole pool at the constraint size, or a named error that leaves
    /// the caller on the SHM transport. A partial pool is never returned:
    /// the limit is part of the contract, not a best effort.
    pub fn init(display: *wl.Display, dmabuf: *zwp.LinuxDmabufV1, negotiated: Negotiated, size: Size) !Pool {
        const fd = c.open(negotiated.node.ptr, c.O_RDWR | c.O_CLOEXEC);
        if (fd < 0) return error.CaptureDeviceUnavailable;
        errdefer _ = c.close(fd);
        const device = gbm_c.gbm_create_device(fd) orelse return error.CaptureDeviceUnavailable;
        errdefer gbm_c.gbm_device_destroy(device);
        const entries = a.alloc(Entry, pool_limit) catch return error.OutOfMemory;
        errdefer a.free(entries);
        var created: usize = 0;
        errdefer for (entries[0..created]) |*entry| entry.buffer.deinit();
        for (entries, 0..) |*entry, index| {
            entry.* = .{ .buffer = try Buffer.init(display, dmabuf, device, size, negotiated), .index = index };
            created += 1;
        }
        return .{ .fd = fd, .device = device, .entries = entries, .free_count = entries.len };
    }

    pub fn deinit(self: *Pool) void {
        for (self.entries) |*entry| entry.buffer.deinit();
        a.free(self.entries);
        gbm_c.gbm_device_destroy(self.device);
        _ = c.close(self.fd);
    }

    /// A buffer for the next frame request, or null when all are busy: the
    /// caller skips this capture tick without blocking anyone.
    pub fn acquire(self: *Pool) ?*Entry {
        if (self.free_count == 0) return null;
        for (self.entries) |*entry| {
            if (entry.state != .free) continue;
            entry.state = .capturing;
            self.free_count -= 1;
            return entry;
        }
        return null;
    }

    /// The compositor finished the blit for a capturing buffer.
    pub fn delivered(_: *Pool, entry: *Entry) void {
        if (entry.state == .capturing) entry.state = .consuming;
    }

    /// The reader finished; the buffer may carry a new capture.
    pub fn release(self: *Pool, entry: *Entry) void {
        if (entry.state == .consuming) {
            entry.state = .free;
            self.free_count += 1;
        }
    }

    pub fn inFlight(self: *const Pool) usize {
        return self.entries.len - self.free_count;
    }
};
