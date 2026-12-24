//! Opt-in startup-only overlay qualification. The active primary framebuffer
//! stays unchanged. No desktop surfaces are promoted in this experiment.
//! No legacy cursor operations occur while the overlay is enabled.
const std = @import("std");
const c = @import("native_scene");
const motion = @import("native_overlay_motion.zig");
const nowNs = @import("platform").clock.monotonicNs;
const Path = c.struct_kms_path;
const Request = ?*c.drmModeAtomicReq;

const Property = struct { id: u32, value: u64 };
fn property(fd: c_int, plane: u32, name: [*:0]const u8) ?Property {
    const props: *c.drmModeObjectProperties = c.drmModeObjectGetProperties(fd, plane, c.DRM_MODE_OBJECT_PLANE) orelse return null;
    defer c.drmModeFreeObjectProperties(props);
    for (0..props.count_props) |i| {
        const entry: *c.drmModePropertyRes = c.drmModeGetProperty(fd, props.props[i]) orelse continue;
        defer c.drmModeFreeProperty(entry);
        if (c.strcmp(&entry.name, name) == 0) return .{ .id = entry.prop_id, .value = props.prop_values[i] };
    }
    return null;
}

const Chosen = struct { overlay: u32, primary: u32, framebuffer: u32 };
fn select(fd: c_int, path: *const Path) ?Chosen {
    if (path.crtc_index >= 32) return null;
    const mask = @as(u32, 1) << @intCast(path.crtc_index);
    const planes: *c.drmModePlaneRes = c.drmModeGetPlaneResources(fd) orelse return null;
    defer c.drmModeFreePlaneResources(planes);
    var primary: u32 = 0;
    var fb: u32 = 0;
    for (0..planes.count_planes) |i| {
        const plane: *c.drmModePlane = c.drmModeGetPlane(fd, planes.planes[i]) orelse continue;
        defer c.drmModeFreePlane(plane);
        if (plane.crtc_id != path.crtc or plane.fb_id == 0) continue;
        const kind = property(fd, plane.plane_id, "type") orelse return null;
        // Only the primary may be actively scanning out on this CRTC.
        if (kind.value != c.DRM_PLANE_TYPE_PRIMARY or primary != 0) return null;
        primary = plane.plane_id;
        fb = plane.fb_id;
    }
    if (primary == 0) return null;
    const primary_z = property(fd, primary, "zpos") orelse return null;
    for (0..planes.count_planes) |i| {
        const plane: *c.drmModePlane = c.drmModeGetPlane(fd, planes.planes[i]) orelse continue;
        defer c.drmModeFreePlane(plane);
        if (plane.crtc_id != 0 or plane.fb_id != 0 or plane.possible_crtcs & mask == 0) continue;
        const kind = property(fd, plane.plane_id, "type") orelse continue;
        const z = property(fd, plane.plane_id, "zpos") orelse continue;
        if (kind.value != c.DRM_PLANE_TYPE_OVERLAY or z.value <= primary_z.value) continue;
        for (0..plane.count_formats) |j| {
            if (plane.formats[j] == c.DRM_FORMAT_XRGB8888) return .{ .overlay = plane.plane_id, .primary = primary, .framebuffer = fb };
        }
    }
    return null;
}

const Buffer = struct {
    handle: u32 = 0,
    fb: u32 = 0,
    pitch: u32 = 0,
    size: u64 = 0,

    fn create(self: *Buffer, fd: c_int) bool {
        if (c.drmModeCreateDumbBuffer(fd, motion.width, motion.height, 32, 0, &self.handle, &self.pitch, &self.size) != 0) return false;
        if (self.pitch < motion.width * 4 or self.pitch % 4 != 0 or self.size < @as(u64, self.pitch) * motion.height or self.size > std.math.maxInt(usize)) return false;
        var offset: u64 = 0;
        if (c.drmModeMapDumbBuffer(fd, self.handle, &offset) != 0) return false;
        const mapping = c.mmap(null, @intCast(self.size), c.PROT_READ | c.PROT_WRITE, c.MAP_SHARED, fd, @intCast(offset));
        if (mapping == null or @intFromPtr(mapping) == std.math.maxInt(usize)) return false;
        defer _ = c.munmap(mapping, @intCast(self.size));
        const pixels: [*]u32 = @ptrCast(@alignCast(mapping.?));
        const stride: usize = self.pitch / 4;
        for (0..motion.height) |y| {
            for (0..motion.width) |x| {
                const border = x < 4 or y < 4 or x >= motion.width - 4 or y >= motion.height - 4;
                pixels[y * stride + x] = if (border) 0x00ffffff else if ((x / 32 + y / 32) % 2 == 0) 0x001753bb else 0x00ffb12a;
            }
        }
        const handles = [4]u32{ self.handle, 0, 0, 0 };
        const pitches = [4]u32{ self.pitch, 0, 0, 0 };
        const offsets = [4]u32{ 0, 0, 0, 0 };
        return c.drmModeAddFB2(fd, motion.width, motion.height, c.DRM_FORMAT_XRGB8888, &handles, &pitches, &offsets, &self.fb, 0) == 0;
    }

    fn destroy(self: *Buffer, fd: c_int) void {
        if (self.fb != 0) _ = c.drmModeRmFB(fd, self.fb);
        if (self.handle != 0) _ = c.drmModeDestroyDumbBuffer(fd, self.handle);
    }
};

