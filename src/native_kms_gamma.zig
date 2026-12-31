//! The color of one display: Night Light and its gamma, as a table in the
//! controller. While the display runs, a new table goes with the next frame,
//! in the same commit, so nothing waits for the hardware. Only the first frame
//! after a mode change and the way out, which wait anyway, set it directly.
//!
//! A driver without atomic commits, or without GAMMA_LUT, gets its table at the
//! next mode change only: its call can wait for a refresh. A driver that
//! refuses the neutral table on the way out leaves ours to the next session.
const std = @import("std");
const c = @import("native_scene");
const Path = c.struct_kms_path;
const Gamma = @This();
const a = std.heap.c_allocator;
const largest = 65536;

/// Fills the table, or returns false for a display that is shown as it is.
pub const Source = struct {
    host: *const c.struct_desktop_host,
    /// Off on an HDR signal: the table would act on PQ values.
    enabled: bool,

    fn fill(self: Source, path: *Path, r: []u16, g: []u16, b: []u16) bool {
        if (!self.enabled) return false;
        const table = self.host.output_gamma orelse return false;
        return table(self.host.context, &path.mode.name, @intCast(r.len), r.ptr, g.ptr, b.ptr);
    }
};

/// What a commit with a frame needs.
const Atomic = struct { plane: u32, fb: u32, lut: u32, size: usize };

const Table = union(enum) {
    neutral,
    /// Of the values, to tell two tables apart.
    hash: u64,
};

atomic: ?Atomic = null,
legacy_size: usize = 0,
/// In the controller, or accepted for the next refresh. Null: not known, or
/// left there by someone else.
current: ?Table = null,
/// For the next frame; a newer one replaces it.
next: ?struct { table: Table, blob: u32 } = null,
/// Refused, and not asked for again.
refused: ?Table = null,
busy: u8 = 0,
was_busy: bool = false,
said: bool = false,

/// After the first modeset, when the primary plane has its controller.
pub fn init(self: *Gamma, fd: c_int, path: *const Path) void {
    self.* = .{};
    if (@as(?*c.drmModeCrtc, c.drmModeGetCrtc(fd, path.crtc))) |crtc| {
        defer c.drmModeFreeCrtc(crtc);
        if (crtc.gamma_size >= 2 and crtc.gamma_size <= largest) self.legacy_size = @intCast(crtc.gamma_size);
    }
    if (c.drmSetClientCap(fd, c.DRM_CLIENT_CAP_ATOMIC, 1) != 0) return;
    const lut = property(fd, path.crtc, c.DRM_MODE_OBJECT_CRTC, "GAMMA_LUT") orelse return;
    const size = property(fd, path.crtc, c.DRM_MODE_OBJECT_CRTC, "GAMMA_LUT_SIZE") orelse return;
    if (lut.value == 0) self.current = .neutral;
    if (size.value < 2 or size.value > largest) return;
    const plane = primaryPlane(fd, path.crtc) orelse return;
    const fb = property(fd, plane, c.DRM_MODE_OBJECT_PLANE, "FB_ID") orelse return;
    self.atomic = .{ .plane = plane, .fb = fb.id, .lut = lut.id, .size = @intCast(size.value) };
}

/// Waits for the hardware. For a display that just started, or is about to stop.
pub fn setNow(self: *Gamma, fd: c_int, path: *Path, source: Source) void {
    self.forget(fd);
    // What a running display refused can work now, and must be tried.
    self.refused = null;
    if (self.atomic) |atomic| {
        if (!self.prepare(fd, path, source)) return;
        const next = self.next.?;
        const result = commit(fd, path, atomic, next.blob, null, 0, null);
        if (result == 0) {
            self.current = next.table;
            return self.forget(fd);
        }
        self.forget(fd);
        // `current` stays: the controller still has what it had.
        if (self.legacy_size == 0) return self.failed(path, "set");
    }
    var values = Values.create(self.legacy_size) orelse return;
    defer values.destroy();
    const table = values.fill(path, source);
    if (self.current) |now| if (std.meta.eql(now, table)) return;
    // Nothing of ours, and no way to know of anything else.
    if (table == .neutral and self.current == null and self.atomic == null) return;
    if (c.drmModeCrtcSetGamma(fd, path.crtc, @intCast(values.size), values.r().ptr, values.g().ptr, values.b().ptr) != 0)
        return self.failed(path, "set");
    self.current = table;
}

