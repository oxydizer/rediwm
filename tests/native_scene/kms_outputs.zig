// Drive connector routing and HDR transactions through a fake DRM API.
// Every object handed out is counted, so failure paths cannot leak.
const std = @import("std");
const c = @import("native_scene");
const expect = std.testing.expect;
const alloc = std.testing.allocator;

const Connector = struct { possible: u32 = 1, connected: bool = true, enabled: bool = true, primary: bool = false, kind: u32 = c.DRM_MODE_CONNECTOR_DisplayPort, lit: ?u32 = null };
var connectors: []const Connector = &.{};
var modes: []const c.drmModeModeInfo = &.{};
var crtcs: usize = 2;
var busy: ?u32 = null;
var busy_fb: ?u32 = null;
var master: bool = false;
var missing_connector: ?u32 = null;
var wanted: c.struct_monitor_settings = .{};
var live: usize = 0;
var switched_off: ?u32 = null;
var missing_encoder: ?u32 = null;
const crtc_base = 40;

fn give(comptime T: type, value: T) *T {
    const result = alloc.create(T) catch unreachable;
    result.* = value;
    live += 1;
    return result;
}
fn take(comptime T: type, value: ?*T) void {
    alloc.destroy(value.?);
    live -= 1;
}

var ids: [c.MAX_HEADS + 1]u32 = undefined;
var crtc_ids: [c.MAX_HEADS + 1]u32 = undefined;
export fn drmModeGetResources(_: c_int) ?*c.drmModeRes {
    for (&ids, 0..) |*id, i| id.* = @intCast(100 + i);
    for (&crtc_ids, 0..) |*id, i| id.* = @intCast(crtc_base + i);
    return give(c.drmModeRes, .{ .count_crtcs = @intCast(crtcs), .crtcs = &crtc_ids, .count_connectors = @intCast(connectors.len), .connectors = &ids });
}
export fn drmModeFreeResources(value: ?*c.drmModeRes) void {
    take(c.drmModeRes, value);
}
export fn drmIsMaster(fd: c_int) c_int {
    std.debug.assert(fd == 3);
    return @intFromBool(master);
}
export fn drmModeGetCrtc(_: c_int, id: u32) ?*c.drmModeCrtc {
    return give(c.drmModeCrtc, .{ .crtc_id = id, .mode_valid = @intFromBool(busy == id), .buffer_id = if (busy_fb == id) 99 else 0 });
}
export fn drmModeFreeCrtc(value: ?*c.drmModeCrtc) void {
    take(c.drmModeCrtc, value);
}
export fn drmModeGetConnector(_: c_int, id: u32) ?*c.drmModeConnector {
    const index = id - 100;
    if (missing_connector == index) return null;
    const item = connectors[index];
    return give(c.drmModeConnector, .{
        .connector_id = id,
        .encoder_id = if (item.lit != null) id else 0,
        .connector_type = item.kind,
        .connector_type_id = index + 1,
        .connection = if (item.connected) c.DRM_MODE_CONNECTED else c.DRM_MODE_DISCONNECTED,
        .mmWidth = 600,
        .mmHeight = 340,
        .count_modes = @intCast(modes.len),
        .modes = @constCast(modes.ptr),
    });
}
export fn drmModeGetEncoder(_: c_int, id: u32) ?*c.drmModeEncoder {
    if (missing_encoder == id - 100) return null;
    return give(c.drmModeEncoder, .{ .encoder_id = id, .crtc_id = connectors[id - 100].lit.? });
}
export fn drmModeFreeEncoder(value: ?*c.drmModeEncoder) void {
    take(c.drmModeEncoder, value);
}
export fn drmModeSetCrtc(_: c_int, crtc: u32, fb: u32, _: u32, _: u32, _: ?*u32, count: c_int, _: ?*c.drmModeModeInfo) c_int {
    std.debug.assert(fb == 0 and count == 0);
    switched_off = crtc;
    return 0;
}
export fn drmModeFreeConnector(value: ?*c.drmModeConnector) void {
    take(c.drmModeConnector, value);
}
export fn drmModeGetConnectorTypeName(kind: u32) ?[*:0]const u8 {
    return if (kind == c.DRM_MODE_CONNECTOR_DisplayPort) "DP" else null;
}
export fn drmModeConnectorGetPossibleCrtcs(_: c_int, connector: *const c.drmModeConnector) u32 {
    return connectors[connector.connector_id - 100].possible;
}
export fn output_name(output: *c.struct_output_mode, index: c_uint) void {
    if (output.name[0] == 0) _ = c.snprintf(&output.name, output.name.len, "NATIVE-%u", index + 1);
}
fn settings(_: ?*anyopaque, name: [*c]const u8, result: [*c]c.struct_monitor_settings) callconv(.c) void {
    result.* = wanted;
    const text = std.mem.span(@as([*:0]const u8, @ptrCast(name)));
    const index = std.fmt.parseInt(usize, text[std.mem.lastIndexOfScalar(u8, text, '-').? + 1 ..], 10) catch unreachable;
    result.*.enabled = connectors[index - 1].enabled;
    result.*.primary = connectors[index - 1].primary;
}
fn scale(_: ?*anyopaque, _: [*c]const u8, width: c_int, _: c_int, mm: c_int, _: c_int) callconv(.c) u32 {
    return if (width == 1920 and mm == 600) 150 else 120;
}
const host: c.struct_desktop_host = .{ .monitor_settings = settings, .output_scale = scale };

