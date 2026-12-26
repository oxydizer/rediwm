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

pub const busy = Vrr.busy_error;
pub const busy_limit = Vrr.busy_limit;

/// False: the ordinary flip has to do it, because there is nothing to take
/// along or the driver does not want it. One thing at a time, so that a
/// refusal is about that one.
pub fn flip(fd: c_int, path: *const Path, route: ?Route, fb: u32, gamma: *Gamma, vrr: *Vrr, was_busy: *bool, cookie: *anyopaque) bool {
    was_busy.* = false;
    const to = route orelse return false;
    var change: Change = .{ .frame = .{ .route = to, .fb = fb } };
    if (gamma.next) |next| {
        change.table = .{ .id = gamma.atomic.?.lut, .blob = next.blob };
    } else if (vrr.next) |on| {
        change.rate = .{ .id = vrr.property.?, .on = on };
        // Many drivers switch the rate only with a new mode, and say so here.
        const answer = commit(fd, path, change, c.DRM_MODE_ATOMIC_TEST_ONLY, null);
        if (answer != 0) {
            vrr.rejected(answer, true);
            return false;
        }
    } else return false;
    const result = commit(fd, path, change, c.DRM_MODE_ATOMIC_NONBLOCK | c.DRM_MODE_PAGE_FLIP_EVENT, cookie);
    was_busy.* = result == busy;
    if (change.table != null) {
        if (result == 0) gamma.accepted(fd) else gamma.rejected(fd, path, result);
    } else if (result == 0) vrr.accepted() else vrr.rejected(result, false);
    return result == 0;
}

/// The controller was busy for the change and then for the ordinary flip too.
/// Waits for it, two refreshes at most, since nothing would tell when it is
/// done; losing the frame would end the session.
pub fn flipWaiting(fd: c_int, path: *const Path, route: ?Route, fb: u32, was_busy: bool, cookie: *anyopaque) bool {
    if (!was_busy) return false;
    return commit(fd, path, .{ .frame = .{ .route = route orelse return false, .fb = fb } }, c.DRM_MODE_PAGE_FLIP_EVENT, cookie) == 0;
}

pub const Change = struct {
    frame: ?struct { route: Route, fb: u32 } = null,
    table: ?struct { id: u32, blob: u32 } = null,
    rate: ?struct { id: u32, on: bool } = null,
};

/// Zero, or a negative errno.
pub fn commit(fd: c_int, path: *const Path, change: Change, flags: u32, cookie: ?*anyopaque) c_int {
    const no_memory = -@as(c_int, @backingInt(std.posix.E.NOMEM));
    const request: ?*c.drmModeAtomicReq = c.drmModeAtomicAlloc() orelse return no_memory;
    defer c.drmModeAtomicFree(request);
    if (change.frame) |frame| if (c.drmModeAtomicAddProperty(request, frame.route.plane, frame.route.fb, frame.fb) < 0) return no_memory;
    if (change.table) |table| if (c.drmModeAtomicAddProperty(request, path.crtc, table.id, table.blob) < 0) return no_memory;
    if (change.rate) |rate| if (c.drmModeAtomicAddProperty(request, path.crtc, rate.id, @intFromBool(rate.on)) < 0) return no_memory;
    // The modifier and overlay probes switch this off when they are done.
    _ = c.drmSetClientCap(fd, c.DRM_CLIENT_CAP_ATOMIC, 1);
    return c.drmModeAtomicCommit(fd, request, flags, cookie);
}

/// Whether Settings can offer it.
pub fn variableOffered(fd: c_int, connector: u32) bool {
    const capable = property(fd, connector, c.DRM_MODE_OBJECT_CONNECTOR, "vrr_capable") orelse return false;
    return capable.value == 1;
}

/// After the first modeset. Waits for the hardware, like that one. `atomic`:
/// a switch can go with a frame.
pub fn startRate(self: *Vrr, fd: c_int, path: *const Path, mode: Vrr.Mode, atomic: bool) void {
    self.* = .{ .mode = mode };
    const enabled = property(fd, path.crtc, c.DRM_MODE_OBJECT_CRTC, "VRR_ENABLED") orelse return;
    self.on = enabled.value != 0;
    const capable = variableOffered(fd, path.connector);
    if (capable or self.on) setRate(self, fd, path, enabled.id, capable and mode == .always);
    if (capable or self.on) self.property = enabled.id;
    self.needs_modeset = !atomic;
}

/// The next session must not inherit it.
pub fn stopRate(self: *Vrr, fd: c_int, path: *const Path) void {
    if (self.property) |id| setRate(self, fd, path, id, false);
    self.* = .{};
}

fn setRate(self: *Vrr, fd: c_int, path: *const Path, id: u32, on: bool) void {
    if (self.on == on) return;
    if (c.drmModeObjectSetProperty(fd, path.crtc, c.DRM_MODE_OBJECT_CRTC, id, @intFromBool(on)) == 0) {
        self.on = on;
    } else std.debug.print("native KMS: {s} keeps its refresh rate, errno={d}\n", .{ std.mem.sliceTo(&path.mode.name, 0), std.c._errno().* });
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