/// True when a frame is wanted, to take the new table along.
pub fn prepare(self: *Gamma, fd: c_int, path: *Path, source: Source) bool {
    const atomic = self.atomic orelse return false;
    var values = Values.create(atomic.size) orelse return false;
    defer values.destroy();
    const table = values.fill(path, source);
    if (self.next) |next| if (std.meta.eql(next.table, table)) return false;
    self.forget(fd);
    self.busy = 0;
    if (self.current) |now| if (std.meta.eql(now, table)) return false;
    if (self.refused) |no| if (std.meta.eql(no, table)) return false;
    var blob: u32 = 0;
    if (table != .neutral) {
        const entries = a.alloc(c.struct_drm_color_lut, atomic.size) catch return false;
        defer a.free(entries);
        for (entries, values.r(), values.g(), values.b()) |*entry, r, g, b| entry.* = .{ .red = r, .green = g, .blue = b, .reserved = 0 };
        if (c.drmModeCreatePropertyBlob(fd, entries.ptr, entries.len * @sizeOf(c.struct_drm_color_lut), &blob) != 0) {
            self.failed(path, "blob");
            return false;
        }
    }
    self.next = .{ .table = table, .blob = blob };
    return true;
}

/// The page flip of a frame, with the table. False: the ordinary flip has to
/// do it, because there is no table to take or the driver does not want it.
/// Then the table is given up, except while the controller is at work.
pub fn flip(self: *Gamma, fd: c_int, path: *const Path, fb: u32, cookie: *anyopaque) bool {
    self.was_busy = false;
    const next = self.next orelse return false;
    const result = commit(fd, path, self.atomic.?, next.blob, fb, c.DRM_MODE_ATOMIC_NONBLOCK | c.DRM_MODE_PAGE_FLIP_EVENT, cookie);
    if (result != 0) {
        self.was_busy = result == busy_error;
        if (self.was_busy and self.busy < 3) {
            self.busy += 1;
            return false;
        }
        self.failed(path, "commit");
        self.refused = next.table;
        self.forget(fd);
        return false;
    }
    self.busy = 0;
    self.refused = null;
    self.current = next.table;
    // The controller has its own reference.
    self.forget(fd);
    return true;
}

pub const busy_error = -@as(c_int, @backingInt(std.posix.E.BUSY));

/// Zero, or a negative errno.
fn commit(fd: c_int, path: *const Path, atomic: Atomic, table: ?u32, fb: ?u32, flags: u32, cookie: ?*anyopaque) c_int {
    const no_memory = -@as(c_int, @backingInt(std.posix.E.NOMEM));
    const request: ?*c.drmModeAtomicReq = c.drmModeAtomicAlloc() orelse return no_memory;
    defer c.drmModeAtomicFree(request);
    if (fb) |id| if (c.drmModeAtomicAddProperty(request, atomic.plane, atomic.fb, id) < 0) return no_memory;
    if (table) |blob| if (c.drmModeAtomicAddProperty(request, path.crtc, atomic.lut, blob) < 0) return no_memory;
    // The modifier and overlay probes switch this off when they are done.
    _ = c.drmSetClientCap(fd, c.DRM_CLIENT_CAP_ATOMIC, 1);
    return c.drmModeAtomicCommit(fd, request, flags, cookie);
}

pub fn pending(self: *const Gamma) bool {
    return self.next != null;
}

/// What became of the table this display should have now. Only compares.
/// Null without memory for that.
pub fn state(self: *const Gamma, path: *Path, source: Source) ?c.struct_desktop_gamma {
    const size = if (self.atomic) |atomic| atomic.size else self.legacy_size;
    var result: c.struct_desktop_gamma = .{ .size = @intCast(size), .status = c.GAMMA_NEUTRAL };
    // The table is asked for its smallest size, only to hear if there is one.
    var values = Values.create(@max(size, 2)) orelse return null;
    defer values.destroy();
    const wanted = values.fill(path, source);
    if (size < 2) {
        if (wanted != .neutral) result.status = c.GAMMA_UNSUPPORTED;
        return result;
    }
    result.status = if (self.next != null)
        c.GAMMA_PENDING
    else if (self.current) |now| status: {
        if (std.meta.eql(now, wanted)) break :status if (wanted == .neutral) c.GAMMA_NEUTRAL else c.GAMMA_APPLIED;
        if (self.refused) |no| if (std.meta.eql(no, wanted)) break :status c.GAMMA_REJECTED;
        // Asked for again at the next change of colors or of the mode.
        break :status c.GAMMA_PENDING;
    } else if (self.refused != null and std.meta.eql(self.refused.?, wanted))
        c.GAMMA_REJECTED
    else if (wanted == .neutral and self.atomic == null)
        // Nothing of ours, and no way to know of anything else.
        c.GAMMA_NEUTRAL
    else
        c.GAMMA_PENDING;
    return result;
}

/// An HDR signal has taken the table off, or is about to.
pub fn cleared(self: *Gamma, fd: c_int) void {
    self.forget(fd);
    self.current = if (self.atomic != null) .neutral else null;
}