fn mode(width: u16, height: u16, clock: u32, flags: u32, kind: u32) c.drmModeModeInfo {
    return .{ .hdisplay = width, .vdisplay = height, .htotal = 2000, .vtotal = 1000, .clock = clock, .flags = flags, .type = kind };
}
fn discover(paths: *[c.MAX_HEADS]c.struct_kms_path) !c_int {
    const count = c.kms_discover(3, true, &host, paths, null);
    try expect(live == 0);
    return count;
}

test "connectors yield controllers, the primary leads and every failure releases DRM objects" {
    var paths: [c.MAX_HEADS]c.struct_kms_path = undefined;
    wanted = .{};
    modes = &.{mode(1920, 1080, 120_000, 0, 0)};
    // The first output accepts either controller and has to give up its first
    // choice. A disconnected and a disabled connector are skipped.
    connectors = &.{ .{ .possible = 3 }, .{ .connected = false }, .{ .enabled = false }, .{ .possible = 1, .primary = true, .kind = 99 } };
    try expect(try discover(&paths) == 2);
    try expect(paths[0].connector == 103 and paths[0].crtc == crtc_base and paths[0].crtc_index == 0);
    try expect(paths[1].connector == 100 and paths[1].crtc == crtc_base + 1 and paths[1].crtc_index == 1);
    try std.testing.expectEqualStrings("NATIVE-4", std.mem.sliceTo(&paths[0].mode.name, 0));
    try std.testing.expectEqualStrings("DP-1", std.mem.sliceTo(&paths[1].mode.name, 0));
    try expect(paths[1].mode.identity == 100 and paths[1].mode.scale == 150 and paths[1].mode.physical_width == 600);

    // A displaced primary keeps the remaining connector order.
    crtcs = 3;
    connectors = &.{ .{ .possible = 7 }, .{ .possible = 7 }, .{ .possible = 7, .primary = true } };
    try expect(try discover(&paths) == 3);
    try expect(paths[0].connector == 102 and paths[1].connector == 100 and paths[2].connector == 101);
    connectors = &.{ .{ .possible = 1 }, .{ .possible = 1 } };
    try expect(try discover(&paths) == -1);
    // Bits past the advertised controllers cannot be used.
    connectors = &.{.{ .possible = 8 }};
    try expect(try discover(&paths) == -1);

    connectors = &.{.{ .possible = 7 }};
    busy = crtc_base + 2;
    try expect(try discover(&paths) == -1);
    try expect(c.kms_discover(3, false, &host, &paths, null) == 1 and live == 0);
    busy = null;
    missing_connector = 0;
    try expect(try discover(&paths) == -1);
    missing_connector = null;
    modes = &.{ mode(0, 1080, 1, 0, 0), mode(c.MAX_SIDE + 1, 1080, 1, 0, 0), mode(1920, 1080, 0, 0, 0) };
    try expect(try discover(&paths) == -1);
    connectors = &.{};
    try expect(try discover(&paths) == 0);
    connectors = &@as([c.MAX_HEADS + 1]Connector, @splat(.{ .possible = 0x1ffff }));
    crtcs = c.MAX_HEADS + 1;
    modes = &.{mode(640, 480, 120_000, 0, 0)};
    try expect(try discover(&paths) == -1);
    crtcs = 0;
    try expect(try discover(&paths) == -1);
    crtcs = 2;
}

