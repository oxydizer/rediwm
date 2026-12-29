// The first atomic transaction tests the actual 10-bit framebuffer,
// mode, routing and connector metadata together. Restore the previous
// connector settings before releasing the seat or falling back to SDR.
const std = @import("std");
const c = @import("native_scene");
const alloc = std.heap.c_allocator;
const Path = c.struct_kms_path;
const Limits = c.struct_hdr_limits;
const Request = ?*c.drmModeAtomicReq;
const on_connector: u32 = c.DRM_MODE_OBJECT_CONNECTOR;
const on_crtc: u32 = c.DRM_MODE_OBJECT_CRTC;
const on_plane: u32 = c.DRM_MODE_OBJECT_PLANE;

extern fn native_hdr_limits(data: [*]const u8, length: usize, limits: *Limits) bool;

const Property = struct {
    id: u32,
    current: u64,
    choice: u64 = 0,
};

fn property(fd: c_int, object: u32, kind: u32, name: [*:0]const u8, choice: ?[*:0]const u8) ?Property {
    const props: *c.drmModeObjectProperties = c.drmModeObjectGetProperties(fd, object, kind) orelse return null;
    defer c.drmModeFreeObjectProperties(props);
    for (0..props.count_props) |i| {
        const entry: *c.drmModePropertyRes = c.drmModeGetProperty(fd, props.props[i]) orelse continue;
        defer c.drmModeFreeProperty(entry);
        if (c.strcmp(&entry.name, name) != 0) continue;
        const found: Property = .{ .id = entry.prop_id, .current = props.prop_values[i] };
        const wanted = choice orelse return found;
        for (0..@intCast(@max(0, entry.count_enums))) |j| {
            const item = &entry.enums[j];
            if (c.strcmp(&item.name, wanted) == 0) return .{ .id = found.id, .current = found.current, .choice = item.value };
        }
    }
    return null;
}

fn primaryPlane(fd: c_int, path: *const Path) ?u32 {
    const planes: *c.drmModePlaneRes = c.drmModeGetPlaneResources(fd) orelse return null;
    defer c.drmModeFreePlaneResources(planes);
    const crtc = @as(u32, 1) << @intCast(path.crtc_index);
    for (0..planes.count_planes) |i| {
        const plane: *c.drmModePlane = c.drmModeGetPlane(fd, planes.planes[i]) orelse continue;
        defer c.drmModeFreePlane(plane);
        if (plane.crtc_id != 0 or plane.possible_crtcs & crtc == 0) continue;
        const kind = property(fd, plane.plane_id, on_plane, "type", null) orelse continue;
        if (kind.current != c.DRM_PLANE_TYPE_PRIMARY) continue;
        for (0..plane.count_formats) |j| if (plane.formats[j] == c.DRM_FORMAT_XRGB2101010) return plane.plane_id;
    }
    return null;
}

const Hdr = struct {
    fd: c_int,
    path: Path,
    plane: u32,
    fb_property: u32,
    bt2020: u64,
    old_color: u64,
    old_bpc: u64,
    metadata: u32 = 0,
    mode: u32 = 0,
    active: bool = false,

    fn destroy(self: *Hdr) void {
        if (self.metadata != 0) _ = c.drmModeDestroyPropertyBlob(self.fd, self.metadata);
        if (self.mode != 0) _ = c.drmModeDestroyPropertyBlob(self.fd, self.mode);
        alloc.destroy(self);
    }

    fn add(self: *Hdr, request: Request, object: u32, kind: u32, name: [*:0]const u8, value: u64) bool {
        const key = property(self.fd, object, kind, name, null) orelse return false;
        return c.drmModeAtomicAddProperty(request, object, key.id, value) >= 0;
    }

    fn configure(self: *Hdr, request: Request, pq: bool, enabled: bool) bool {
        const path = &self.path;
        const route: u64 = if (enabled) path.crtc else 0;
        const connector = [_]struct { [*:0]const u8, u64 }{
            .{ "CRTC_ID", route },
            .{ "HDR_OUTPUT_METADATA", if (pq) self.metadata else 0 },
            .{ "Colorspace", if (pq) self.bt2020 else self.old_color },
            .{ "max bpc", if (pq) 10 else self.old_bpc },
        };
        for (connector) |entry| if (!self.add(request, path.connector, on_connector, entry[0], entry[1])) return false;
        if (!self.add(request, path.crtc, on_crtc, "MODE_ID", if (enabled) self.mode else 0) or
            !self.add(request, path.crtc, on_crtc, "ACTIVE", @intFromBool(enabled)) or
            !self.add(request, self.plane, on_plane, "CRTC_ID", route)) return false;
        if (!enabled) return true;
        // A table of Night Light, or of a session before us, is for SDR.
        if (property(self.fd, path.crtc, on_crtc, "GAMMA_LUT", null)) |lut| {
            if (c.drmModeAtomicAddProperty(request, path.crtc, lut.id, 0) < 0) return false;
        }
        const width: u64 = @intCast(path.mode.width);
        const height: u64 = @intCast(path.mode.height);
        const plane = [_]struct { [*:0]const u8, u64 }{
            .{ "SRC_X", 0 },  .{ "SRC_Y", 0 },  .{ "SRC_W", width << 16 }, .{ "SRC_H", height << 16 },
            .{ "CRTC_X", 0 }, .{ "CRTC_Y", 0 }, .{ "CRTC_W", width },      .{ "CRTC_H", height },
        };
        for (plane) |entry| if (!self.add(request, self.plane, on_plane, entry[0], entry[1])) return false;
        return true;
    }

    fn commit(self: *Hdr, fb: u32, pq: bool, cookie: ?*anyopaque) bool {
        const request: Request = c.drmModeAtomicAlloc() orelse return false;
        defer c.drmModeAtomicFree(request);
        if (c.drmModeAtomicAddProperty(request, self.plane, self.fb_property, fb) < 0) return false;
        var flags: u32 = 0;
        if (pq != self.active) {
            flags = c.DRM_MODE_ATOMIC_ALLOW_MODESET;
            if (!self.configure(request, pq, fb != 0) or
                c.drmModeAtomicCommit(self.fd, request, flags | c.DRM_MODE_ATOMIC_TEST_ONLY, null) != 0) return false;
        }
        if (cookie != null) flags |= c.DRM_MODE_ATOMIC_NONBLOCK | c.DRM_MODE_PAGE_FLIP_EVENT;
        if (c.drmModeAtomicCommit(self.fd, request, flags, cookie) != 0) return false;
        self.active = pq;
        return true;
    }

    // CTA type 1 uses 1/50000 chromaticities, whole nits for maximum
    // luminance and 1/10000 nit for minimum luminance.
    fn createBlobs(self: *Hdr, limits: *const Limits) bool {
        var metadata = std.mem.zeroes(c.struct_hdr_output_metadata);
        const st2084 = 2;
        const info = &metadata.unnamed_0.hdmi_metadata_type1;
        info.eotf = st2084;
        for (&info.display_primaries, [_][2]u16{ .{ 35400, 14600 }, .{ 8500, 39850 }, .{ 6550, 2300 } }) |*to, xy| to.* = .{ .x = xy[0], .y = xy[1] };
        info.white_point = .{ .x = 15635, .y = 16450 };
        info.max_display_mastering_luminance = limits.peak;
        info.min_display_mastering_luminance = limits.minimum;
        info.max_fall = limits.average;
        return c.drmModeCreatePropertyBlob(self.fd, &metadata, @sizeOf(@TypeOf(metadata)), &self.metadata) == 0 and
            c.drmModeCreatePropertyBlob(self.fd, &self.path.timing, @sizeOf(@TypeOf(self.path.timing)), &self.mode) == 0;
    }
};