/// Before the card is closed.
pub fn forget(self: *Gamma, fd: c_int) void {
    if (self.next) |next| if (next.blob != 0) {
        _ = c.drmModeDestroyPropertyBlob(fd, next.blob);
    };
    self.next = null;
}

/// Something of ours, or of a session before us, is in the controller.
pub fn tinted(self: *const Gamma) bool {
    return if (self.current) |now| now != .neutral else self.atomic != null;
}

fn failed(self: *Gamma, path: *const Path, what: []const u8) void {
    if (!self.said) std.debug.print("native KMS: {s} takes no color table ({s}), errno={d}\n", .{ std.mem.sliceTo(&path.mode.name, 0), what, std.c._errno().* });
    self.said = true;
}

const Values = struct {
    all: []u16,
    size: usize,

    fn create(size: usize) ?Values {
        if (size < 2) return null;
        return .{ .all = a.alloc(u16, 3 * size) catch return null, .size = size };
    }
    fn destroy(self: *Values) void {
        a.free(self.all);
    }
    fn r(self: *const Values) []u16 {
        return self.all[0..self.size];
    }
    fn g(self: *const Values) []u16 {
        return self.all[self.size..][0..self.size];
    }
    fn b(self: *const Values) []u16 {
        return self.all[2 * self.size ..][0..self.size];
    }
    fn fill(self: *Values, path: *Path, source: Source) Table {
        if (source.fill(path, self.r(), self.g(), self.b())) return .{ .hash = std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(self.all)) };
        for ([_][]u16{ self.r(), self.g(), self.b() }) |channel| for (channel, 0..) |*value, i| {
            value.* = @intCast(i * 65535 / (self.size - 1));
        };
        return .neutral;
    }
};

const Property = struct { id: u32, value: u64 };

fn property(fd: c_int, object: u32, kind: u32, name: [*:0]const u8) ?Property {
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

test "native read IPC tells what became of a display's color table" {
    const t = std.testing;
    const Colors = struct {
        warm: bool = true,

        fn fill(context: ?*anyopaque, _: [*c]const u8, size: u32, r: [*c]u16, g: [*c]u16, b: [*c]u16) callconv(.c) bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            for ([_][*c]u16{ r, g, b }) |channel| @memset(channel[0..size], 7);
            return self.warm;
        }
    };
    var colors: Colors = .{};
    const host: c.struct_desktop_host = .{ .context = &colors, .output_gamma = Colors.fill };
    var path: Path = std.mem.zeroes(Path);
    var source: Source = .{ .host = &host, .enabled = true };
    const Case = struct {
        fn is(gamma: Gamma, at: *Path, from: Source, size: u32, status: c_uint) !void {
            const got = gamma.state(at, from).?;
            try t.expectEqual(size, got.size);
            try t.expectEqual(status, @as(c_uint, @intCast(got.status)));
        }
    };
    var values = Values.create(4).?;
    defer values.destroy();
    const table = values.fill(&path, source);
    const other: Table = .{ .hash = 1 };
    const atomic: Atomic = .{ .lut = 3, .size = 4 };

    try Case.is(.{}, &path, source, 0, c.GAMMA_UNSUPPORTED);
    try Case.is(.{ .atomic = atomic, .current = table }, &path, source, 4, c.GAMMA_APPLIED);
    try Case.is(.{ .atomic = atomic, .current = other, .next = .{ .table = table, .blob = 0 } }, &path, source, 4, c.GAMMA_PENDING);
    try Case.is(.{ .atomic = atomic, .current = other, .refused = table }, &path, source, 4, c.GAMMA_REJECTED);
    try Case.is(.{ .atomic = atomic, .refused = table }, &path, source, 4, c.GAMMA_REJECTED);
    // Another one was refused, and then the one it still has was chosen again.
    try Case.is(.{ .atomic = atomic, .current = table, .refused = other }, &path, source, 4, c.GAMMA_APPLIED);
    // Without atomic commits it waits for the next change of the mode.
    try Case.is(.{ .legacy_size = 4, .current = other }, &path, source, 4, c.GAMMA_PENDING);
    colors.warm = false;
    try Case.is(.{}, &path, source, 0, c.GAMMA_NEUTRAL);
    try Case.is(.{ .legacy_size = 4 }, &path, source, 4, c.GAMMA_NEUTRAL);
    try Case.is(.{ .atomic = atomic, .current = .neutral }, &path, source, 4, c.GAMMA_NEUTRAL);
    // An HDR signal has no table, whatever the colors are.
    colors.warm = true;
    source.enabled = false;
    try Case.is(.{ .atomic = atomic, .current = .neutral }, &path, source, 4, c.GAMMA_NEUTRAL);
}