test "managed takeover requires master and covers existing scanout" {
    var paths: [c.MAX_HEADS]c.struct_kms_path = undefined;
    defer {
        busy = null;
        busy_fb = null;
        master = false;
        crtcs = 2;
    }
    crtcs = 2;
    wanted = .{};
    modes = &.{mode(640, 480, 120_000, 0, 0)};
    connectors = &.{.{ .possible = 3 }};
    busy = crtc_base + 1;
    master = false;
    try expect(c.kms_discover_managed(3, &host, &paths, null) == -1 and live == 0);
    master = true;
    // Preserve the inherited-FD refusal even if the caller has master.
    try expect(try discover(&paths) == -1);
    try expect(c.kms_discover_managed(3, &host, &paths, null) == 1 and live == 0);
    try expect(paths[0].crtc == crtc_base + 1);
    // A framebuffer alone also counts as active.
    busy = null;
    busy_fb = crtc_base;
    try expect(c.kms_discover_managed(3, &host, &paths, null) == 1 and live == 0);
    try expect(paths[0].crtc == crtc_base);
    // An active controller that cannot be covered must fail before modeset.
    connectors = &.{.{ .possible = 2 }};
    try expect(c.kms_discover_managed(3, &host, &paths, null) == -1 and live == 0);
    // Two currently active controllers cannot be covered by one output.
    connectors = &.{.{ .possible = 3 }};
    busy = crtc_base + 1;
    try expect(c.kms_discover_managed(3, &host, &paths, null) == -1 and live == 0);
    connectors = &.{ .{ .possible = 3 }, .{ .possible = 1 } };
    try expect(c.kms_discover_managed(3, &host, &paths, null) == 2 and live == 0);
}

