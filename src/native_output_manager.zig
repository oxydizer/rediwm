//! wlr-output-management-v1: wlr-randr, kanshi, nwg-displays. They see every
//! connected display and change them the way Settings does, checked and saved
//! by the desktop host (`native_output_change.zig`), by Classic's rules
//! (`output_management.zig`). Who may bind it is `global_filter.zig`'s decision.
const std = @import("std");
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const alloc = std.heap.c_allocator;
const Client = wl.Client;
const Resource = wl.Resource;
const Server = c.struct_server;
const Info = c.struct_desktop_output_info;
const Wanted = c.struct_desktop_output_change;
const version = 4;

const Manager = struct {
    resource: Resource = null,
    link: c.struct_wl_list = .{},
    heads: [c.MAX_HEADS]?*Head = @splat(null),

    fn announce(self: *Manager, info: *const Info) void {
        const slot = for (&self.heads) |*slot| {
            if (slot.* == null) break slot;
        } else return;
        const client = c.wl_resource_get_client(self.resource);
        const head = alloc.create(Head) catch return c.wl_client_post_no_memory(client);
        head.* = .{ .manager = self, .name = info.name };
        head.resource = wl.create_version(client, 0, @intCast(c.wl_resource_get_version(self.resource)), &c.zwlr_output_head_v1_interface, &head_requests, head, headGone);
        if (head.resource == null) return alloc.destroy(head);
        slot.* = head;
        c.zwlr_output_manager_v1_send_head(self.resource, head.resource);
        head.describe(info);
        head.sendModes(info);
        head.sendState(info, null);
    }

    fn find(self: *Manager, name: *const [48]u8) ?*?*Head {
        for (&self.heads) |*slot| if (slot.*) |head| if (c.strcmp(&head.name, name) == 0) return slot;
        return null;
    }
};

const Mode = struct { head: ?*Head, width: i32, height: i32, refresh: i32 };

