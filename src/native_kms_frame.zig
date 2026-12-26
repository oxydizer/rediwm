//! A page flip that takes something along: the color table, or the switch to
//! a variable refresh rate. One atomic commit, so there is nothing to wait for.
const std = @import("std");
const c = @import("native_scene");
const Gamma = @import("native_kms_gamma.zig");
const Vrr = @import("native_kms_vrr.zig");
const Path = c.struct_kms_path;

/// The plane that a frame is shown on. Null: a driver without atomic commits.
pub const Route = struct {
    plane: u32,
    fb: u32,

    /// After the first modeset, when the primary plane has its controller.
    pub fn init(fd: c_int, path: *const Path) ?Route {
        if (c.drmSetClientCap(fd, c.DRM_CLIENT_CAP_ATOMIC, 1) != 0) return null;
        const plane = primaryPlane(fd, path.crtc) orelse return null;
        const fb = property(fd, plane, c.DRM_MODE_OBJECT_PLANE, "FB_ID") orelse return null;
        return .{ .plane = plane, .fb = fb.id };
    }
};

/// False: the ordinary flip has to do it, because there is nothing to take
/// along or the driver does not want it.
pub fn flip(fd: c_int, path: *const Path, route: ?Route, fb: u32, gamma: *Gamma, vrr: *Vrr, cookie: *anyopaque) bool {
    const to = route orelse return false;
    if (gamma.next == null and vrr.next == null) return false;
    // The modifier and overlay probes switch this off when they are done.
    _ = c.drmSetClientCap(fd, c.DRM_CLIENT_CAP_ATOMIC, 1);
    const flags = c.DRM_MODE_ATOMIC_NONBLOCK | c.DRM_MODE_PAGE_FLIP_EVENT;
    // Many drivers switch the rate only with a new mode. Asked alone, so that
    // the answer is about the rate and not about the colors.
    if (vrr.next != null and commit(fd, path, to, fb, null, vrr, c.DRM_MODE_ATOMIC_TEST_ONLY, null) != 0) vrr.rejected();
    if (gamma.next == null and vrr.next == null) return false;
    const result = commit(fd, path, to, fb, gamma, vrr, flags, cookie);
    if (result != 0) {
        gamma.rejected(fd, path, result);
        return false;
    }
    gamma.accepted(fd);
    vrr.accepted();
    return true;
}

fn commit(fd: c_int, path: *const Path, to: Route, fb: u32, gamma: ?*const Gamma, vrr: *const Vrr, flags: u32, cookie: ?*anyopaque) c_int {
    const request: ?*c.drmModeAtomicReq = c.drmModeAtomicAlloc() orelse return -1;
    defer c.drmModeAtomicFree(request);
    if (c.drmModeAtomicAddProperty(request, to.plane, to.fb, fb) < 0) return -1;
    if (gamma) |colors| if (colors.next) |next| {
        if (c.drmModeAtomicAddProperty(request, path.crtc, colors.atomic.?.lut, next.blob) < 0) return -1;
    };
    if (vrr.next) |on| if (c.drmModeAtomicAddProperty(request, path.crtc, vrr.property.?, @intFromBool(on)) < 0) return -1;
    return c.drmModeAtomicCommit(fd, request, flags, cookie);
}

pub const Property = struct { id: u32, value: u64 };

pub fn property(fd: c_int, object: u32, kind: u32, name: [*:0]const u8) ?Property {
    const props: *c.drmModeObjectProperties = c.drmModeObjectGetProperties(fd, object, kind) orelse return null;
    defer c.drmModeFreeObjectProperties(props);
    for (0..props.count_props) |i| {
        const entry: *c.drmModePropertyRes = c.drmModeGetProperty(fd, props.props[i]) orelse continue;
        defer c.drmModeFreeProperty(entry);
        if (c.strcmp(&entry.name, name) == 0) return .{ .id = entry.prop_id, .value = props.prop_values[i] };
    }
    return null;
}

fn primaryPlane(fd: c_int, crtc: u32) ?u32 {
    const planes: *c.drmModePlaneRes = c.drmModeGetPlaneResources(fd) orelse return null;
    defer c.drmModeFreePlaneResources(planes);
    for (0..planes.count_planes) |i| {
        const plane: *c.drmModePlane = c.drmModeGetPlane(fd, planes.planes[i]) orelse continue;
        defer c.drmModeFreePlane(plane);
        if (plane.crtc_id != crtc) continue;
        const kind = property(fd, plane.plane_id, c.DRM_MODE_OBJECT_PLANE, "type") orelse continue;
        if (kind.value == c.DRM_PLANE_TYPE_PRIMARY) return plane.plane_id;
    }
    return null;
}