test "managed takeover clears only a display known to stay off" {
    const Refusals = @import("kms_refusals");
    var paths: [c.MAX_HEADS]c.struct_kms_path = undefined;
    var known: [c.MAX_HEADS]c.struct_desktop_output_info = undefined;
    var list: Refusals.List = .{};
    var inventory: c.struct_kms_inventory = .{ .outputs = &known, .refusals = &list };
    defer {
        busy = null;
        busy_fb = null;
        master = false;
        switched_off = null;
        missing_encoder = null;
        wanted = .{};
    }
    crtcs = 2;
    wanted = .{ .enabled = true };
    modes = &.{mode(640, 480, 120_000, 0, 0)};
    master = true;
    busy = crtc_base;
    busy_fb = crtc_base + 1;
    // Another session lit both. The second display refused its only mode here.
    connectors = &.{ .{ .possible = 3, .lit = crtc_base + 1 }, .{ .possible = 1, .lit = crtc_base } };
    try expect(list.add(101, &wanted, .{ .width = 640, .height = 480, .refresh_mhz = 60_000 }, &.{}) == .stays_off);
    try expect(c.kms_discover_managed(3, &host, &paths, &inventory) == 1 and live == 0);
    // The good one keeps its own controller.
    try expect(paths[0].connector == 100 and paths[0].crtc == crtc_base + 1 and switched_off == crtc_base);
    switched_off = null;
    // Probing changes nothing.
    try expect(c.kms_discover(3, false, &host, &paths, &inventory) == 1 and switched_off == null);
    // Shared with a display that refused nothing, or lit for none that is known.
    connectors = &.{ .{ .possible = 2, .lit = crtc_base + 1 }, .{ .possible = 1, .lit = crtc_base }, .{ .connected = false, .lit = crtc_base } };
    try expect(c.kms_discover_managed(3, &host, &paths, &inventory) == -1 and live == 0 and switched_off == null);
    connectors = &.{ .{ .possible = 2, .lit = crtc_base + 1 }, .{ .possible = 1 } };
    try expect(c.kms_discover_managed(3, &host, &paths, &inventory) == -1 and live == 0 and switched_off == null);
    // The driver does not say what lights a third one: it could be the same.
    connectors = &.{ .{ .possible = 2, .lit = crtc_base + 1 }, .{ .possible = 1, .lit = crtc_base }, .{ .connected = false, .lit = crtc_base } };
    missing_encoder = 2;
    try expect(c.kms_discover_managed(3, &host, &paths, &inventory) == -1 and live == 0 and switched_off == null);
    // Nor what lights the refused one: the controller can be anyone's.
    connectors = &.{ .{ .possible = 2, .lit = crtc_base + 1 }, .{ .possible = 1, .lit = crtc_base } };
    missing_encoder = 1;
    try expect(c.kms_discover_managed(3, &host, &paths, &inventory) == -1 and live == 0 and switched_off == null);
    missing_encoder = null;
    connectors = &.{ .{ .possible = 2, .lit = crtc_base + 1 }, .{ .possible = 1, .lit = crtc_base }, .{ .connected = false, .lit = 999 } };
    try expect(c.kms_discover_managed(3, &host, &paths, &inventory) == -1 and live == 0 and switched_off == null);
    // An encoder without a controller lights nothing.
    connectors = &.{ .{ .possible = 2, .lit = crtc_base + 1 }, .{ .possible = 1, .lit = crtc_base }, .{ .connected = false, .lit = 0 } };
    try expect(c.kms_discover_managed(3, &host, &paths, &inventory) == 1 and switched_off == crtc_base);
    switched_off = null;

    // The same for one that is switched off in the settings, without a record.
    list = .{};
    connectors = &.{ .{ .possible = 3, .lit = crtc_base + 1 }, .{ .enabled = false, .lit = crtc_base } };
    try expect(c.kms_discover_managed(3, &host, &paths, &inventory) == 1 and live == 0);
    try expect(paths[0].connector == 100 and paths[0].crtc == crtc_base + 1 and switched_off == crtc_base);
    switched_off = null;
    // It shows the picture of one that is on, and that one keeps it.
    connectors = &.{ .{ .possible = 3, .lit = crtc_base }, .{ .enabled = false, .lit = crtc_base } };
    busy_fb = null;
    try expect(c.kms_discover_managed(3, &host, &paths, &inventory) == 1 and paths[0].crtc == crtc_base and switched_off == null);
    // Switched off, but the one that is on cannot be routed: nothing changes.
    connectors = &.{ .{ .possible = 4 }, .{ .enabled = false, .lit = crtc_base } };
    try expect(c.kms_discover_managed(3, &host, &paths, &inventory) == -1 and live == 0 and switched_off == null);
    // The settings leave no display on: one goes on anyway, and only the
    // controller of the other one is switched off.
    connectors = &.{ .{ .enabled = false, .lit = crtc_base }, .{ .connected = false } };
    try expect(c.kms_discover_managed(3, &host, &paths, &inventory) == 1 and live == 0 and switched_off == null);
    try expect(paths[0].connector == 100 and paths[0].crtc == crtc_base and inventory.count == 1);
    busy_fb = crtc_base + 1;
    connectors = &.{ .{ .enabled = false, .lit = crtc_base }, .{ .enabled = false, .possible = 2, .lit = crtc_base + 1 } };
    try expect(c.kms_discover_managed(3, &host, &paths, &inventory) == 1 and live == 0 and switched_off == crtc_base + 1);
    try expect(paths[0].connector == 100 and paths[0].crtc == crtc_base and inventory.count == 2);
    switched_off = null;
    // The first choice cannot be routed, or its controller is not there: the
    // other one goes on.
    busy_fb = null;
    for ([_]u32{ 4, 0 }) |possible| {
        connectors = &.{ .{ .enabled = false, .possible = possible }, .{ .enabled = false, .possible = 3, .lit = crtc_base } };
        try expect(c.kms_discover_managed(3, &host, &paths, &inventory) == 1 and live == 0 and switched_off == null);
        try expect(paths[0].connector == 101 and paths[0].crtc == crtc_base and inventory.count == 2);
    }
    // A controller that is lit for something unknown still stops all of it.
    connectors = &.{ .{ .enabled = false, .possible = 4 }, .{ .enabled = false, .possible = 2 } };
    try expect(c.kms_discover_managed(3, &host, &paths, &inventory) == -1 and live == 0 and switched_off == null);
    // Not one that cannot be routed, and then nothing changes.
    connectors = &.{.{ .enabled = false, .possible = 4, .lit = crtc_base }};
    try expect(c.kms_discover_managed(3, &host, &paths, &inventory) == -1 and live == 0 and switched_off == null);
}