/// Lives as long as the display and its manager, also after a client had
/// enough of it: it would be announced again otherwise.
const Head = struct {
    manager: *Manager,
    name: [48]u8,
    resource: Resource = null,
    modes: std.ArrayList(Resource) = .empty,

    fn atLeast(self: *const Head, since: c_int) bool {
        return c.wl_resource_get_version(self.resource) >= since;
    }

    fn describe(self: *Head, info: *const Info) void {
        const resource = self.resource;
        var buffer: [256]u8 = undefined;
        const serial = textOf(&info.serial);
        const description = std.fmt.bufPrintSentinel(&buffer, "{s} {s}{s}{s} ({s})", .{
            if (info.make[0] != 0) textOf(&info.make) else "Unknown",
            if (info.model[0] != 0) textOf(&info.model) else "Unknown",
            if (serial.len != 0) " " else "",
            serial,
            textOf(&info.name),
        }, 0) catch unreachable; // the fields are much shorter
        c.zwlr_output_head_v1_send_name(resource, &info.name);
        c.zwlr_output_head_v1_send_description(resource, description.ptr);
        if (info.physical_width > 0 and info.physical_height > 0)
            c.zwlr_output_head_v1_send_physical_size(resource, info.physical_width, info.physical_height);
        if (!self.atLeast(c.ZWLR_OUTPUT_HEAD_V1_MAKE_SINCE_VERSION)) return;
        if (info.make[0] != 0) c.zwlr_output_head_v1_send_make(resource, &info.make);
        if (info.model[0] != 0) c.zwlr_output_head_v1_send_model(resource, &info.model);
        if (info.serial[0] != 0) c.zwlr_output_head_v1_send_serial_number(resource, &info.serial);
    }

    fn addMode(self: *Head, width: i32, height: i32, refresh: i32, preferred: bool) void {
        const client = c.wl_resource_get_client(self.resource);
        const mode = alloc.create(Mode) catch return c.wl_client_post_no_memory(client);
        mode.* = .{ .head = self, .width = width, .height = height, .refresh = refresh };
        const resource = wl.create_version(client, 0, @min(3, @as(u32, @intCast(c.wl_resource_get_version(self.resource)))), &c.zwlr_output_mode_v1_interface, &mode_requests, mode, modeGone);
        if (resource == null) return alloc.destroy(mode);
        self.modes.append(alloc, resource) catch {
            mode.head = null;
            return c.wl_client_post_no_memory(client);
        };
        c.zwlr_output_head_v1_send_mode(self.resource, resource);
        c.zwlr_output_mode_v1_send_size(resource, width, height);
        if (refresh > 0) c.zwlr_output_mode_v1_send_refresh(resource, refresh);
        if (preferred) c.zwlr_output_mode_v1_send_preferred(resource);
    }

    fn sendModes(self: *Head, info: *const Info) void {
        for (info.modes[0..info.mode_count], 0..) |mode, i| self.addMode(mode.width, mode.height, mode.refresh_mhz, info.has_preferred and i == info.preferred_mode);
        if (info.enabled and self.current(info) == null) self.addMode(info.width, info.height, info.refresh_mhz, false);
    }

    fn current(self: *Head, info: *const Info) ?Resource {
        for (self.modes.items) |resource| {
            const mode = wl.owner(Mode, resource) orelse continue;
            if (mode.width == info.width and mode.height == info.height and mode.refresh == info.refresh_mhz) return resource;
        }
        return null;
    }

    /// All of it, or what differs from `old`.
    fn sendState(self: *Head, info: *const Info, old: ?*const Info) void {
        const resource = self.resource;
        const fresh = old == null or !old.?.enabled;
        if (old == null or old.?.enabled != info.enabled) c.zwlr_output_head_v1_send_enabled(resource, @intFromBool(info.enabled));
        if (!info.enabled) return;
        if (fresh or !sameMode(old.?, info) or !sameModes(old.?, info)) {
            if (self.current(info) == null) self.addMode(info.width, info.height, info.refresh_mhz, false);
            if (self.current(info)) |mode| c.zwlr_output_head_v1_send_current_mode(resource, mode);
        }
        if (fresh or old.?.x != info.x or old.?.y != info.y) c.zwlr_output_head_v1_send_position(resource, info.x, info.y);
        if (fresh or old.?.transform != info.transform) c.zwlr_output_head_v1_send_transform(resource, @intCast(info.transform));
        if (fresh or old.?.scale != info.scale) c.zwlr_output_head_v1_send_scale(resource, c.wl_fixed_from_double(scaleOf(info)));
        // Clint drives no display with a variable rate yet.
        if (fresh and self.atLeast(c.ZWLR_OUTPUT_HEAD_V1_ADAPTIVE_SYNC_SINCE_VERSION))
            c.zwlr_output_head_v1_send_adaptive_sync(resource, c.ZWLR_OUTPUT_HEAD_V1_ADAPTIVE_SYNC_STATE_DISABLED);
    }

    fn update(self: *Head, info: *const Info, old: *const Info) void {
        if (self.resource == null) return;
        if (!sameModes(old, info)) {
            self.dropModes();
            self.sendModes(info);
        }
        self.sendState(info, old);
    }

    fn dropModes(self: *Head) void {
        // Finished modes go when their client lets go of them.
        for (self.modes.items) |resource| {
            wl.owner(Mode, resource).?.head = null;
            c.zwlr_output_mode_v1_send_finished(resource);
        }
        self.modes.clearRetainingCapacity();
    }

    /// The display is gone, or with `quiet` its manager.
    fn finish(self: *Head, quiet: bool) void {
        if (self.resource != null) {
            if (!quiet) self.dropModes();
            for (self.modes.items) |resource| wl.owner(Mode, resource).?.head = null;
            if (!quiet) c.zwlr_output_head_v1_send_finished(self.resource);
            c.wl_resource_set_user_data(self.resource, null);
        }
        self.modes.deinit(alloc);
        alloc.destroy(self);
    }
};