fn supported(fd: c_int, path: *const Path, limits: *Limits) bool {
    if (path.hdr_white == 0 or path.mode.transform != 0 or c.drmSetClientCap(fd, c.DRM_CLIENT_CAP_ATOMIC, 1) != 0) return false;
    const previous = property(fd, path.connector, on_connector, "HDR_OUTPUT_METADATA", null) orelse return false;
    if (previous.current != 0) return false;
    limits.white = path.hdr_white;
    return displayLimits(fd, path.connector, limits);
}

fn displayLimits(fd: c_int, connector: u32, limits: *Limits) bool {
    const edid = property(fd, connector, on_connector, "EDID", null) orelse return false;
    if (edid.current == 0) return false;
    const blob: *c.drmModePropertyBlobRes = c.drmModeGetPropertyBlob(fd, @truncate(edid.current)) orelse return false;
    defer c.drmModeFreePropertyBlob(blob);
    return native_hdr_limits(@ptrCast(blob.data), blob.length, limits);
}

/// What Settings offers: the display takes HDR10 and the driver can send it.
/// Turning it on still asks the hardware (`kms_hdr_create`).
export fn kms_hdr_offered(fd: c_int, connector: u32) bool {
    if (property(fd, connector, on_connector, "HDR_OUTPUT_METADATA", null) == null) return false;
    var limits: Limits = .{ .white = 203 }; // sdr_white's default
    return displayLimits(fd, connector, &limits);
}

export fn kms_hdr_create(fd: c_int, path: *const Path, limits: *Limits) ?*c.struct_kms_hdr {
    if (!supported(fd, path, limits)) return null;
    const plane = primaryPlane(fd, path) orelse return null;
    const fb = property(fd, plane, on_plane, "FB_ID", null) orelse return null;
    const color = property(fd, path.connector, on_connector, "Colorspace", "BT2020_RGB") orelse return null;
    const bpc = property(fd, path.connector, on_connector, "max bpc", null) orelse return null;
    const hdr = alloc.create(Hdr) catch return null;
    hdr.* = .{ .fd = fd, .path = path.*, .plane = plane, .fb_property = fb.id, .bt2020 = color.choice, .old_color = color.current, .old_bpc = bpc.current };
    if (hdr.createBlobs(limits)) return @ptrCast(hdr);
    hdr.destroy();
    return null;
}

fn from(handle: *c.struct_kms_hdr) *Hdr {
    return @ptrCast(@alignCast(handle));
}

export fn kms_hdr_submit(handle: *c.struct_kms_hdr, fb: u32, page_flip: ?*anyopaque) bool {
    return from(handle).commit(fb, true, page_flip);
}

export fn kms_hdr_restore(handle: *c.struct_kms_hdr, sdr_fb: u32, page_flip: ?*anyopaque) bool {
    const hdr = from(handle);
    return !hdr.active or hdr.commit(sdr_fb, false, page_flip);
}

export fn kms_hdr_destroy(handle: ?*c.struct_kms_hdr) void {
    if (handle) |hdr| from(hdr).destroy();
}
