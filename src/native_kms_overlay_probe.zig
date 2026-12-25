//! Opt-in startup-only overlay qualification. The active primary framebuffer
//! stays unchanged. No desktop surfaces are promoted in this experiment.
//! No legacy cursor operations occur while the overlay is enabled.
const std = @import("std");
const c = @import("native_scene");
const Timing = @import("native_kms_timing.zig");
const motion = @import("native_overlay_motion.zig");
const window_model = @import("native_overlay_window.zig");
const reuse = @import("native_overlay_reuse.zig");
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

// Explicit hardware blend mode is mandatory for padding. A transparent
// pixel must pass the background through, not become a black rectangle.
fn premultipliedPlane(fd: c_int, plane: u32) bool {
    const props: *c.drmModeObjectProperties = c.drmModeObjectGetProperties(fd, plane, c.DRM_MODE_OBJECT_PLANE) orelse return false;
    defer c.drmModeFreeObjectProperties(props);
    var premultiplied = false;
    for (0..props.count_props) |i| {
        const entry: *c.drmModePropertyRes = c.drmModeGetProperty(fd, props.props[i]) orelse return false;
        defer c.drmModeFreeProperty(entry);
        if (c.strcmp(&entry.name, "alpha") == 0 and props.prop_values[i] != 0xffff) return false;
        if (c.strcmp(&entry.name, "pixel blend mode") == 0) {
            for (0..@as(usize, @intCast(entry.count_enums))) |j| {
                if (entry.enums[j].value == props.prop_values[i] and c.strcmp(&entry.enums[j].name, "Pre-multiplied") == 0) premultiplied = true;
            }
        }
    }
    return premultiplied;
}

const Chosen = struct { overlay: u32, primary: u32, framebuffer: u32 };
fn select(fd: c_int, path: *const Path, format: u32, allow_cursor: bool) ?Chosen {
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
        if (allow_cursor and kind.value == c.DRM_PLANE_TYPE_CURSOR) continue;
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
            if (plane.formats[j] == format) return .{ .overlay = plane.plane_id, .primary = primary, .framebuffer = fb };
        }
    }
    return null;
}

const Alpha = struct { opaque_pixels: u64 = 0, translucent: u64 = 0, transparent: u64 = 0 };