fn textOf(field: []const u8) []const u8 {
    return std.mem.sliceTo(field, 0);
}

fn scaleOf(info: *const Info) f64 {
    return if (info.scale == 0) 1 else @as(f64, @floatFromInt(info.scale)) / c.SCALE_UNIT;
}

fn sameMode(a: *const Info, b: *const Info) bool {
    return a.width == b.width and a.height == b.height and a.refresh_mhz == b.refresh_mhz;
}

fn sameModes(a: *const Info, b: *const Info) bool {
    if (a.mode_count != b.mode_count or a.has_preferred != b.has_preferred or a.preferred_mode != b.preferred_mode) return false;
    for (a.modes[0..a.mode_count], b.modes[0..b.mode_count]) |first, second| if (!std.meta.eql(first, second)) return false;
    return true;
}

fn sameDisplay(a: *const Info, b: *const Info) bool {
    inline for (.{ "name", "make", "model", "serial" }) |field| if (c.strcmp(&@field(a, field), &@field(b, field)) != 0) return false;
    return a.physical_width == b.physical_width and a.physical_height == b.physical_height;
}

fn sameState(a: *const Info, b: *const Info) bool {
    if (a.enabled != b.enabled or !sameModes(a, b)) return false;
    return !a.enabled or (sameMode(a, b) and a.x == b.x and a.y == b.y and a.transform == b.transform and a.scale == b.scale);
}

/// What every client knows. There is one server in a process.
var known: struct {
    server: ?*Server = null,
    managers: c.struct_wl_list = .{},
    outputs: [c.MAX_HEADS]Info = undefined,
    count: usize = 0,
    serial: u32 = 0,
    idle: ?*c.struct_wl_event_source = null,
    waiting: ?*Configuration = null,
    ticket: u64 = 0,
} = .{};

const Managers = wl.Iterator(Manager, "link");

fn infoOf(outputs: []const Info, name: *const [48]u8) ?*const Info {
    for (outputs) |*info| if (c.strcmp(&info.name, name) == 0) return info;
    return null;
}

fn publish(server: *Server) void {
    var fresh: [c.MAX_HEADS]Info = undefined;
    const count = @min(c.desktop_outputs(server, &fresh, fresh.len), fresh.len);
    const now = fresh[0..count];
    // Another session is in front, or a mode is being set: they will be back.
    if (now.len != 0) for (now) |*info| {
        if (info.enabled) break;
    } else return;
    const before = known.outputs[0..known.count];
    const same = now.len == before.len and for (now) |*info| {
        const old = infoOf(before, &info.name) orelse break false;
        if (!sameDisplay(old, info) or !sameState(old, info)) break false;
    } else true;
    if (same) return;
    known.serial = c.wl_display_next_serial(server.display);
    var managers = Managers.init(&known.managers);
    while (managers.next()) |manager| {
        for (before) |*old| {
            const info = infoOf(now, &old.name);
            if (info != null and sameDisplay(old, info.?)) continue;
            const slot = manager.find(&old.name) orelse continue;
            slot.*.?.finish(false);
            slot.* = null;
        }
        for (now) |*info| {
            const slot = manager.find(&info.name) orelse {
                manager.announce(info);
                continue;
            };
            slot.*.?.update(info, infoOf(before, &info.name).?);
        }
        c.zwlr_output_manager_v1_send_done(manager.resource, known.serial);
    }
    known.outputs = fresh;
    known.count = count;
}

fn publishIdle(data: ?*anyopaque) callconv(.c) void {
    known.idle = null;
    publish(@ptrCast(@alignCast(data.?)));
}

/// Something about a display may have changed. The layout is complete once the
/// current dispatch is over.
pub export fn output_manager_changed(server: *Server) void {
    if (known.server != server or known.idle != null or c.wl_list_empty(&known.managers) != 0) return;
    known.idle = c.wl_event_loop_add_idle(c.wl_display_get_event_loop(server.display), publishIdle, server);
}