const Plane = struct {
    id: u32,
    fb: u32,
    crtc: u32,
    src_x: u32,
    src_y: u32,
    src_w: u32,
    src_h: u32,
    x: u32,
    y: u32,
    w: u32,
    h: u32,

    fn init(fd: c_int, id: u32) ?Plane {
        return .{
            .id = id,
            .fb = (property(fd, id, "FB_ID") orelse return null).id,
            .crtc = (property(fd, id, "CRTC_ID") orelse return null).id,
            .src_x = (property(fd, id, "SRC_X") orelse return null).id,
            .src_y = (property(fd, id, "SRC_Y") orelse return null).id,
            .src_w = (property(fd, id, "SRC_W") orelse return null).id,
            .src_h = (property(fd, id, "SRC_H") orelse return null).id,
            .x = (property(fd, id, "CRTC_X") orelse return null).id,
            .y = (property(fd, id, "CRTC_Y") orelse return null).id,
            .w = (property(fd, id, "CRTC_W") orelse return null).id,
            .h = (property(fd, id, "CRTC_H") orelse return null).id,
        };
    }

    fn add(self: Plane, request: Request, key: u32, value: u64) bool {
        return c.drmModeAtomicAddProperty(request, self.id, key, value) >= 0;
    }

    fn position(self: Plane, request: Request, at: motion.Point) bool {
        return self.add(request, self.x, at.x) and self.add(request, self.y, at.y);
    }

    fn enable(self: Plane, request: Request, crtc_id: u32, fb_id: u32, at: motion.Point) bool {
        return self.add(request, self.fb, fb_id) and self.add(request, self.crtc, crtc_id) and
            self.add(request, self.src_x, 0) and self.add(request, self.src_y, 0) and
            self.add(request, self.src_w, @as(u64, motion.width) << 16) and self.add(request, self.src_h, @as(u64, motion.height) << 16) and
            self.add(request, self.w, motion.width) and self.add(request, self.h, motion.height) and self.position(request, at);
    }

    fn detach(self: Plane, fd: c_int) bool {
        const request: Request = c.drmModeAtomicAlloc() orelse return false;
        defer c.drmModeAtomicFree(request);
        return self.add(request, self.fb, 0) and self.add(request, self.crtc, 0) and c.drmModeAtomicCommit(fd, request, 0, null) == 0;
    }
};

fn unchanged(fd: c_int, path: *const Path, chosen: Chosen, overlay_active: bool, overlay_fb: u32) bool {
    const primary: *c.drmModePlane = c.drmModeGetPlane(fd, chosen.primary) orelse return false;
    defer c.drmModeFreePlane(primary);
    const overlay: *c.drmModePlane = c.drmModeGetPlane(fd, chosen.overlay) orelse return false;
    defer c.drmModeFreePlane(overlay);
    return primary.fb_id == chosen.framebuffer and primary.crtc_id == path.crtc and
        overlay.fb_id == (if (overlay_active) overlay_fb else 0) and overlay.crtc_id == (if (overlay_active) path.crtc else 0);
}

fn sequence(fd: c_int, crtc_id: u32) ?u64 {
    var count: u64 = 0;
    var ns: u64 = 0;
    return if (c.drmCrtcGetSequence(fd, crtc_id, &count, &ns) == 0) count else null;
}

fn move(fd: c_int, plane: Plane, at: motion.Point, flags: u32) bool {
    const request: Request = c.drmModeAtomicAlloc() orelse return false;
    defer c.drmModeAtomicFree(request);
    return plane.position(request, at) and c.drmModeAtomicCommit(fd, request, flags, null) == 0;
}

