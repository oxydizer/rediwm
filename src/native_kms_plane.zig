//! DRM plane selection, buffers and atomic properties shared by probes and live promotion.

const std = @import("std");
const c = @import("native_scene");
const motion = @import("native_overlay_motion.zig");
const window_model = @import("native_overlay_window.zig");
const Path = c.struct_kms_path;
pub const Request = ?*c.drmModeAtomicReq;

pub const Property = struct { id: u32, value: u64 };

pub fn property(fd: c_int, plane: u32, name: [*:0]const u8) ?Property {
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
pub fn premultipliedPlane(fd: c_int, plane: u32) bool {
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

pub const Chosen = struct { overlay: u32, primary: u32, framebuffer: u32 };

pub fn select(fd: c_int, path: *const Path, format: u32, allow_cursor: bool) ?Chosen {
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

pub const Alpha = struct { opaque_pixels: u64 = 0, translucent: u64 = 0, transparent: u64 = 0 };

pub const Buffer = struct {
    handle: u32 = 0,
    fb: u32 = 0,
    pitch: u32 = 0,
    size: u64 = 0,

    pub fn create(self: *Buffer, fd: c_int, w: u32, h: u32, cursor: ?*const c.struct_direct_cursor, target: bool) bool {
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

    pub fn createWindow(self: *Buffer, fd: c_int, window: *c.struct_surface, box: c.struct_rediwm_snap) ?Alpha {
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

    pub fn destroy(self: *Buffer, fd: c_int) void {
        if (self.fb != 0) _ = c.drmModeRmFB(fd, self.fb);
        if (self.handle != 0) _ = c.drmModeDestroyDumbBuffer(fd, self.handle);
    }
};

pub const Plane = struct {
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

    pub fn init(fd: c_int, id: u32) ?Plane {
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

    pub fn add(self: Plane, request: Request, key: u32, value: u64) bool {
        return c.drmModeAtomicAddProperty(request, self.id, key, value) >= 0;
    }

    pub fn position(self: Plane, request: Request, at: motion.Point) bool {
        return self.add(request, self.x, at.x) and self.add(request, self.y, at.y);
    }

    pub fn positionSigned(self: Plane, request: Request, x: i32, y: i32) bool {
        return self.add(request, self.x, window_model.signedCoordinate(x)) and self.add(request, self.y, window_model.signedCoordinate(y));
    }

    fn attach(self: Plane, request: Request, crtc_id: u32, fb_id: u32, w: u32, h: u32) bool {
        return self.add(request, self.fb, fb_id) and self.add(request, self.crtc, crtc_id) and
            self.add(request, self.src_x, 0) and self.add(request, self.src_y, 0) and
            self.add(request, self.src_w, @as(u64, w) << 16) and self.add(request, self.src_h, @as(u64, h) << 16) and
            self.add(request, self.w, w) and self.add(request, self.h, h);
    }

    pub fn enable(self: Plane, request: Request, crtc_id: u32, fb_id: u32, w: u32, h: u32, at: motion.Point) bool {
        return self.attach(request, crtc_id, fb_id, w, h) and self.position(request, at);
    }

    pub fn enableSigned(self: Plane, request: Request, crtc_id: u32, fb_id: u32, w: u32, h: u32, x: i32, y: i32) bool {
        return self.attach(request, crtc_id, fb_id, w, h) and self.positionSigned(request, x, y);
    }

    pub fn detach(self: Plane, fd: c_int) bool {
        const request: Request = c.drmModeAtomicAlloc() orelse return false;
        defer c.drmModeAtomicFree(request);
        return self.add(request, self.fb, 0) and self.add(request, self.crtc, 0) and c.drmModeAtomicCommit(fd, request, 0, null) == 0;
    }
};

pub fn cursorPlane(fd: c_int, path: *const Path, allow_active: bool) ?Plane {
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

pub fn windowBox(box: c.struct_rediwm_snap) window_model.Box {
    return .{ .x = box.x, .y = box.y, .width = box.width, .height = box.height };
}

pub fn detachPair(fd: c_int, overlay: Plane, cursor: Plane) bool {
    const request: Request = c.drmModeAtomicAlloc() orelse return false;
    defer c.drmModeAtomicFree(request);
    return overlay.add(request, overlay.fb, 0) and overlay.add(request, overlay.crtc, 0) and
        cursor.add(request, cursor.fb, 0) and cursor.add(request, cursor.crtc, 0) and
        c.drmModeAtomicCommit(fd, request, 0, null) == 0;
}
