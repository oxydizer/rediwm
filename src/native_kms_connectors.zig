// Map each connected output to a distinct display controller.
// possible_crtcs bits refer to the indices in drmModeRes, not object IDs.
const std = @import("std");
const c = @import("native_scene");
const Path = c.struct_kms_path;
const Host = c.struct_desktop_host;
const Mode = c.drmModeModeInfo;
const Settings = c.struct_monitor_settings;
const Refusals = @import("native_kms_refusals.zig");
const last_display = @import("output/last_display.zig");
const max_crtcs = @bitSizeOf(u32);

const Routing = struct {
    possible: [c.MAX_HEADS]u32 = @splat(0),
    owner: [max_crtcs]?usize = @splat(null),
    preferred: u32 = 0,

    // Move earlier outputs to another free controller when one can yield.
    fn assign(self: *Routing, output: usize, seen: *u32) bool {
        // Cover controllers already driving a display before choosing idle
        // ones. An augmenting path can move an earlier output to another head.
        for ([_]u32{ self.preferred, ~self.preferred }) |group| {
            for (&self.owner, 0..) |*owner, i| {
                const bit = @as(u32, 1) << @intCast(i);
                if (group & bit == 0 or self.possible[output] & bit == 0 or seen.* & bit != 0) continue;
                seen.* |= bit;
                if (owner.*) |previous| if (!self.assign(previous, seen)) continue;
                owner.* = output;
                return true;
            }
        }
        return false;
    }
};

fn refresh(mode: *const Mode) i32 {
    var numerator = @as(u64, mode.clock) * 1_000_000;
    var denominator = @as(u64, mode.htotal) * mode.vtotal;
    if (mode.flags & c.DRM_MODE_FLAG_INTERLACE != 0) numerator *= 2;
    if (mode.flags & c.DRM_MODE_FLAG_DBLSCAN != 0) denominator *= 2;
    if (mode.vscan > 1) denominator *= mode.vscan;
    return std.math.cast(i32, (numerator + denominator / 2) / denominator) orelse 0;
}

fn usable(mode: *const Mode) bool {
    return mode.hdisplay != 0 and mode.hdisplay <= c.MAX_SIDE and mode.vdisplay != 0 and mode.vdisplay <= c.MAX_SIDE and
        mode.clock != 0 and mode.htotal != 0 and mode.vtotal != 0;
}

// Match only timings the connector advertised. Without an explicit rate
// prefer the fastest matching mode, as in output/modes.zig.
fn choose(path: *Path, connector: *const c.drmModeConnector, settings: *const Settings, refused: ?*const Refusals.Refused) bool {
    var fallback: ?*const Mode = null;
    var requested: ?*const Mode = null;
    if (connector.count_modes <= 0) return false;
    for (connector.modes[0..@intCast(connector.count_modes)]) |*mode| {
        if (!usable(mode)) continue;
        const preferred = mode.type & c.DRM_MODE_TYPE_PREFERRED != 0;
        if (fallback == null or (preferred and fallback.?.type & c.DRM_MODE_TYPE_PREFERRED == 0)) fallback = mode;
        if (mode.hdisplay != settings.width or mode.vdisplay != settings.height) continue;
        const rate = refresh(mode);
        if (settings.refresh_mhz != 0 and settings.refresh_mhz != rate) continue;
        if (requested == null or rate > refresh(requested.?)) requested = mode;
    }
    const mode = (if (refused) |known| insteadOf(known, connector, fallback) else requested orelse fallback) orelse return false;
    path.timing = mode.*;
    path.mode.width = mode.hdisplay;
    path.mode.height = mode.vdisplay;
    path.mode.refresh_mhz = refresh(mode);
    return true;
}

fn insteadOf(refused: *const Refusals.Refused, connector: *const c.drmModeConnector, fallback: ?*const Mode) ?*const Mode {
    const timings = connector.modes[0..@intCast(connector.count_modes)];
    var modes: [256]Refusals.Mode = undefined;
    const count = @min(timings.len, modes.len);
    var preferred: ?usize = null;
    for (timings[0..count], modes[0..count]) |*mode, *listed| {
        listed.* = if (usable(mode)) describeMode(mode) else .{ .width = 0, .height = 0, .refresh_mhz = 0 };
    }
    for (timings[0..count], 0..) |*mode, i| if (mode == fallback) {
        preferred = i;
    };
    return &timings[refused.choose(modes[0..count], preferred) orelse return null];
}