pub fn run(fd: c_int, path: *const Path) bool {
    if (path.mode.transform != 0 or path.hdr_white != 0 or path.mode.width <= 0 or path.mode.height <= 0) return false;
    const w: u32 = @intCast(path.mode.width);
    const h: u32 = @intCast(path.mode.height);
    const initial = motion.point(w, h, 0) orelse return false;
    if (c.drmSetClientCap(fd, c.DRM_CLIENT_CAP_ATOMIC, 1) != 0) {
        std.debug.print("clint-overlay atomic capability refused errno={d}\n", .{std.c._errno().*});
        return false;
    }
    defer _ = c.drmSetClientCap(fd, c.DRM_CLIENT_CAP_ATOMIC, 0);
    const chosen = select(fd, path) orelse {
        std.debug.print("clint-overlay no compatible idle RGB overlay above active primary\n", .{});
        return false;
    };
    const plane = Plane.init(fd, chosen.overlay) orelse return false;
    var buffer: Buffer = .{};
    var active = false;
    // Never remove a framebuffer that still belongs to the overlay. A failed
    // detach aborts the entire private KMS session and closes its descriptor.
    defer if (!active) buffer.destroy(fd);
    if (!buffer.create(fd)) {
        std.debug.print("clint-overlay buffer allocation refused errno={d}\n", .{std.c._errno().*});
        return false;
    }
    const request: Request = c.drmModeAtomicAlloc() orelse return false;
    defer c.drmModeAtomicFree(request);
    if (!plane.enable(request, path.crtc, buffer.fb, initial)) return false;
    if (c.drmModeAtomicCommit(fd, request, c.DRM_MODE_ATOMIC_TEST_ONLY, null) != 0) {
        std.debug.print("clint-overlay enable TEST_ONLY refused\n", .{});
        return false;
    }
    if (c.drmModeAtomicCommit(fd, request, 0, null) != 0) {
        std.debug.print("clint-overlay enable refused errno={d}\n", .{std.c._errno().*});
        return false;
    }
    active = true;
    defer if (active and plane.detach(fd)) {
        active = false;
    };
    if (!unchanged(fd, path, chosen, true, buffer.fb)) return false;
    const second = motion.point(w, h, 1).?;
    const position_test = move(fd, plane, second, c.DRM_MODE_ATOMIC_TEST_ONLY);
    const async_test = position_test and move(fd, plane, second, c.DRM_MODE_ATOMIC_TEST_ONLY | c.DRM_MODE_PAGE_FLIP_ASYNC);
    if (!position_test) {
        std.debug.print("clint-overlay position TEST_ONLY refused errno={d}\n", .{std.c._errno().*});
        return false;
    }
    std.debug.print("clint-overlay start crtc={d} primary={d} primary_fb={d} overlay={d} overlay_fb={d} position_test=1 async_test={d} size=320x240\n",
        .{ path.crtc, chosen.primary, chosen.framebuffer, chosen.overlay, buffer.fb, @intFromBool(async_test) });
    _ = c.usleep(200_000); // Make the initial rectangle visible even on a fast commit path.
    var prior = sequence(fd, path.crtc) orelse return false;
    const started = nowNs();
    var total_ns: u64 = 0;
    var max_ns: u64 = 0;
    var same_vblank: u32 = 0;
    var next_vblank: u32 = 0;
    var skipped_vblank: u32 = 0;
    for (1..motion.moves + 1) |i| {
        const at = motion.point(w, h, @intCast(i)).?;
        const before = nowNs();
        if (!move(fd, plane, at, 0)) {
            std.debug.print("clint-overlay move refused step={d} errno={d}\n", .{ i, std.c._errno().* });
            return false;
        }
        const elapsed = nowNs() -| before;
        total_ns +|= elapsed;
        max_ns = @max(max_ns, elapsed);
        const current = sequence(fd, path.crtc) orelse return false;
        if (current < prior) return false;
        switch (current - prior) {
            0 => same_vblank += 1,
            1 => next_vblank += 1,
            else => skipped_vblank += 1,
        }
        prior = current;
    }
    const duration = nowNs() -| started;
    const last = motion.point(w, h, motion.moves).?;
    if ((property(fd, plane.id, "CRTC_X") orelse return false).value != last.x or
        (property(fd, plane.id, "CRTC_Y") orelse return false).value != last.y or
        !unchanged(fd, path, chosen, true, buffer.fb)) return false;
    _ = c.usleep(250_000);
    if (!plane.detach(fd)) return false;
    active = false;
    if (!unchanged(fd, path, chosen, false, buffer.fb)) return false;
    std.debug.print("clint-overlay PASS moves={d} primary_unchanged=1 detached=1 duration_ms={d} position_update_mean_us={d} position_update_max_us={d} same_sequence={d} next_sequence={d} skipped_sequence={d} async_test={d}\n",
        .{ motion.moves, duration / std.time.ns_per_ms, total_ns / motion.moves / std.time.ns_per_us, max_ns / std.time.ns_per_us, same_vblank, next_vblank, skipped_vblank, @intFromBool(async_test) });
    return true;
}