const Buffer = struct {
    handle: u32 = 0,
    fb: u32 = 0,
    pitch: u32 = 0,
    size: u64 = 0,

    fn create(self: *Buffer, fd: c_int, w: u32, h: u32, cursor: ?*const c.struct_direct_cursor, target: bool) bool {
        if (c.drmModeCreateDumbBuffer(fd, w, h, 32, 0, &self.handle, &self.pitch, &self.size) != 0) return false;
        if (self.pitch < w * 4 or self.pitch % 4 != 0 or self.size < @as(u64, self.pitch) * h or self.size > std.math.maxInt(usize)) return false;
        var offset: u64 = 0;
        if (c.drmModeMapDumbBuffer(fd, self.handle, &offset) != 0) return false;
        const mapping = c.mmap(null, @intCast(self.size), c.PROT_READ | c.PROT_WRITE, c.MAP_SHARED, fd, @intCast(offset));
        if (mapping == null or @intFromPtr(mapping) == std.math.maxInt(usize)) return false;
        defer _ = c.munmap(mapping, @intCast(self.size));
        const pixels: [*]u32 = @ptrCast(@alignCast(mapping.?));
        const stride: usize = self.pitch / 4;
        if (cursor) |source| {
            @memset(pixels[0 .. @as(usize, @intCast(self.size)) / 4], 0);
            const image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, @intCast(w), @intCast(h), pixels, @intCast(self.pitch)) orelse return false;
            defer _ = c.pixman_image_unref(image);
            var local = source.*;
            local.stamp.position.x = 0;
            local.stamp.position.y = 0;
            if (!c.direct_cursor_paint(&local, image)) return false;
        } else {
            for (0..h) |y| {
                for (0..w) |x| {
                    const border = x < 4 or y < 4 or x >= w - 4 or y >= h - 4;
                    pixels[y * stride + x] = if (target) motion.bullseye(x, y) else if (border) 0x00ffffff else if ((x / 32 + y / 32) % 2 == 0) 0x001753bb else 0x00ffb12a;
                }
            }
        }
        const handles = [4]u32{ self.handle, 0, 0, 0 };
        const pitches = [4]u32{ self.pitch, 0, 0, 0 };
        const offsets = [4]u32{ 0, 0, 0, 0 };
        return c.drmModeAddFB2(fd, w, h, if (cursor != null) c.DRM_FORMAT_ARGB8888 else c.DRM_FORMAT_XRGB8888, &handles, &pitches, &offsets, &self.fb, 0) == 0;
    }

    fn createWindow(self: *Buffer, fd: c_int, window: *c.struct_surface, box: c.struct_rediwm_snap) ?Alpha {
        const w: u32 = @intCast(box.width);
        const h: u32 = @intCast(box.height);
        if (c.drmModeCreateDumbBuffer(fd, w, h, 32, 0, &self.handle, &self.pitch, &self.size) != 0) return null;
        if (self.pitch < w * 4 or self.pitch % 4 != 0 or self.size < @as(u64, self.pitch) * h or self.size > std.math.maxInt(usize)) return null;
        var offset: u64 = 0;
        if (c.drmModeMapDumbBuffer(fd, self.handle, &offset) != 0) return null;
        const mapping = c.mmap(null, @intCast(self.size), c.PROT_READ | c.PROT_WRITE, c.MAP_SHARED, fd, @intCast(offset));
        if (mapping == null or @intFromPtr(mapping) == std.math.maxInt(usize)) return null;
        defer _ = c.munmap(mapping, @intCast(self.size));
        const pixels: [*]u32 = @ptrCast(@alignCast(mapping.?));
        @memset(pixels[0 .. @as(usize, @intCast(self.size)) / 4], 0);
        const image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, box.width, box.height, pixels, @intCast(self.pitch)) orelse return null;
        defer _ = c.pixman_image_unref(image);
        if (!c.compose_window(window, image, box)) return null;
        var counts: Alpha = .{};
        const stride: usize = self.pitch / 4;
        for (0..h) |y| {
            for (0..w) |x| {
                const alpha = pixels[y * stride + x] >> 24;
                if (alpha == 0) counts.transparent += 1 else if (alpha == 255) counts.opaque_pixels += 1 else counts.translucent += 1;
            }
        }
        if (counts.opaque_pixels + counts.translucent == 0) return null;
        const handles = [4]u32{ self.handle, 0, 0, 0 };
        const pitches = [4]u32{ self.pitch, 0, 0, 0 };
        const offsets = [4]u32{ 0, 0, 0, 0 };
        if (c.drmModeAddFB2(fd, w, h, c.DRM_FORMAT_ARGB8888, &handles, &pitches, &offsets, &self.fb, 0) != 0) return null;
        return counts;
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

    fn positionSigned(self: Plane, request: Request, x: i32, y: i32) bool {
        return self.add(request, self.x, window_model.signedCoordinate(x)) and self.add(request, self.y, window_model.signedCoordinate(y));
    }

    fn attach(self: Plane, request: Request, crtc_id: u32, fb_id: u32, w: u32, h: u32) bool {
        return self.add(request, self.fb, fb_id) and self.add(request, self.crtc, crtc_id) and
            self.add(request, self.src_x, 0) and self.add(request, self.src_y, 0) and
            self.add(request, self.src_w, @as(u64, w) << 16) and self.add(request, self.src_h, @as(u64, h) << 16) and
            self.add(request, self.w, w) and self.add(request, self.h, h);
    }

    fn enable(self: Plane, request: Request, crtc_id: u32, fb_id: u32, w: u32, h: u32, at: motion.Point) bool {
        return self.attach(request, crtc_id, fb_id, w, h) and self.position(request, at);
    }

    fn enableSigned(self: Plane, request: Request, crtc_id: u32, fb_id: u32, w: u32, h: u32, x: i32, y: i32) bool {
        return self.attach(request, crtc_id, fb_id, w, h) and self.positionSigned(request, x, y);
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
    const chosen = select(fd, path, c.DRM_FORMAT_XRGB8888, false) orelse {
        std.debug.print("clint-overlay no compatible idle RGB overlay above active primary\n", .{});
        return false;
    };
    const plane = Plane.init(fd, chosen.overlay) orelse return false;
    var buffer: Buffer = .{};
    var active = false;
    // Never remove a framebuffer that still belongs to the overlay. A failed
    // detach aborts the entire private KMS session and closes its descriptor.
    defer if (!active) buffer.destroy(fd);
    if (!buffer.create(fd, motion.width, motion.height, null, false)) {
        std.debug.print("clint-overlay buffer allocation refused errno={d}\n", .{std.c._errno().*});
        return false;
    }
    const request: Request = c.drmModeAtomicAlloc() orelse return false;
    defer c.drmModeAtomicFree(request);
    if (!plane.enable(request, path.crtc, buffer.fb, motion.width, motion.height, initial)) return false;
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

fn cursorPlane(fd: c_int, path: *const Path, allow_active: bool) ?Plane {
    if (path.crtc_index >= 32) return null;
    const mask = @as(u32, 1) << @intCast(path.crtc_index);
    const planes: *c.drmModePlaneRes = c.drmModeGetPlaneResources(fd) orelse return null;
    defer c.drmModeFreePlaneResources(planes);
    for (0..planes.count_planes) |i| {
        const found: *c.drmModePlane = c.drmModeGetPlane(fd, planes.planes[i]) orelse continue;
        defer c.drmModeFreePlane(found);
        if (found.possible_crtcs & mask == 0 or
            ((found.crtc_id != 0 or found.fb_id != 0) and !(allow_active and found.crtc_id == path.crtc and found.fb_id != 0))) continue;
        const kind = property(fd, found.plane_id, "type") orelse continue;
        if (kind.value != c.DRM_PLANE_TYPE_CURSOR) continue;
        for (0..found.count_formats) |j| {
            if (found.formats[j] == c.DRM_FORMAT_ARGB8888) return Plane.init(fd, found.plane_id);
        }
    }
    return null;
}

const Pair = struct { box: motion.Point, cursor: motion.Point };

fn pointerPair(head: *const c.struct_output_head, cursor: *const c.struct_direct_cursor, cw: u32, ch: u32) ?Pair {
    const seat = head.server.*.seat;
    const box = cursor.stamp.position;
    if (cursor.image == null or box.x < 0 or box.y < 0 or head.pixels.width <= 0 or head.pixels.height <= 0) return null;
    const w: u32 = @intCast(head.pixels.width);
    const h: u32 = @intCast(head.pixels.height);
    const left: u32 = @intCast(box.x);
    const top: u32 = @intCast(box.y);
    if (cw > w or ch > h or left > w - cw or top > h - ch) return null;
    const px = c.wl_fixed_to_int(seat.*.x) - head.pixels.x;
    const py = c.wl_fixed_to_int(seat.*.y) - head.pixels.y;
    return .{ .box = motion.centered(w, h, px, py) orelse return null, .cursor = .{ .x = left, .y = top } };
}

fn detachPair(fd: c_int, overlay: Plane, cursor: Plane) bool {
    const request: Request = c.drmModeAtomicAlloc() orelse return false;
    defer c.drmModeAtomicFree(request);
    return overlay.add(request, overlay.fb, 0) and overlay.add(request, overlay.crtc, 0) and
        cursor.add(request, cursor.fb, 0) and cursor.add(request, cursor.crtc, 0) and
        c.drmModeAtomicCommit(fd, request, 0, null) == 0;
}

fn pairState(fd: c_int, overlay: Plane, cursor: Plane, pair: Pair, cursor_fb: u32) bool {
    return (property(fd, overlay.id, "CRTC_X") orelse return false).value == pair.box.x and
        (property(fd, overlay.id, "CRTC_Y") orelse return false).value == pair.box.y and
        (property(fd, cursor.id, "CRTC_X") orelse return false).value == pair.cursor.x and
        (property(fd, cursor.id, "CRTC_Y") orelse return false).value == pair.cursor.y and
        (property(fd, cursor.id, "FB_ID") orelse return false).value == cursor_fb;
}

fn movePair(fd: c_int, overlay: Plane, cursor: Plane, pair: Pair, flags: u32) bool {
    const request: Request = c.drmModeAtomicAlloc() orelse return false;
    defer c.drmModeAtomicFree(request);
    return overlay.position(request, pair.box) and cursor.position(request, pair.cursor) and
        c.drmModeAtomicCommit(fd, request, flags, null) == 0;
}

// The probe runs before session readiness. Only the normal libinput context
// is polled, with seat disable aborting the test. The Wayland event loop has not
// started; repaint requests wait for normal startup after both planes detach.
pub fn runPointer(fd: c_int, path: *const Path, input: ?*c.struct_direct_input, head: *const c.struct_output_head) bool {
    if (input == null or path.mode.transform != 0 or path.hdr_white != 0 or head.mode.scale != c.SCALE_UNIT) return false;
    var width_cap: u64 = 0;
    var height_cap: u64 = 0;
    if (c.drmGetCap(fd, c.DRM_CAP_CURSOR_WIDTH, &width_cap) != 0 or c.drmGetCap(fd, c.DRM_CAP_CURSOR_HEIGHT, &height_cap) != 0 or
        width_cap == 0 or height_cap == 0 or width_cap > c.MAX_SIDE or height_cap > c.MAX_SIDE) return false;
    const cw: u32 = @intCast(width_cap);
    const ch: u32 = @intCast(height_cap);
    const first_cursor = c.direct_input_cursor(input, head, null);
    if (first_cursor.image == null or first_cursor.stamp.position.width <= 0 or first_cursor.stamp.position.height <= 0 or
        first_cursor.stamp.position.width > @as(i64, cw) or first_cursor.stamp.position.height > @as(i64, ch)) return false;
    var pair = pointerPair(head, &first_cursor, cw, ch) orelse return false;
    const hotspot_x = @as(i64, pair.box.x) + motion.width / 2 - pair.cursor.x;
    const hotspot_y = @as(i64, pair.box.y) + motion.height / 2 - pair.cursor.y;
    if (c.drmSetClientCap(fd, c.DRM_CLIENT_CAP_ATOMIC, 1) != 0) return false;
    defer _ = c.drmSetClientCap(fd, c.DRM_CLIENT_CAP_ATOMIC, 0);
    const chosen = select(fd, path, c.DRM_FORMAT_XRGB8888, false) orelse return false;
    const overlay = Plane.init(fd, chosen.overlay) orelse return false;
    const cursor = cursorPlane(fd, path, false) orelse return false;
    var target: Buffer = .{};
    var arrow: Buffer = .{};
    var active = false;
    defer if (!active) {
        arrow.destroy(fd);
        target.destroy(fd);
    };
    if (!target.create(fd, motion.width, motion.height, null, true) or !arrow.create(fd, cw, ch, &first_cursor, false)) {
        std.debug.print("clint-overlay-pointer buffer refused errno={d}\n", .{std.c._errno().*});
        return false;
    }
    const request: Request = c.drmModeAtomicAlloc() orelse return false;
    defer c.drmModeAtomicFree(request);
    if (!overlay.enable(request, path.crtc, target.fb, motion.width, motion.height, pair.box) or
        !cursor.enable(request, path.crtc, arrow.fb, cw, ch, pair.cursor)) return false;
    if (c.drmModeAtomicCommit(fd, request, c.DRM_MODE_ATOMIC_TEST_ONLY, null) != 0) {
        std.debug.print("clint-overlay-pointer combined TEST_ONLY refused errno={d}\n", .{std.c._errno().*});
        return false;
    }
    if (c.drmModeAtomicCommit(fd, request, 0, null) != 0) return false;
    active = true;
    defer if (active and detachPair(fd, overlay, cursor)) {
        active = false;
    };
    if (!unchanged(fd, path, chosen, true, target.fb) or !pairState(fd, overlay, cursor, pair, arrow.fb)) return false;
    std.debug.print("clint-overlay-pointer start overlay={d} cursor={d} hotspot={d},{d} primary_fb={d} duration_ms=8000\n",
        .{ overlay.id, cursor.id, hotspot_x, hotspot_y, chosen.framebuffer });
    const started = nowNs();
    if (started == 0) return false;
    var events: u64 = 0;
    var coalesced: u64 = 0;
    var excluded: u64 = 0;
    var noop: u64 = 0;
    var accepted: u64 = 0;
    var elapsed_sum: u64 = 0;
    var elapsed_max: u64 = 0;
    var commit_sum: u64 = 0;
    var commit_max: u64 = 0;
    while (true) {
        const tick = nowNs();
        if (tick < started) return false;
        if (tick - started >= 8 * std.time.ns_per_s) break;
        var event_ns: u64 = 0;
        var count: u64 = 0;
        if (!c.direct_input_probe_poll(input, 20, &event_ns, &count) or head.server.*.failed != 0 or
            head.server.*.locker != null or head.server.*.capture_suspended) {
            std.debug.print("clint-overlay-pointer input interrupted accepted={d} events={d}\n", .{ accepted, events });
            return false;
        }
        if (count == 0) continue;
        events +|= count;
        coalesced +|= count - 1;
        const image = c.direct_input_cursor(input, head, null);
        if (image.image != first_cursor.image or image.stamp.revision != first_cursor.stamp.revision or
            image.stamp.position.width != first_cursor.stamp.position.width or image.stamp.position.height != first_cursor.stamp.position.height) {
            excluded += 1;
            continue;
        }
        const next = pointerPair(head, &image, cw, ch) orelse {
            excluded += 1;
            continue;
        };
        if (@as(i64, next.box.x) + motion.width / 2 - next.cursor.x != hotspot_x or
            @as(i64, next.box.y) + motion.height / 2 - next.cursor.y != hotspot_y) {
            excluded += 1;
            continue;
        }
        if (std.meta.eql(next, pair)) {
            noop += 1;
            continue;
        }
        const before = nowNs();
        if (event_ns == 0 or before < event_ns) {
            std.debug.print("clint-overlay-pointer invalid event clock event_ns={d} before_ns={d}\n", .{ event_ns, before });
            return false;
        }
        if (!movePair(fd, overlay, cursor, next, 0)) {
            std.debug.print("clint-overlay-pointer paired move refused errno={d}\n", .{std.c._errno().*});
            return false;
        }
        const after = nowNs();
        if (after < before) return false;
        accepted += 1;
        elapsed_sum +|= after - event_ns;
        elapsed_max = @max(elapsed_max, after - event_ns);
        commit_sum +|= after - before;
        commit_max = @max(commit_max, after - before);
        pair = next;
    }
    if (!unchanged(fd, path, chosen, true, target.fb) or !pairState(fd, overlay, cursor, pair, arrow.fb)) {
        std.debug.print("clint-overlay-pointer final readback failed accepted={d}\n", .{accepted});
        return false;
    }
    if (!detachPair(fd, overlay, cursor)) {
        std.debug.print("clint-overlay-pointer detach refused errno={d}\n", .{std.c._errno().*});
        return false;
    }
    active = false;
    if (!unchanged(fd, path, chosen, false, target.fb) or (property(fd, cursor.id, "FB_ID") orelse return false).value != 0 or
        (property(fd, cursor.id, "CRTC_ID") orelse return false).value != 0) return false;
    if (accepted == 0 or events != coalesced + excluded + noop + accepted) {
        std.debug.print("clint-overlay-pointer no valid physical movements or incomplete accounting\n", .{});
        return false;
    }
    std.debug.print("clint-overlay-pointer PASS events={d} coalesced={d} excluded={d} noop={d} accepted={d} primary_unchanged=1 detached=1 event_to_update_mean_us={d} event_to_update_max_us={d} commit_mean_us={d} commit_max_us={d} final_readback_alignment_px=0\n",
        .{ events, coalesced, excluded, noop, accepted, elapsed_sum / accepted / 1000, elapsed_max / 1000, commit_sum / accepted / 1000, commit_max / 1000 });
    return true;
}

// Read-only real-window preflight. Do not move either plane here. The
// compositor continues to present the real window normally, so even a
// rejected TEST_ONLY must not change its normal rendering path.
fn windowBox(box: c.struct_rediwm_snap) window_model.Box {
    return .{ .x = box.x, .y = box.y, .width = box.width, .height = box.height };
}

fn windowVisible(server: *c.struct_server, head: *const c.struct_output_head, window: *c.struct_surface, rect: c.struct_rediwm_snap) bool {
    if (server.draws.size == 0) return false;
    const draws: [*]const c.struct_scene_draw = @ptrCast(@alignCast(server.draws.data.?));
    var found = false;
    for (draws[0 .. server.draws.size / @sizeOf(c.struct_scene_draw)]) |*draw| {
        if (draw.head != head.index) continue;
        const view = draw.view;
        if (view == null or !c.draw_intersects(draw, rect)) continue;
        var owner = view.*.surface;
        if (owner != null and owner.*.root == window) {
            while (owner.*.parent != null) owner = owner.*.parent;
            if (owner == window) {
                found = true;
                continue;
            }
        }
        if (found) return false; // A real overlay would cover this higher draw.
    }
    return found;
}

pub fn windowPreflight(fd: c_int, path: *const Path, head: *const c.struct_output_head, window: *c.struct_surface, gpu: ?*c.struct_kms_gpu, resident: bool) void {
    const server: *c.struct_server = head.server;
    const id = window.map_id;
    const logical = c.window_bounds(window);
    const physical = c.output_pixels(head, logical);
    if (head.mode.scale != c.SCALE_UNIT or path.mode.transform != 0 or path.hdr_white != 0 or window.fullscreen or
        logical.width > c.MAX_SIDE or logical.height > c.MAX_SIDE or
        !window_model.contains(windowBox(head.pixels), windowBox(physical)) or physical.width != logical.width or physical.height != logical.height) {
        std.debug.print("clint-window-overlay SKIP id={d} reason=geometry-or-output size={d}x{d}\n", .{ id, logical.width, logical.height });
        return;
    }
    if (!windowVisible(server, head, window, physical)) {
        std.debug.print("clint-window-overlay SKIP id={d} reason=occluded-or-no-draw\n", .{id});
        return;
    }
    if (c.drmSetClientCap(fd, c.DRM_CLIENT_CAP_ATOMIC, 1) != 0) {
        std.debug.print("clint-window-overlay SKIP id={d} reason=atomic-cap errno={d}\n", .{ id, std.c._errno().* });
        return;
    }
    defer _ = c.drmSetClientCap(fd, c.DRM_CLIENT_CAP_ATOMIC, 0);
    const chosen = select(fd, path, c.DRM_FORMAT_ARGB8888, true) orelse {
        std.debug.print("clint-window-overlay SKIP id={d} reason=no-idle-argb-overlay\n", .{id});
        return;
    };
    const plane = Plane.init(fd, chosen.overlay) orelse return;
    var buffer: Buffer = .{};
    defer buffer.destroy(fd); // TEST_ONLY never installs this FB.
    const started = nowNs();
    var gpu_buffer: ?*c.struct_kms_overlay_buffer = null;
    defer c.kms_overlay_destroy(gpu, gpu_buffer);
    var counts: Alpha = .{};
    var allocation_ns: u64 = 0;
    var ready_ns: u64 = 0;
    var fb: u32 = 0;
    if (resident) {
        gpu_buffer = c.kms_overlay_create(gpu, @intCast(logical.width), @intCast(logical.height));
        if (gpu_buffer == null) {
            std.debug.print("clint-window-overlay SKIP id={d} reason=gpu-overlay-allocation errno={d}\n", .{ id, std.c._errno().* });
            return;
        }
        allocation_ns = nowNs();
        if (!c.kms_overlay_render(gpu, gpu_buffer, window, logical)) {
            std.debug.print("clint-window-overlay SKIP id={d} reason=gpu-window-render\n", .{id});
            return;
        }
        ready_ns = nowNs();
        fb = c.kms_overlay_fb(gpu_buffer);
    } else {
        counts = buffer.createWindow(fd, window, logical) orelse {
            std.debug.print("clint-window-overlay SKIP id={d} reason=window-snapshot errno={d}\n", .{ id, std.c._errno().* });
            return;
        };
        fb = buffer.fb;
    }
    const prepared = nowNs();
    const request: Request = c.drmModeAtomicAlloc() orelse return;
    defer c.drmModeAtomicFree(request);
    const at: motion.Point = .{ .x = @intCast(physical.x - head.pixels.x), .y = @intCast(physical.y - head.pixels.y) };
    if (!plane.enable(request, path.crtc, fb, @intCast(logical.width), @intCast(logical.height), at)) return;
    if (c.drmModeAtomicCommit(fd, request, c.DRM_MODE_ATOMIC_TEST_ONLY, null) != 0) {
        std.debug.print("clint-window-overlay SKIP id={d} overlay={d} reason=test-only-refused errno={d} opaque={d} translucent={d} transparent={d}\n",
            .{ id, plane.id, std.c._errno().*, counts.opaque_pixels, counts.translucent, counts.transparent });
        return;
    }
    if (!unchanged(fd, path, chosen, false, 0)) {
        // Unexpected physical state, never continue as if TEST_ONLY passed.
        std.debug.print("clint-window-overlay FAIL id={d} reason=unexpected-plane-state\n", .{id});
        c.desktop_session_failed(server);
        return;
    }
    if (resident) {
        std.debug.print("clint-window-overlay PASS id={d} overlay={d} primary_fb={d} size={d}x{d} transport=gpu alpha=preserved-unread allocation_us={d} render_ready_us={d} prepare_us={d} test_us={d} primary_unchanged=1 overlay_idle=1\n",
            .{ id, plane.id, chosen.framebuffer, logical.width, logical.height, (allocation_ns -| started) / 1000, (ready_ns -| allocation_ns) / 1000, (prepared -| started) / 1000, (nowNs() -| prepared) / 1000 });
        return;
    }
    std.debug.print("clint-window-overlay PASS id={d} overlay={d} primary_fb={d} size={d}x{d} opaque={d} translucent={d} transparent={d} snapshot_us={d} test_us={d} primary_unchanged=1 overlay_idle=1\n",
        .{ id, plane.id, chosen.framebuffer, logical.width, logical.height, counts.opaque_pixels, counts.translucent, counts.transparent, (prepared -| started) / 1000, (nowNs() -| prepared) / 1000 });
}


// Live handoff qualification. No plane assignment persists beyond a grab.
// Until a flip retires, both primary and auxiliary slots are immutable.
// With proven unchanged content, submit only paired plane coordinates.
// All presentation events use Controller's
// normal page-flip callback and both planes share the same atomic request.
const LiveSlot = struct {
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

const Reject = enum { geometry, occluded, no_content, mode, no_cursor, planes, cursor_bounds, allocation, window_render, cursor_buffer, background, request, test_commit, commit };

fn liveBox(head: *const c.struct_output_head, window: *c.struct_surface, allow_clip: bool, reason: *Reject) ?c.struct_rediwm_snap {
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
        if (view.item.content.opacity == 0 or window_model.intersection(windowBox(view.box), visible) == null) continue;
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
fn paddedEligible(head: *const c.struct_output_head, window: *c.struct_surface, rect: c.struct_rediwm_snap, capacity: window_model.Extent) bool {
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
const ValidationKind = enum { position, resize };
const ValidationReceipt = struct { kind: ValidationKind, plane_changed: bool };
fn queueLiveAtomic(fd: c_int, crtc: u32, request: Request, cookie: *anyopaque, timing: ?*Timing.Trace, kind: Timing.AtomicKind, validation: ?ValidationReceipt) ?u64 {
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
    reasons: [@intFromEnum(Reject.commit) + 1]u64 = @splat(0),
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

    fn init(self: *Live, fd: c_int, path: *const Path) bool {
        if (self.primary != null) return true;
        if (c.drmSetClientCap(fd, c.DRM_CLIENT_CAP_ATOMIC, 1) != 0) return false;
        defer if (self.primary == null) { _ = c.drmSetClientCap(fd, c.DRM_CLIENT_CAP_ATOMIC, 0); };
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

    fn refuse(self: *Live, reason: Reject) bool {
        self.reasons[@intFromEnum(reason)] += 1;
        return false;
    }

    fn refuseCapacity(self: *Live, cropped: bool, reason: Reject) bool {
        if (cropped) {
            self.resize_capacity_disabled = true;
            self.resize_capacity_refusals += 1;
        }
        return self.refuse(reason);
    }

    fn refusePadded(self: *Live, padded: bool, reason: Reject) bool {
        if (padded) {
            self.resize_padded_disabled = true;
            self.resize_padded_refusals += 1;
        }
        return self.refuse(reason);
    }

    fn refuseResize(self: *Live, padded: bool, cropped: bool, reason: Reject) bool {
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
        const values = [_]u64{ c.kms_overlay_fb(visible.window), 0, 0, @as(u64, extent.width) << 16, @as(u64, extent.height) << 16,
            extent.width, extent.height, window_model.signedCoordinate(self.plane_x), window_model.signedCoordinate(self.plane_y) };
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
        _ = window_model.cursorPlacement(.{ .x = 0, .y = 0, .width = head.pixels.width, .height = head.pixels.height },
            windowBox(box), self.cw, self.ch, allow_edge) orelse return false;
        const visible = &self.slots[self.window_slots.front];
        if (visible.window == null or visible.padded or visible.arrow.fb == 0 or visible.stamp.revision != arrow.stamp.revision or
            visible.stamp.position.width != box.width or visible.stamp.position.height != box.height) return false;
        if (rect.x == self.last_rect.x and rect.y == self.last_rect.y and box.x == self.last_cursor.x and box.y == self.last_cursor.y) return false;
        var current: reuse.Snapshot = .{};
        current.take(head, window, rect);
        return history.matches(&current);
    }

    pub fn promote(self: *Live, fd: c_int, path: *const Path, head: *const c.struct_output_head, gpu: ?*c.struct_kms_gpu, front: u1, allow_reuse: bool, allow_edge: bool, allow_window_clip: bool, resizing: bool, allow_background: bool, allow_window: bool, validation: bool, commit_only: bool, allow_capacity: bool, allow_padded: bool, allow_damage: bool, prove_damage: bool, window: *c.struct_surface, arrow: *const c.struct_direct_cursor, cookie: *anyopaque, timing: ?*Timing.Trace) bool {
        var reason: Reject = undefined;
        const rect = liveBox(head, window, allow_window_clip, &reason) orelse return self.refuse(reason);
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
        const placement = window_model.cursorPlacement(.{ .x = 0, .y = 0, .width = head.pixels.width, .height = head.pixels.height },
            windowBox(box), self.cw, self.ch, allow_edge) orelse return self.refuse(.cursor_bounds);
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
        const primary_slot = 1 - front;
        if (allow_damage and self.background_slots == null) {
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
        var keep_background = false;
        var keep_window = false;
        var background_changed = false;
        if (allow_reuse or allow_background or allow_window or allow_damage) {
            current.take(head, window, rect);
            if (self.history == null) {
                self.history = std.heap.c_allocator.create(reuse.Snapshot) catch null;
                if (self.history) |history| history.* = .{};
            }
            if (self.history) |history| {
                if (!self.active) history.valid = false;
                keep_background = allow_background and self.active and self.primary_fb != 0 and history.backgroundMatches(&current);
                const visible = &self.slots[self.window_slots.front];
                const cursor_matches = visible.arrow.fb != 0 and visible.stamp.revision == arrow.stamp.revision and
                    visible.stamp.position.width == box.width and visible.stamp.position.height == box.height;
                // If the background is retained, the ordinary redraw still
                // needs a fresh window writer unless position-only reuse wins.
                background_changed = !resizing and self.active and visible.window != null and !visible.padded and cursor_matches and
                    history.windowMatches(&current) and !history.backgroundMatches(&current);
                keep_window = allow_window and background_changed;
                if (allow_reuse and self.active and history.matches(&current) and visible.window != null and !visible.padded and
                    cursor_matches and
                    (rect.x != self.last_rect.x or rect.y != self.last_rect.y or box.x != self.last_cursor.x or box.y != self.last_cursor.y)) {
                    const request: Request = c.drmModeAtomicAlloc();
                    if (request != null) {
                        defer c.drmModeAtomicFree(request);
                        const properties = self.overlay.?.positionSigned(request, @intCast(@as(i64, rect.x) - head.box.x), @intCast(@as(i64, rect.y) - head.box.y)) and
                            self.cursor.?.positionSigned(request, box.x, box.y);
                        const queued = if (properties) queueLiveAtomic(fd, path.crtc, request, cookie, timing, .position, if (validation) .{ .kind = .position, .plane_changed = false } else null) else null;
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
        const slot = if (keep_window) self.window_slots.front else self.window_slots.writable(self.active, front);
        const target = &self.slots[slot];
        const w: u32 = @intCast(rect.width);
        const h: u32 = @intCast(rect.height);
        const needed: window_model.Extent = .{ .width = w, .height = h };
        const previous = if (target.window != null) target.capacity else window_model.Extent{};
        const previous_actual: window_model.Extent = .{ .width = target.width, .height = target.height };
        const visible_extent = self.slots[self.window_slots.front].plane_extent;
        var padded = resizing and allow_capacity and allow_padded and !self.resize_capacity_disabled and !self.resize_padded_disabled;
        var capacity = window_model.bufferExtent(previous, needed, c.MAX_SIDE,
            resizing and allow_capacity and !self.resize_capacity_disabled, self.active) orelse return self.refuse(.allocation);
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
        const plane_extent = if (keep_window) target.plane_extent else if (padded) capacity else needed;
        const plane_x: i32 = @intCast(@as(i64, rect.x) - head.box.x);
        const plane_y: i32 = @intCast(@as(i64, rect.y) - head.box.y);
        const plane_changed = !std.meta.eql(plane_extent, visible_extent);
        if (!keep_window) {
            const wrong_modifier = self.overlay_modifier_experiment and target.window != null and !c.kms_overlay_modifier_matches(gpu, target.window);
            if (target.window == null or wrong_modifier or !std.meta.eql(target.capacity, capacity)) {
                const started = if (resizing) nowNs() else 0;
                c.kms_overlay_destroy(gpu, target.window);
                target.window = if (self.overlay_modifier_experiment)
                    c.kms_overlay_create_live(gpu, capacity.width, capacity.height, self.overlay.?.id)
                else c.kms_overlay_create(gpu, capacity.width, capacity.height);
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
            target.plane_extent = plane_extent;
            target.padded = padded;
            if (!padded) {
                target.padded_proven = false;
                target.padded_shrink_proven = false;
                target.padded_plane_verified = false;
            }
            if (cropped or padded) self.resize_capacity_retire = true;
            if (resizing) self.resize_capacity_peak_pixels = @max(self.resize_capacity_peak_pixels,
                self.slots[0].capacity.area() + self.slots[1].capacity.area());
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
                const proof = if (sample_proof) c.kms_overlay_validate_modifier(gpu, target.window, window, rect, slot)
                    else c.kms_overlay_validate_crop(gpu, target.window, window, rect);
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
                target.stamp.position.width != box.width or target.stamp.position.height != box.height) {
                target.arrow.destroy(fd);
                target.arrow = .{};
                if (!target.arrow.create(fd, self.cw, self.ch, arrow, false)) {
                    target.arrow.destroy(fd);
                    target.arrow = .{};
                    return self.refusePadded(padded, .cursor_buffer);
                }
                target.stamp = arrow.stamp;
            }
        }
        const background_start = if (resizing and !keep_background) nowNs() else 0;
        const whole: c.struct_rediwm_snap = .{ .width = head.pixels.width, .height = head.pixels.height };
        var area = whole;
        if (!keep_background and allow_damage) {
            if (self.background_slots) |slots| area = slots[primary_slot].backgroundDamage(&current, whole);
            // No new pixels: use the existing full writer path rather than
            // queue a target with no fresh writer/fence evidence.
            if (area.width == 0 or area.height == 0) area = whole;
        }
        const partial = !std.meta.eql(area, whole);
        const proof = partial and prove_damage and self.damage_proved[primary_slot] < 8 and
            self.damage_partial_slots[primary_slot] % 16 == 0;
        const fb = if (keep_background) self.primary_fb else if (allow_damage)
            c.kms_overlay_background_area(gpu, primary_slot, window, area, proof)
        else c.kms_overlay_background(gpu, primary_slot, window);
        if (!keep_background and allow_damage and fb == 0) {
            self.damage_failed += 1;
            if (proof) head.server.*.failed = 1;
        }
        if (resizing and !keep_background) self.resize_background_ns += nowNs() -| background_start;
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
        if (reuse.testRequired(self.active, resizing, size_changed, commit_only)) {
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
        const queued = queueLiveAtomic(fd, path.crtc, request, cookie, timing, .rendered, if (validation and resizing and self.active and size_changed) .{ .kind = .resize, .plane_changed = plane_changed } else null);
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
        if (!keep_background and allow_damage) {
            if (self.background_slots) |slots| slots[primary_slot] = current;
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
        if (!keep_window) self.window_slots.queue(slot);
        self.window_held_pending = keep_window;
        self.background_held_pending = keep_background;
        if (resizing) {
            if (keep_background) self.background_reused += 1 else self.background_repainted += 1;
        } else {
            if (keep_background) self.move_background_reused += 1 else self.move_background_repainted += 1;
            if (background_changed) self.move_window_background_changed += 1;
            if (keep_window) self.move_window_reused += 1 else self.move_window_repainted += 1;
        }
        self.last_rect = rect;
        self.plane_x = plane_x;
        self.plane_y = plane_y;
        self.last_cursor = box;
        if (self.history) |history| history.* = current;
        self.primary_fb = fb;
        self.check_reuse = true;
        self.repainted += 1;
        self.frames += 1;
        accepted = true;
        return true;
    }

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
        std.debug.print("clint-live-overlay rejections geometry={d} occluded={d} no_content={d} mode={d} no_cursor={d} planes={d} cursor_bounds={d} allocation={d} window_render={d} cursor_buffer={d} background={d} request={d} test_commit={d} commit={d}\n", .{ r[@intFromEnum(Reject.geometry)], r[@intFromEnum(Reject.occluded)], r[@intFromEnum(Reject.no_content)], r[@intFromEnum(Reject.mode)], r[@intFromEnum(Reject.no_cursor)], r[@intFromEnum(Reject.planes)], r[@intFromEnum(Reject.cursor_bounds)], r[@intFromEnum(Reject.allocation)], r[@intFromEnum(Reject.window_render)], r[@intFromEnum(Reject.cursor_buffer)], r[@intFromEnum(Reject.background)], r[@intFromEnum(Reject.request)], r[@intFromEnum(Reject.test_commit)], r[@intFromEnum(Reject.commit)] });
        std.debug.print("clint-live-overlay move-background repainted={d} reused={d} completed={d} readbacks={d} readback_failed={d}\n", .{
            self.move_background_repainted, self.move_background_reused, self.move_background_completed, self.move_background_readbacks, self.move_background_readback_failed,
        });
        std.debug.print("clint-live-overlay move-window repainted={d} reused={d} completed={d} readbacks={d} readback_failed={d} background_changed={d}\n", .{
            self.move_window_repainted, self.move_window_reused, self.move_window_completed, self.move_window_readbacks, self.move_window_readback_failed, self.move_window_background_changed,
        });
        if (self.overlay_modifier_experiment) std.debug.print("clint-overlay-modifier presented modifier={x} mixed={d} slot0={d} slot1={d} readback0={d} readback1={d} failed={d}\n", .{
            self.overlay_modifier_actual orelse c.NATIVE_MOD_INVALID, @intFromBool(self.overlay_modifier_mixed),
            self.overlay_modifier_presented[0], self.overlay_modifier_presented[1], self.overlay_modifier_readbacks[0], self.overlay_modifier_readbacks[1], self.overlay_modifier_failed,
        });
        std.debug.print("clint-live-overlay resize-capacity cropped={d} readbacks={d} refusals={d} disabled={d} peak_pixels={d} proofs={d} shrink_proofs={d} proof_us={d}\n", .{ self.resize_capacity_cropped, self.resize_capacity_readbacks, self.resize_capacity_refusals, @intFromBool(self.resize_capacity_disabled), self.resize_capacity_peak_pixels, self.resize_capacity_proofs, self.resize_capacity_shrink_proofs, self.resize_capacity_proof_ns / 1000 });
        std.debug.print("clint-live-overlay resize-padded completed={d} readbacks={d} refusals={d} disabled={d} blend={d} allocations={d} alloc_proofs={d} shrink_proofs={d} slots={d} shrink_slots={d} plane_proofs={d} readback_slots={d} proof_us={d} plane_changed={d} plane_same={d}\n", .{
            self.resize_padded_completed, self.resize_padded_readbacks, self.resize_padded_refusals, @intFromBool(self.resize_padded_disabled), @intFromBool(self.resize_padded_blend),
            self.resize_padded_allocations, self.resize_padded_alloc_proofs, self.resize_padded_shrink_proofs, self.resize_padded_slots, self.resize_padded_shrink_slots, self.resize_padded_plane_proofs, self.resize_padded_readback_slots, self.resize_padded_proof_ns / 1000, self.resize_plane_changes, self.resize_plane_same,
        });
        std.debug.print("clint-live-overlay resize-cost allocations={d} alloc_total_us={d} window_render_total_us={d} background_repainted={d} background_reused={d} background_completed={d} background_total_us={d} background_readbacks={d} background_readback_failed={d} test_calls={d} test_total_us={d} commit_total_us={d}\n", .{ self.resize_allocations, self.resize_alloc_ns / 1000, self.resize_render_ns / 1000, self.background_repainted, self.background_reused, self.background_completed, self.resize_background_ns / 1000, self.background_readbacks, self.background_readback_failed, self.resize_test_calls, self.resize_test_ns / 1000, self.resize_commit_ns / 1000 });
        std.debug.print("clint-live-overlay resize attempts={d} deferred={d} rejected={d} accepted={d} completed={d} size_changes={d} current={d} waiting={d} max_gap_px={d} readbacks={d} readback_failed={d}\n", .{ self.resize_attempts, self.resize_deferred, self.resize_rejected, self.resize_accepted, self.resize_completed, self.resize_size_changes, self.resize_current, self.resize_waiting, self.resize_max_gap_px, self.resize_readbacks, self.resize_readback_failed });
        std.debug.print("clint-live-overlay summary entered={d} frames={d} exited={d} rejected={d} completed={d} restored={d} repainted={d} reused={d} reused_completed={d} reuse_rejected={d} readbacks={d} readback_failed={d} edge_attempted={d} edge_accepted={d} edge_completed={d} edge_rejected={d} window_clip_attempted={d} window_clip_accepted={d} window_clip_completed={d} window_clip_rejected={d}\n", .{ self.entered, self.frames, self.exited, self.rejected, self.completed, self.restored, self.repainted, self.reused, self.reused_completed, self.reuse_rejected, self.readbacks, self.readback_failed, self.edge_attempted, self.edge_accepted, self.edge_completed, self.edge_rejected, self.clipped_window_attempted, self.clipped_window_accepted, self.clipped_window_completed, self.clipped_window_rejected });
    }
};