fn modeGone(resource: Resource) callconv(.c) void {
    const mode = wl.owner(Mode, resource).?;
    if (mode.head) |head| for (head.modes.items, 0..) |entry, i| if (entry == resource) {
        _ = head.modes.orderedRemove(i);
        break;
    };
    alloc.destroy(mode);
}

fn headGone(resource: Resource) callconv(.c) void {
    const head = wl.owner(Head, resource) orelse return;
    head.resource = null;
    for (head.modes.items) |mode| wl.owner(Mode, mode).?.head = null;
    head.modes.clearRetainingCapacity();
}

const mode_requests: c.struct_zwlr_output_mode_v1_interface = .{ .release = wl.destroy_request };
const head_requests: c.struct_zwlr_output_head_v1_interface = .{ .release = wl.destroy_request };

const Configuration = struct {
    resource: Resource,
    serial: u32,
    used: bool = false,
    changes: [c.MAX_HEADS]Wanted = undefined,
    heads: [c.MAX_HEADS]Resource = @splat(null),
    count: usize = 0,

    /// Null after a protocol error, or for a display that is gone.
    fn add(self: *Configuration, head_resource: Resource, enabled: bool) ?usize {
        const head = wl.owner(Head, head_resource) orelse return null;
        for (self.changes[0..self.count]) |*change| if (c.strcmp(&change.name, &head.name) == 0) {
            c.wl_resource_post_error(self.resource, c.ZWLR_OUTPUT_CONFIGURATION_V1_ERROR_ALREADY_CONFIGURED_HEAD, "head has already been configured");
            return null;
        };
        if (self.count == self.changes.len) return null;
        self.changes[self.count] = std.mem.zeroes(Wanted);
        self.changes[self.count].name = head.name;
        self.changes[self.count].enabled = enabled;
        self.count += 1;
        return self.count - 1;
    }

    fn answer(self: *Configuration, success: bool) void {
        if (self.resource == null) return;
        if (success) c.zwlr_output_configuration_v1_send_succeeded(self.resource) else c.zwlr_output_configuration_v1_send_failed(self.resource);
    }

    fn release(self: *Configuration) void {
        for (self.heads[0..self.count]) |head| if (head != null) {
            const wanted = wl.owner(Change, head).?;
            wanted.configuration = null;
        };
    }
};

const Change = struct { configuration: ?*Configuration, index: usize };

/// Null once the configuration was used, and for a display that is gone.
fn changeOf(resource: Resource) ?*Wanted {
    const change = wl.owner(Change, resource) orelse return null;
    const configuration = change.configuration orelse return null;
    return if (configuration.used) null else &configuration.changes[change.index];
}

fn setMode(_: Client, resource: Resource, mode_resource: Resource) callconv(.c) void {
    const wanted = changeOf(resource) orelse return;
    const mode = wl.owner(Mode, mode_resource).?;
    // A mode of before, which its display no longer has: the host refuses it.
    if (mode.head) |head| if (c.strcmp(&head.name, &wanted.name) != 0)
        return c.wl_resource_post_error(resource, c.ZWLR_OUTPUT_CONFIGURATION_HEAD_V1_ERROR_INVALID_MODE, "mode doesn't belong to head");
    wanted.has_mode = true;
    wanted.mode = .{ .width = mode.width, .height = mode.height, .refresh_mhz = mode.refresh };
}

fn setCustomMode(_: Client, resource: Resource, width: i32, height: i32, refresh: i32) callconv(.c) void {
    const wanted = changeOf(resource) orelse return;
    if (width <= 0 or height <= 0 or refresh < 0)
        return c.wl_resource_post_error(resource, c.ZWLR_OUTPUT_CONFIGURATION_HEAD_V1_ERROR_INVALID_CUSTOM_MODE, "invalid custom mode");
    wanted.has_mode = true;
    wanted.mode = .{ .width = width, .height = height, .refresh_mhz = refresh };
}

