// Each notification owns one timer. Input-only notifications continue
// while a visible surface inhibits ordinary idle notifications.
const std = @import("std");
const c = @import("native_scene");
const isWindow = @import("native_surface_role.zig").isWindow;
const wl = @import("native_resource.zig");
const Client = wl.Client;
const Resource = wl.Resource;
const Seat = c.struct_seat;
const alloc = std.heap.c_allocator;
const ms = std.time.ns_per_ms;

const Watch = struct {
    link: c.struct_wl_list = .{},
    resource: Resource = null,
    timer: ?*c.struct_wl_event_source = null,
    deadline: u64 = 0,
    duration: u32,
    idle: bool = false,
    input_only: bool,

    fn arm(self: *Watch, now: u64) void {
        // A zero delay disarms a Wayland timer, even on a zero-timeout watch.
        const remaining = (self.deadline - now + ms - 1) / ms;
        const delay: c_int = @intCast(std.math.clamp(remaining, 1, std.math.maxInt(c_int)));
        if (c.wl_event_source_timer_update(self.timer, delay) < 0)
            c.wl_resource_post_no_memory(self.resource);
    }

    fn reset(self: *Watch, now: u64, inhibited: bool) void {
        if (self.idle) {
            c.ext_idle_notification_v1_send_resumed(self.resource);
            self.idle = false;
        }
        if (inhibited) {
            if (self.deadline != 0) _ = c.wl_event_source_timer_update(self.timer, 0);
            self.deadline = 0;
            return;
        }
        self.deadline = now + @as(u64, self.duration) * ms;
        self.arm(now);
    }

    fn expired(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Watch = @ptrCast(@alignCast(data.?));
        const now = c.frame_time_ns();
        if (self.deadline > now) {
            self.arm(now);
        } else if (self.deadline != 0 and !self.idle) {
            self.idle = true;
            c.ext_idle_notification_v1_send_idled(self.resource);
        }
        return 0;
    }

    fn gone(resource: Resource) callconv(.c) void {
        const self = wl.owner(Watch, resource).?;
        if (self.timer) |timer| _ = c.wl_event_source_remove(timer);
        c.wl_list_remove(&self.link);
        alloc.destroy(self);
    }
};

pub const Inhibitor = struct {
    link: c.struct_wl_list = .{},
    seat: *Seat,
    surface: ?*c.struct_surface,
    listener: c.struct_wl_listener = .{ .notify = surfaceGone },

    pub fn effective(self: *Inhibitor) bool {
        const surface = self.surface orelse return false;
        if (surface.base == null or surface.root == null or surface.visual.visible_outputs == 0) return false;
        return isWindow(surface.root) or surface.root.*.layer != null;
    }

    fn surfaceGone(listener: [*c]c.struct_wl_listener, _: ?*anyopaque) callconv(.c) void {
        const ptr: *c.struct_wl_listener = listener;
        const self: *Inhibitor = @fieldParentPtr("listener", ptr);
        c.wl_list_remove(&ptr.link);
        self.surface = null;
        idle_sync(self.seat);
    }

    fn gone(resource: Resource) callconv(.c) void {
        const self = wl.owner(Inhibitor, resource).?;
        if (self.surface != null) c.wl_list_remove(&self.listener.link);
        c.wl_list_remove(&self.link);
        idle_sync(self.seat);
        alloc.destroy(self);
    }
};

const Watches = wl.Iterator(Watch, "link");
pub export fn idle_activity(seat: *Seat) void {
    seat.last_input_ns = c.frame_time_ns();
    if (seat.idle_rearm_on_input) {
        seat.idle_rearm_on_input = false;
        idleChanged(seat.server);
    }
    if (seat.server.*.displays_dark or seat.server.*.displays_darkening) desktop_set_displays_dark(seat.server, false);
    if (seat.server.*.locker != null or c.wl_list_empty(&seat.watches) != 0) return;
    const now = c.frame_time_ns();
    var watches = Watches.init(&seat.watches);
    while (watches.next()) |watch| {
        if (watch.input_only or !seat.inhibited) watch.reset(now, false);
    }
}

pub export fn idle_sync(seat: *Seat) void {
    if (seat.server.*.publish == null) return;
    var inhibitors = wl.Iterator(Inhibitor, "link").init(&seat.inhibitors);
    const inhibited = seat.held_awake or while (inhibitors.next()) |inhibitor| {
        if (inhibitor.effective()) break true;
    } else false;
    const recorded = c.wl_list_empty(&seat.server.*.captures) == 0 or seat.server.*.desktop_capture_pending != null;
    if (seat.inhibited == inhibited and seat.recorded == recorded) return;
    const now = c.frame_time_ns();
    const changed = seat.inhibited != inhibited;
    seat.inhibited = inhibited;
    seat.recorded = recorded;
    // The full time again from here.
    seat.last_input_ns = now;
    idleChanged(seat.server);
    if (!changed) return;
    var watches = Watches.init(&seat.watches);
    while (watches.next()) |watch| {
        if (!watch.input_only) watch.reset(now, inhibited);
    }
}

export fn desktop_keep_awake(server: *c.struct_server, awake: bool) void {
    const seat: *Seat = server.seat orelse return;
    seat.held_awake = awake;
    idle_sync(seat);
}