test "mode selection prefers an exact request, then the fastest match, then the preferred timing" {
    var paths: [c.MAX_HEADS]c.struct_kms_path = undefined;
    connectors = &.{.{}};
    modes = &.{
        mode(800, 600, 120_000, 0, 0),
        mode(1920, 1080, 120_000, 0, c.DRM_MODE_TYPE_PREFERRED),
        mode(1280, 720, 120_000, 0, c.DRM_MODE_TYPE_PREFERRED),
        mode(1920, 1080, 120_000, c.DRM_MODE_FLAG_INTERLACE, 0),
        mode(1920, 1080, 360_000, c.DRM_MODE_FLAG_DBLSCAN, 0),
    };
    const Case = struct { i32, i32, i32, i32, i32 };
    for ([_]Case{
        .{ 0, 0, 0, 1920, 60_000 },
        .{ 1920, 1080, 0, 1920, 120_000 },
        .{ 1920, 1080, 90_000, 1920, 90_000 },
        .{ 1920, 1080, 75_000, 1920, 60_000 },
        .{ 800, 600, 0, 800, 60_000 },
    }) |case| {
        wanted = .{ .width = case[0], .height = case[1], .refresh_mhz = case[2], .hdr_white = 203, .transform = 1, .x = 7, .positioned = true };
        try expect(try discover(&paths) == 1);
        const got = &paths[0].mode;
        try expect(got.width == case[3] and got.refresh_mhz == case[4] and paths[0].timing.hdisplay == case[3]);
        try expect(got.transform == 1 and got.x == 7 and got.positioned and paths[0].hdr_white == 203);
    }
    wanted = .{};
}