fn setPosition(_: Client, resource: Resource, x: i32, y: i32) callconv(.c) void {
    const wanted = changeOf(resource) orelse return;
    wanted.has_position = true;
    wanted.x = x;
    wanted.y = y;
}

fn setTransform(_: Client, resource: Resource, transform: i32) callconv(.c) void {
    const wanted = changeOf(resource) orelse return;
    if (transform < 0 or transform > c.WL_OUTPUT_TRANSFORM_FLIPPED_270)
        return c.wl_resource_post_error(resource, c.ZWLR_OUTPUT_CONFIGURATION_HEAD_V1_ERROR_INVALID_TRANSFORM, "invalid transform");
    wanted.has_transform = true;
    wanted.transform = @intCast(transform);
}

fn setScale(_: Client, resource: Resource, scale: c.wl_fixed_t) callconv(.c) void {
    const wanted = changeOf(resource) orelse return;
    if (scale <= 0) return c.wl_resource_post_error(resource, c.ZWLR_OUTPUT_CONFIGURATION_HEAD_V1_ERROR_INVALID_SCALE, "invalid scale");
    wanted.has_scale = true;
    wanted.scale = c.wl_fixed_to_double(scale);
}

fn setAdaptiveSync(_: Client, resource: Resource, state: u32) callconv(.c) void {
    const wanted = changeOf(resource) orelse return;
    if (state > c.ZWLR_OUTPUT_HEAD_V1_ADAPTIVE_SYNC_STATE_ENABLED)
        return c.wl_resource_post_error(resource, c.ZWLR_OUTPUT_CONFIGURATION_HEAD_V1_ERROR_INVALID_ADAPTIVE_SYNC_STATE, "invalid adaptive sync state");
    wanted.has_adaptive_sync = true;
    wanted.adaptive_sync = state == c.ZWLR_OUTPUT_HEAD_V1_ADAPTIVE_SYNC_STATE_ENABLED;
}

const change_requests: c.struct_zwlr_output_configuration_head_v1_interface = .{
    .set_mode = setMode,
    .set_custom_mode = setCustomMode,
    .set_position = setPosition,
    .set_transform = setTransform,
    .set_scale = setScale,
    .set_adaptive_sync = setAdaptiveSync,
};

fn changeGone(resource: Resource) callconv(.c) void {
    const change = wl.owner(Change, resource).?;
    if (change.configuration) |configuration| configuration.heads[change.index] = null;
    alloc.destroy(change);
}

/// Null and a protocol error if it was applied or tested before.
fn unused(resource: Resource) ?*Configuration {
    const configuration = wl.owner(Configuration, resource);
    if (configuration) |found| if (!found.used) return found;
    c.wl_resource_post_error(resource, c.ZWLR_OUTPUT_CONFIGURATION_V1_ERROR_ALREADY_USED, "configuration object has already been used");
    return null;
}

fn enableHead(client: Client, resource: Resource, id: u32, head: Resource) callconv(.c) void {
    const configuration = unused(resource) orelse return;
    const gone = wl.owner(Head, head) == null;
    const index = configuration.add(head, true);
    if (index == null and !gone) return;
    const change = alloc.create(Change) catch return c.wl_client_post_no_memory(client);
    change.* = .{ .configuration = if (index != null) configuration else null, .index = index orelse 0 };
    const created = wl.create_version(client, id, @intCast(c.wl_resource_get_version(resource)), &c.zwlr_output_configuration_head_v1_interface, &change_requests, change, changeGone);
    if (created == null) return alloc.destroy(change);
    if (index) |at| configuration.heads[at] = created;
}

fn disableHead(_: Client, resource: Resource, head: Resource) callconv(.c) void {
    const configuration = unused(resource) orelse return;
    _ = configuration.add(head, false);
}