export fn desktop_note_activity(server: *c.struct_server) void {
    if (@as(?*Seat, server.seat)) |seat| idle_activity(seat);
}

pub fn idleChanged(server: *c.struct_server) void {
    const host: *const c.struct_desktop_host = server.desktop_input orelse return;
    if (host.idle_changed) |notify| notify(host.context);
}

/// The displays are on again, after another session or after a change of them.
pub fn returned(server: *c.struct_server) void {
    const seat: *Seat = server.seat orelse return;
    seat.last_input_ns = c.frame_time_ns();
    idleChanged(server);
}

export fn desktop_idle_ns(server: *c.struct_server, held: *bool) u64 {
    const seat: *Seat = server.seat orelse {
        held.* = true;
        return 0;
    };
    // In front of another session, too, there is nothing to switch off.
    held.* = seat.inhibited or seat.recorded or (server.capture_suspended and !server.displays_dark);
    return c.frame_time_ns() -| seat.last_input_ns;
}

/// Still on, and waiting for a frame that is on its way.
export fn desktop_displays_darkening(server: *c.struct_server) bool {
    return server.displays_darkening;
}

export fn desktop_displays_dark(server: *c.struct_server) bool {
    return server.displays_dark or server.displays_darkening;
}

export fn desktop_set_displays_dark(server: *c.struct_server, dark: bool) void {
    if (server.set_dark) |set| set(server, dark);
}

const notification: c.struct_ext_idle_notification_v1_interface = .{ .destroy = wl.destroy_request };
fn subscribe(client: Client, manager: Resource, id: u32, duration: u32, binding: Resource, input_only: bool) void {
    const seat = wl.owner(Seat, binding).?;
    const watch = alloc.create(Watch) catch return c.wl_client_post_no_memory(client);
    watch.* = .{ .duration = duration, .input_only = input_only };
    watch.resource = wl.create_version(client, id, @intCast(c.wl_resource_get_version(manager)), &c.ext_idle_notification_v1_interface, &notification, watch, Watch.gone);
    if (watch.resource == null) return alloc.destroy(watch);
    c.wl_list_insert(&seat.watches, &watch.link);
    watch.timer = c.wl_event_loop_add_timer(c.wl_display_get_event_loop(seat.server.*.display), Watch.expired, watch) orelse
        return c.wl_client_post_no_memory(client);
    watch.reset(c.frame_time_ns(), !input_only and seat.inhibited);
}

fn observe(client: Client, manager: Resource, id: u32, duration: u32, binding: Resource) callconv(.c) void {
    subscribe(client, manager, id, duration, binding, false);
}
fn observeInput(client: Client, manager: Resource, id: u32, duration: u32, binding: Resource) callconv(.c) void {
    subscribe(client, manager, id, duration, binding, true);
}

const notifier: c.struct_ext_idle_notifier_v1_interface = .{
    .destroy = wl.destroy_request,
    .get_idle_notification = observe,
    .get_input_idle_notification = observeInput,
};
fn bindNotifier(client: Client, data: ?*anyopaque, version: u32, id: u32) callconv(.c) void {
    _ = wl.create_version(client, id, version, &c.ext_idle_notifier_v1_interface, &notifier, data, null);
}

const inhibitor_requests: c.struct_zwp_idle_inhibitor_v1_interface = .{ .destroy = wl.destroy_request };
fn inhibit(client: Client, manager: Resource, id: u32, surface: Resource) callconv(.c) void {
    const inhibitor = alloc.create(Inhibitor) catch return c.wl_client_post_no_memory(client);
    inhibitor.* = .{ .seat = wl.owner(Seat, manager).?, .surface = wl.owner(c.struct_surface, surface) };
    if (wl.create_resource(client, id, &c.zwp_idle_inhibitor_v1_interface, &inhibitor_requests, inhibitor, Inhibitor.gone) == null)
        return alloc.destroy(inhibitor);
    c.wl_list_insert(&inhibitor.seat.inhibitors, &inhibitor.link);
    c.wl_resource_add_destroy_listener(surface, &inhibitor.listener);
    idle_sync(inhibitor.seat);
}

const manager_requests: c.struct_zwp_idle_inhibit_manager_v1_interface = .{ .destroy = wl.destroy_request, .create_inhibitor = inhibit };
fn bindInhibit(client: Client, data: ?*anyopaque, _: u32, id: u32) callconv(.c) void {
    _ = wl.create_resource(client, id, &c.zwp_idle_inhibit_manager_v1_interface, &manager_requests, data, null);
}

fn capturesChanged(server: [*c]c.struct_server) callconv(.c) void {
    if (server.*.seat) |seat| idle_sync(seat);
}

pub export fn idle_init(seat: *Seat) bool {
    seat.last_input_ns = c.frame_time_ns();
    seat.server.*.captures_changed = capturesChanged;
    c.wl_list_init(&seat.watches);
    c.wl_list_init(&seat.inhibitors);
    return c.wl_global_create(seat.server.*.display, &c.ext_idle_notifier_v1_interface, 2, seat, bindNotifier) != null and
        c.wl_global_create(seat.server.*.display, &c.zwp_idle_inhibit_manager_v1_interface, 1, seat, bindInhibit) != null;
}