fn describeMode(mode: *const Mode) Refusals.Mode {
    return .{ .width = mode.hdisplay, .height = mode.vdisplay, .refresh_mhz = refresh(mode) };
}

fn refusalsOf(inventory: ?*c.struct_kms_inventory) ?*Refusals.List {
    const known = inventory orelse return null;
    return @ptrCast(@alignCast(known.refusals));
}

const Error = error{Unavailable};

// The usable modes, best first within a size, each once.
fn listModes(connector: *const c.drmModeConnector, info: *c.struct_desktop_output_info) void {
    if (connector.count_modes <= 0) return;
    next: for (connector.modes[0..@intCast(connector.count_modes)]) |*mode| {
        if (info.mode_count == info.modes.len) return;
        if (!usable(mode)) continue;
        const listed = describeMode(mode);
        for (info.modes[0..info.mode_count]) |known| if (std.meta.eql(known, listed)) continue :next;
        info.modes[info.mode_count] = listed;
        info.mode_count += 1;
    }
}

fn record(fd: c_int, inventory: ?*c.struct_kms_inventory, connector: *const c.drmModeConnector, name: *const [48]u8) void {
    const known = inventory orelse return;
    if (known.count == c.MAX_HEADS) return;
    const info: *c.struct_desktop_output_info = @ptrCast(&known.outputs[known.count]);
    info.* = std.mem.zeroes(c.struct_desktop_output_info);
    info.name = name.*;
    info.physical_width = @intCast(connector.mmWidth);
    info.physical_height = @intCast(connector.mmHeight);
    if (@hasDecl(c, "kms_hdr_offered")) info.hdr_supported = c.kms_hdr_offered(fd, connector.connector_id);
    info.vrr_supported = @import("native_kms_frame.zig").variableOffered(fd, connector.connector_id);
    listModes(connector, info);
    known.count += 1;
}

fn introduce(fd: c_int, connector: *const c.drmModeConnector, name: *const [48]u8, host: *const Host, found: std.meta.Child(@FieldType(Host, "monitor_found"))) void {
    var info = std.mem.zeroes(c.struct_desktop_output_info);
    listModes(connector, &info);
    const edid = @import("native_kms_frame.zig").property(fd, connector.connector_id, c.DRM_MODE_OBJECT_CONNECTOR, "EDID");
    const blob: ?*c.drmModePropertyBlobRes = if (edid) |known| if (known.value != 0) c.drmModeGetPropertyBlob(fd, @truncate(known.value)) else null else null;
    defer if (blob) |bytes| c.drmModeFreePropertyBlob(bytes);
    found(host.context, name, if (blob) |bytes| @ptrCast(bytes.data) else null, if (blob) |bytes| bytes.length else 0, &info.modes, info.mode_count);
}

const Off = enum {
    no,
    in_settings,
    refused,
    /// In: turn it on, whatever the settings say.
    ignored,
};

fn connectorName(connector: *const c.drmModeConnector, index: usize) [48]u8 {
    var mode = std.mem.zeroes(@TypeOf(@as(Path, undefined).mode));
    const kind = c.drmModeGetConnectorTypeName(connector.connector_type);
    if (kind != null and connector.connector_type_id != 0)
        _ = c.snprintf(&mode.name, mode.name.len, "%s-%u", kind, connector.connector_type_id);
    c.output_name(&mode, @intCast(index));
    return mode.name;
}