const names = [_][:0]const u8{ "type", "FB_ID", "EDID", "HDR_OUTPUT_METADATA", "Colorspace", "max bpc", "CRTC_ID", "MODE_ID", "ACTIVE", "CRTC_X", "CRTC_Y", "CRTC_W", "CRTC_H", "SRC_X", "SRC_Y", "SRC_W", "SRC_H" };
var hidden: []const u8 = "";
var previous_metadata: u64 = 0;
var property_ids: [names.len]u32 = undefined;
var property_values: [names.len]u64 = undefined;
var choice: c.struct_drm_mode_property_enum = undefined;
export fn drmSetClientCap(_: c_int, _: u64, _: u64) c_int {
    return 0;
}
export fn drmModeObjectGetProperties(_: c_int, _: u32, _: u32) ?*c.drmModeObjectProperties {
    for (&property_ids, 0..) |*id, i| id.* = @intCast(i);
    property_values = @splat(0);
    property_values[0] = c.DRM_PLANE_TYPE_PRIMARY;
    property_values[2] = 81;
    property_values[3] = previous_metadata;
    property_values[4] = 3;
    property_values[5] = 8;
    return give(c.drmModeObjectProperties, .{ .count_props = names.len, .props = &property_ids, .prop_values = &property_values });
}
export fn drmModeFreeObjectProperties(value: ?*c.drmModeObjectProperties) void {
    take(c.drmModeObjectProperties, value);
}
export fn drmModeGetProperty(_: c_int, id: u32) ?*c.drmModePropertyRes {
    if (std.mem.eql(u8, names[id], hidden)) return null;
    const result = give(c.drmModePropertyRes, .{ .prop_id = id + 1 });
    @memcpy(result.name[0..names[id].len], names[id]);
    choice = .{ .value = 9 };
    @memcpy(choice.name[0..10], "BT2020_RGB");
    result.enums = &choice;
    result.count_enums = @intFromBool(id == 4);
    return result;
}
export fn drmModeFreeProperty(value: ?*c.drmModePropertyRes) void {
    take(c.drmModePropertyRes, value);
}
var plane_id: [1]u32 = .{77};
var plane_format: [1]u32 = .{0x30335258}; // XR30
export fn drmModeGetPlaneResources(_: c_int) ?*c.drmModePlaneRes {
    return give(c.drmModePlaneRes, .{ .count_planes = 1, .planes = &plane_id });
}
export fn drmModeFreePlaneResources(value: ?*c.drmModePlaneRes) void {
    take(c.drmModePlaneRes, value);
}
export fn drmModeGetPlane(_: c_int, id: u32) ?*c.drmModePlane {
    return give(c.drmModePlane, .{ .plane_id = id, .possible_crtcs = 2, .count_formats = 1, .formats = &plane_format });
}
export fn drmModeFreePlane(value: ?*c.drmModePlane) void {
    take(c.drmModePlane, value);
}
export fn drmModeGetPropertyBlob(_: c_int, id: u32) ?*c.drmModePropertyBlobRes {
    return give(c.drmModePropertyBlobRes, .{ .id = id, .data = @ptrCast(&choice), .length = 32 });
}
export fn drmModeFreePropertyBlob(value: ?*c.drmModePropertyBlobRes) void {
    take(c.drmModePropertyBlobRes, value);
}
export fn native_hdr_limits(_: [*]const u8, length: usize, limits: *c.struct_hdr_limits) bool {
    limits.peak = 1000;
    limits.minimum = 50;
    limits.average = 400;
    return length == 32 and limits.white == 203;
}
var blobs: u32 = 0;
var fail_blob: u32 = 0;
export fn drmModeCreatePropertyBlob(_: c_int, data: *const anyopaque, size: usize, id: *u32) c_int {
    blobs += 1;
    if (blobs == fail_blob) return -1;
    id.* = blobs;
    live += 1;
    if (blobs == 1) {
        const words: [*]const u16 = @ptrCast(@alignCast(data));
        // metadata type, then eotf/type bytes, primaries, white and light levels.
        std.debug.assert(size == 32 and std.mem.eql(u16, words[2..15], &.{ 2, 35400, 14600, 8500, 39850, 6550, 2300, 15635, 16450, 1000, 50, 0, 400 }));
    }
    return 0;
}
export fn drmModeDestroyPropertyBlob(_: c_int, _: u32) c_int {
    live -= 1;
    return 0;
}
var values: [32]u64 = undefined;
var added: usize = 0;
var request: u8 = 0;
var commits: [4]u32 = undefined;
var commit_count: usize = 0;
var fail_commit: usize = 99;
export fn drmModeAtomicAlloc() ?*c.drmModeAtomicReq {
    added = 0;
    live += 1;
    return @ptrCast(&request);
}
export fn drmModeAtomicFree(_: ?*c.drmModeAtomicReq) void {
    live -= 1;
}
export fn drmModeAtomicAddProperty(_: ?*c.drmModeAtomicReq, object: u32, key: u32, value: u64) c_int {
    std.debug.assert(object == 77 or object == 100 or object == 41);
    values[key - 1] = value;
    added += 1;
    return @intCast(added);
}
export fn drmModeAtomicCommit(_: c_int, _: ?*c.drmModeAtomicReq, flags: u32, _: ?*anyopaque) c_int {
    commits[commit_count] = flags;
    commit_count += 1;
    return if (commit_count == fail_commit) -1 else 0;
}