fn submit(resource: Resource, testing: bool) void {
    const configuration = unused(resource) orelse return;
    configuration.used = true;
    configuration.release();
    // The displays changed since the client looked. It gets the news with the
    // next `done` and may try again.
    if (configuration.serial != known.serial) return c.zwlr_output_configuration_v1_send_cancelled(resource);
    const server = known.server.?;
    const host = server.desktop_input;
    if (host == null or host.*.change_outputs == null or known.waiting != null) return configuration.answer(false);
    known.ticket += 1;
    if (!testing) known.waiting = configuration;
    const accepted = host.*.change_outputs.?(host.*.context, &configuration.changes, configuration.count, testing, known.ticket);
    if (!testing and accepted) return; // desktop_outputs_changed answers, or has
    if (!testing) known.waiting = null;
    configuration.answer(accepted);
}

fn apply(_: Client, resource: Resource) callconv(.c) void {
    submit(resource, false);
}

fn testOnly(_: Client, resource: Resource) callconv(.c) void {
    submit(resource, true);
}

/// The host is done with a change it accepted.
pub export fn desktop_outputs_changed(server: *Server, ticket: u64, success: bool) void {
    if (ticket != known.ticket) return;
    const configuration = known.waiting orelse return;
    known.waiting = null;
    configuration.answer(success);
    if (configuration.resource == null) alloc.destroy(configuration);
    output_manager_changed(server);
}

const configuration_requests: c.struct_zwlr_output_configuration_v1_interface = .{
    .enable_head = enableHead,
    .disable_head = disableHead,
    .apply = apply,
    .@"test" = testOnly,
    .destroy = wl.destroy_request,
};

fn configurationGone(resource: Resource) callconv(.c) void {
    const configuration = wl.owner(Configuration, resource).?;
    configuration.release();
    configuration.resource = null;
    // The displays change all the same; its answer finds nobody.
    if (known.waiting != configuration) alloc.destroy(configuration);
}

fn createConfiguration(client: Client, manager: Resource, id: u32, serial: u32) callconv(.c) void {
    const configuration = alloc.create(Configuration) catch return c.wl_client_post_no_memory(client);
    configuration.* = .{ .resource = null, .serial = serial };
    configuration.resource = wl.create_version(client, id, @intCast(c.wl_resource_get_version(manager)), &c.zwlr_output_configuration_v1_interface, &configuration_requests, configuration, configurationGone);
    if (configuration.resource == null) alloc.destroy(configuration);
}

fn stop(_: Client, resource: Resource) callconv(.c) void {
    c.zwlr_output_manager_v1_send_finished(resource);
    c.wl_resource_destroy(resource);
}

const manager_requests: c.struct_zwlr_output_manager_v1_interface = .{ .create_configuration = createConfiguration, .stop = stop };

fn managerGone(resource: Resource) callconv(.c) void {
    const manager = wl.owner(Manager, resource).?;
    for (manager.heads) |entry| if (entry) |head| head.finish(true);
    c.wl_list_remove(&manager.link);
    alloc.destroy(manager);
}

fn bind(client: Client, data: ?*anyopaque, wanted: u32, id: u32) callconv(.c) void {
    const server: *Server = @ptrCast(@alignCast(data.?));
    // Nobody listened, so what is known may be old.
    publish(server);
    const manager = alloc.create(Manager) catch return c.wl_client_post_no_memory(client);
    manager.* = .{};
    manager.resource = wl.create_version(client, id, wanted, &c.zwlr_output_manager_v1_interface, &manager_requests, manager, managerGone);
    if (manager.resource == null) return alloc.destroy(manager);
    c.wl_list_insert(&known.managers, &manager.link);
    for (known.outputs[0..known.count]) |*info| manager.announce(info);
    c.zwlr_output_manager_v1_send_done(manager.resource, known.serial);
}

pub export fn output_manager_init(server: *Server) bool {
    known = .{ .server = server };
    c.wl_list_init(&known.managers);
    return c.wl_global_create(server.display, &c.zwlr_output_manager_v1_interface, version, server, bind) != null;
}