// Null when nothing is shown on the connector: it is disconnected, or `off`,
// which is a connected display that is switched off in the settings or refused
// all its modes.
fn describe(fd: c_int, connector: *const c.drmModeConnector, index: usize, host: *const Host, primary: *bool, off: *Off, inventory: ?*c.struct_kms_inventory) Error!?Path {
    if (connector.connection != c.DRM_MODE_CONNECTED) {
        if (refusalsOf(inventory)) |list| list.forget(connector.connector_id);
        return null;
    }
    var path: Path = .{ .connector = connector.connector_id };
    const mode = &path.mode;
    mode.name = connectorName(connector, index);
    mode.identity = connector.connector_id;
    mode.physical_width = @intCast(connector.mmWidth);
    mode.physical_height = @intCast(connector.mmHeight);
    if (off.* != .ignored) record(fd, inventory, connector, &mode.name);
    if (host.monitor_found) |found| introduce(fd, connector, &mode.name, host, found);
    var settings: Settings = undefined;
    host.monitor_settings.?(host.context, &mode.name, &settings);
    if (!settings.enabled and off.* != .ignored) {
        off.* = .in_settings;
        return null;
    }
    const refused = if (refusalsOf(inventory)) |list| list.find(connector.connector_id, &settings) else null;
    if (refused) |known| if (known.off) {
        off.* = .refused;
        return null;
    };
    mode.transform = settings.transform;
    mode.positioned = settings.positioned;
    mode.x = settings.x;
    mode.y = settings.y;
    path.hdr_white = settings.hdr_white;
    path.vrr = settings.vrr;
    if (!choose(&path, connector, &settings, refused)) return error.Unavailable;
    mode.scale = host.output_scale.?(host.context, &mode.name, mode.width, mode.height, mode.physical_width, mode.physical_height);
    primary.* = settings.primary;
    return path;
}

// The controller that lights a connector, as a bit. Zero: none does. Null: the
// driver did not say, so any of them could.
fn drivenBy(fd: c_int, connector: *const c.drmModeConnector, crtcs: []const u32) ?u32 {
    if (connector.encoder_id == 0) return 0;
    const encoder: *c.drmModeEncoder = c.drmModeGetEncoder(fd, connector.encoder_id) orelse return null;
    defer c.drmModeFreeEncoder(encoder);
    if (encoder.crtc_id == 0) return 0;
    const index = std.mem.findScalar(u32, crtcs, encoder.crtc_id) orelse return null;
    return @as(u32, 1) << @intCast(index);
}

const DiscoveryPolicy = enum { idle_only, probe, managed_takeover };