test "HDR transactions test first, keep state on refusal and restore the previous connector" {
    const nonblocking = c.DRM_MODE_ATOMIC_NONBLOCK | c.DRM_MODE_PAGE_FLIP_EVENT;
    const modeset = c.DRM_MODE_ATOMIC_ALLOW_MODESET;
    var path: c.struct_kms_path = .{ .connector = 100, .crtc = 41, .crtc_index = 1, .hdr_white = 203 };
    path.mode.width = 1920;
    path.mode.height = 1080;
    var limits: c.struct_hdr_limits = .{};
    for ([_][]const u8{ "EDID", "HDR_OUTPUT_METADATA", "type", "FB_ID", "Colorspace", "max bpc" }) |name| {
        hidden = name;
        try expect(c.kms_hdr_create(3, &path, &limits) == null and live == 0);
        const known = c.strcmp(name.ptr, "EDID") != 0 and c.strcmp(name.ptr, "HDR_OUTPUT_METADATA") != 0;
        try expect(c.kms_hdr_offered(3, path.connector) == known and live == 0);
    }
    hidden = "";
    previous_metadata = 5;
    try expect(c.kms_hdr_create(3, &path, &limits) == null and live == 0);
    previous_metadata = 0;
    for (1..3) |failure| {
        blobs = 0;
        fail_blob = @intCast(failure);
        try expect(c.kms_hdr_create(3, &path, &limits) == null and live == 0);
    }
    path.crtc_index = 0;
    try expect(c.kms_hdr_create(3, &path, &limits) == null and live == 0);
    path.crtc_index = 1;
    path.mode.transform = 1;
    try expect(c.kms_hdr_create(3, &path, &limits) == null);
    path.mode.transform = 0;
    blobs = 0;
    fail_blob = 0;
    const hdr = c.kms_hdr_create(3, &path, &limits).?;
    try expect(live == 2 and limits.peak == 1000);
    try expect(c.kms_hdr_restore(hdr, 5, null) and commit_count == 0);

    // A refused test commit must not count as an active HDR connector.
    fail_commit = 1;
    try expect(!c.kms_hdr_submit(hdr, 6, null) and commit_count == 1);
    commit_count = 0;
    fail_commit = 99;
    try expect(c.kms_hdr_submit(hdr, 6, null) and commit_count == 2 and added == 16);
    try expect(commits[0] == modeset | c.DRM_MODE_ATOMIC_TEST_ONLY and commits[1] == modeset);
    try expect(values[1] == 6 and values[3] == 1 and values[4] == 9 and values[5] == 10 and values[6] == 41 and values[7] == 2);
    try expect(values[8] == 1 and values[11] == 1920 and values[12] == 1080 and values[15] == 1920 << 16 and values[16] == 1080 << 16);
    commit_count = 0;
    try expect(c.kms_hdr_submit(hdr, 7, &limits) and commit_count == 1 and commits[0] == nonblocking and added == 1);
    commit_count = 0;
    try expect(c.kms_hdr_restore(hdr, 8, &limits) and commit_count == 2 and commits[1] == modeset | nonblocking);
    try expect(values[1] == 8 and values[3] == 0 and values[4] == 3 and values[5] == 8 and values[6] == 41);
    commit_count = 0;
    try expect(c.kms_hdr_submit(hdr, 9, null) and c.kms_hdr_restore(hdr, 0, null) and added == 8);
    try expect(values[1] == 0 and values[6] == 0 and values[7] == 0 and values[8] == 0);
    c.kms_hdr_destroy(hdr);
    c.kms_hdr_destroy(null);
    try expect(live == 0);
}

test {
    _ = @import("kms_scanout.zig");
}