fn discover(fd: c_int, policy: DiscoveryPolicy, host: *const Host, paths: *[c.MAX_HEADS]Path, inventory: ?*c.struct_kms_inventory) Error!usize {
    if (inventory) |known| known.count = 0;
    const resources: *c.drmModeRes = c.drmModeGetResources(fd) orelse return error.Unavailable;
    defer c.drmModeFreeResources(resources);
    if (resources.count_crtcs <= 0 or resources.count_crtcs > max_crtcs) return error.Unavailable;
    const crtcs = resources.crtcs[0..@intCast(resources.count_crtcs)];
    var available: u32 = 0;
    var active: u32 = 0;
    for (crtcs, 0..) |id, i| {
        const crtc: *c.drmModeCrtc = c.drmModeGetCrtc(fd, id) orelse return error.Unavailable;
        defer c.drmModeFreeCrtc(crtc);
        const bit = @as(u32, 1) << @intCast(i);
        if (crtc.mode_valid != 0 or crtc.buffer_id != 0) {
            if (policy == .idle_only) return error.Unavailable;
            active |= bit;
        }
        available |= bit;
    }
    const connector_ids: []const u32 = if (resources.count_connectors > 0) resources.connectors[0..@intCast(resources.count_connectors)] else &.{};
    if (refusalsOf(inventory)) |list| list.retain(connector_ids);
    // Controllers lit for a display that stays off here, and those lit for
    // any other connector.
    var for_off: u32 = 0;
    var for_others: u32 = 0;
    var possible: [c.MAX_HEADS]u32 = @splat(0);
    var count: usize = 0;
    var primary: ?usize = null;
    var spare: [c.MAX_HEADS]struct { index: usize, name: [48]u8 } = undefined;
    var spare_count: usize = 0;
    for (connector_ids, 0..) |id, i| {
        const connector: *c.drmModeConnector = c.drmModeGetConnector(fd, id) orelse return error.Unavailable;
        defer c.drmModeFreeConnector(connector);
        var first = false;
        var off: Off = .no;
        const described = try describe(fd, connector, i, host, &first, &off, inventory);
        if (policy == .managed_takeover) {
            if (drivenBy(fd, connector, crtcs)) |lit| {
                if (off != .no) for_off |= lit else for_others |= lit;
            } else for_others = available;
        }
        if (off == .in_settings and spare_count < spare.len) {
            spare[spare_count] = .{ .index = i, .name = connectorName(connector, i) };
            spare_count += 1;
        }
        const path = described orelse continue;
        if (count == c.MAX_HEADS) return error.Unavailable;
        if (first and primary == null) primary = count;
        paths[count] = path;
        possible[count] = c.drmModeConnectorGetPossibleCrtcs(fd, connector) & available;
        count += 1;
    }
    // The settings leave no picture at all.
    if (count == 0) {
        var displays: [c.MAX_HEADS]last_display.Display = undefined;
        for (displays[0..spare_count], spare[0..spare_count]) |*display, *known| display.* = .{ .name = std.mem.sliceTo(&known.name, 0), .on = false };
        while (last_display.choose(displays[0..spare_count], false)) |chosen| {
            // Another one is tried if this cannot be shown. No modeset so far.
            displays[chosen].broken = true;
            const i = spare[chosen].index;
            const connector: *c.drmModeConnector = c.drmModeGetConnector(fd, connector_ids[i]) orelse return error.Unavailable;
            defer c.drmModeFreeConnector(connector);
            var off: Off = .ignored;
            var first = false;
            const path = (describe(fd, connector, i, host, &first, &off, inventory) catch null) orelse continue;
            possible[0] = c.drmModeConnectorGetPossibleCrtcs(fd, connector) & available;
            if (possible[0] == 0) continue;
            paths[0] = path;
            count = 1;
            // Lit for this one, so it is no longer in the way.
            if (policy == .managed_takeover) for_others |= drivenBy(fd, connector, crtcs) orelse available;
            break;
        }
    }
    // The greeter or another session can light a display that stays off here.
    // That one is known, so it does not stand in the way of the others. Without
    // any other, leave it alone.
    const stale = if (count != 0) active & for_off & ~for_others else 0;
    active &= ~stale;
    var routing: Routing = .{ .preferred = if (policy != .idle_only) active else 0, .possible = possible };
    for (0..count) |output| {
        var seen: u32 = 0;
        if (!routing.assign(output, &seen)) return error.Unavailable;
    }
    // Never leave a previous session's scanout on an unmanaged head.
    // Refuse before any modeset if an active controller is not covered by
    // the new layout. Clearing unrelated outputs needs a separate transaction.
    if (policy == .managed_takeover) {
        for (routing.owner[0..crtcs.len], 0..) |owner, i| {
            if (active & (@as(u32, 1) << @intCast(i)) != 0 and owner == null) return error.Unavailable;
        }
    }
    // Nothing is refused from here on. A stale one that gets a new owner is
    // replaced by its modeset.
    for (crtcs, routing.owner[0..crtcs.len], 0..) |id, owner, i| {
        if (stale & (@as(u32, 1) << @intCast(i)) != 0 and owner == null and
            c.drmModeSetCrtc(fd, id, 0, 0, 0, null, 0, null) != 0) return error.Unavailable;
    }
    for (crtcs, routing.owner[0..crtcs.len], 0..) |id, owner, i| {
        const path = &paths[owner orelse continue];
        path.crtc = id;
        path.crtc_index = @intCast(i);
    }
    // Keep the matching graph indexed by connector until assignment is
    // complete. The first head owns the native taskbar and local prompt.
    if (primary) |index| std.mem.rotate(Path, paths[0 .. index + 1], index);
    return count;
}

export fn kms_discover(fd: c_int, require_idle: bool, host: *const Host, paths: *[c.MAX_HEADS]Path, inventory: ?*c.struct_kms_inventory) c_int {
    return @intCast(discover(fd, if (require_idle) .idle_only else .probe, host, paths, inventory) catch return -1);
}

// Only the libseat-enabled path calls this entry point. Read-only DRM
// discovery is not proof of authority to replace a previous scanout.
export fn kms_discover_managed(fd: c_int, host: *const Host, paths: *[c.MAX_HEADS]Path, inventory: ?*c.struct_kms_inventory) c_int {
    if (c.drmIsMaster(fd) != 1) {
        std.debug.print("KMS managed seat has no DRM master authority\n", .{});
        return -1;
    }
    return @intCast(discover(fd, .managed_takeover, host, paths, inventory) catch return -1);
}
