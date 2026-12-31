// Only the focused surface can hold a pointer lock or confinement. A parent
// proxy lives for one activation; a managed seat enforces the region itself.
const std = @import("std");
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const trace = @import("native_relative_trace.zig");
const alloc = std.heap.c_allocator;
const Client = wl.Client;
const Resource = wl.Resource;
const Seat = c.struct_seat;
const Surface = c.struct_surface;
const Rules = c.struct_pointer_rules;
const Region = c.pixman_region32_t;
const Fixed = c.wl_fixed_t;
const unit = 256;

pub const Constraint = struct {
    seat: *Seat,
    surface: ?*Surface,
    resource: Resource = null,
    destroyed: c.struct_wl_listener = .{},
    lock: ?*c.struct_zwp_locked_pointer_v1 = null,
    confine: ?*c.struct_zwp_confined_pointer_v1 = null,
    allowed: Region = undefined,
    locked: bool,
    oneshot: bool,
    active: bool = false,

    fn detach(self: *Constraint) void {
        const surface = self.surface orelse return;
        c.wl_list_remove(&self.destroyed.link);
        surface.constraint = null;
        c.rules_drop(surface.pointer_rules);
        c.rules_drop(surface.pending_rules);
        surface.pointer_rules = null;
        surface.pending_rules = null;
        self.surface = null;
    }

    fn deactivate(self: *Constraint, notify: bool) void {
        const seat = self.seat;
        if (current(seat) != self) return;
        if (trace.allowed(seat)) trace.note(.constraint, "event=deactivate locked={d} confirmed={d} notify={d} surface={d} hover={d} focus={d}", .{
            @intFromBool(self.locked), @intFromBool(self.active), @intFromBool(notify), trace.surfaceId(self.surface), trace.surfaceId(seat.hover), trace.surfaceId(seat.focus),
        });
        seat.protocols.active = null;
        if (self.lock) |lock| c.zwp_locked_pointer_v1_destroy(lock);
        if (self.confine) |confine| c.zwp_confined_pointer_v1_destroy(confine);
        self.lock = null;
        self.confine = null;
        if (!seat.protocols.local and seat.server.*.publish != null) c.nested_flush(seat.server);
        if (!self.active) return;
        self.active = false;
        if (notify) {
            if (self.locked) c.zwp_locked_pointer_v1_send_unlocked(self.resource) else c.zwp_confined_pointer_v1_send_unconfined(self.resource);
        }
        if (self.oneshot) self.detach();
    }

    fn activated(self: *Constraint) void {
        self.active = true;
        if (trace.allowed(self.seat)) trace.note(.constraint, "event=activated locked={d} surface={d}", .{
            @intFromBool(self.locked), trace.surfaceId(self.surface),
        });
        if (self.locked) c.zwp_locked_pointer_v1_send_locked(self.resource) else c.zwp_confined_pointer_v1_send_confined(self.resource);
    }

    fn parentRegion(self: *Constraint) ?*c.struct_wl_region {
        const region = c.wl_compositor_create_region(self.seat.protocols.compositor) orelse return null;
        var count: c_int = undefined;
        const boxes = c.pixman_region32_rectangles(&self.allowed, &count);
        for (0..@intCast(count)) |i| {
            const box = boxes[i];
            c.wl_region_add(region, box.x1, box.y1, box.x2 - box.x1, box.y2 - box.y1);
        }
        return region;
    }

    fn activate(self: *Constraint) void {
        const seat = self.seat;
        const protocols = &seat.protocols;
        protocols.active = @ptrCast(self);
        if (protocols.local) return self.activated();
        const region = self.parentRegion() orelse return c.wl_resource_post_no_memory(self.resource);
        const lifetime = c.ZWP_POINTER_CONSTRAINTS_V1_LIFETIME_ONESHOT;
        if (self.locked) {
            self.lock = c.zwp_pointer_constraints_v1_lock_pointer(protocols.constraints, protocols.window, seat.pointer, region, lifetime);
            if (self.lock) |lock| _ = c.zwp_locked_pointer_v1_add_listener(lock, &lock_events, self);
        } else {
            self.confine = c.zwp_pointer_constraints_v1_confine_pointer(protocols.constraints, protocols.window, seat.pointer, region, lifetime);
            if (self.confine) |confine| _ = c.zwp_confined_pointer_v1_add_listener(confine, &confine_events, self);
        }
        c.wl_region_destroy(region);
        c.nested_flush(seat.server);
    }

    // The surface, its input region and the client's region, in layout space.
    fn updateAllowed(self: *Constraint) bool {
        const surface = self.surface.?;
        const rules: *Rules = surface.pointer_rules;
        const box = surface.visual.box;
        var region: Region = undefined;
        c.pixman_region32_init_rect(&region, 0, 0, @intCast(box.width), @intCast(box.height));
        if (surface.limited) _ = c.pixman_region32_intersect(&region, &region, &surface.input);
        if (rules.limited) _ = c.pixman_region32_intersect(&region, &region, &rules.region);
        c.pixman_region32_translate(&region, box.x, box.y);
        const changed = c.pixman_region32_equal(&region, &self.allowed) == 0;
        c.pixman_region32_fini(&self.allowed);
        self.allowed = region;
        return changed;
    }

    fn publishRegion(self: *Constraint) void {
        const seat = self.seat;
        const region = self.parentRegion() orelse return c.wl_resource_post_no_memory(self.resource);
        if (self.lock) |lock| c.zwp_locked_pointer_v1_set_region(lock, region);
        if (self.confine) |confine| c.zwp_confined_pointer_v1_set_region(confine, region);
        c.wl_region_destroy(region);
        c.wl_surface_commit(seat.protocols.window);
        c.nested_flush(seat.server);
    }

    // A queued surface update can retain an older rules object until an
    // acquire fence or parent commit is ready. Never edit a shared snapshot.
    fn edit(self: *Constraint) ?*Rules {
        const surface = self.surface orelse return null;
        const old: ?*Rules = surface.pending_rules;
        if (old) |rules| if (rules.refs == 1) return rules;
        const rules = alloc.create(Rules) catch {
            c.wl_resource_post_no_memory(self.resource);
            return null;
        };
        rules.* = .{ .refs = 1, .generation = surface.constraint_generation };
        c.pixman_region32_init(&rules.region);
        if (old) |shared| {
            rules.hint = shared.hint;
            rules.x = shared.x;
            rules.y = shared.y;
            rules.limited = shared.limited;
            if (shared.limited and c.pixman_region32_copy(&rules.region, &shared.region) == 0)
                c.wl_resource_post_no_memory(self.resource);
            c.rules_drop(shared);
        }
        surface.pending_rules = rules;
        return rules;
    }
};

fn from(data: ?*anyopaque) *Constraint {
    return @ptrCast(@alignCast(data.?));
}

pub fn current(seat: *const Seat) ?*Constraint {
    return @ptrCast(@alignCast(seat.protocols.active));
}

fn lockedEvent(data: ?*anyopaque, _: ?*c.struct_zwp_locked_pointer_v1) callconv(.c) void {
    from(data).activated();
}
fn unlockedEvent(data: ?*anyopaque, _: ?*c.struct_zwp_locked_pointer_v1) callconv(.c) void {
    const self = from(data);
    const seat = self.seat;
    const held = self.active and self.locked and current(seat) == self;
    self.deactivate(true);
    if (held and seat.server.*.publish != null) c.seat_pointer_lock_released(seat);
}
fn confinedEvent(data: ?*anyopaque, _: ?*c.struct_zwp_confined_pointer_v1) callconv(.c) void {
    from(data).activated();
}
fn unconfinedEvent(data: ?*anyopaque, _: ?*c.struct_zwp_confined_pointer_v1) callconv(.c) void {
    from(data).deactivate(true);
}
const lock_events: c.struct_zwp_locked_pointer_v1_listener = .{ .locked = lockedEvent, .unlocked = unlockedEvent };
const confine_events: c.struct_zwp_confined_pointer_v1_listener = .{ .confined = confinedEvent, .unconfined = unconfinedEvent };

pub fn contains(region: *const Region, x: Fixed, y: Fixed) bool {
    return c.pixman_region32_contains_point(region, @divFloor(x, unit), @divFloor(y, unit), null) != 0;
}

// Surface coordinates in layout space, if that point still hits the surface.
pub fn layoutPoint(surface: *Surface, sx: Fixed, sy: Fixed) ?[2]Fixed {
    const box = surface.visual.box;
    const x = @as(i64, box.x) * unit + sx;
    const y = @as(i64, box.y) * unit + sy;
    if (!c.output_contains(surface.server, @as(f64, @floatFromInt(x)) / unit, @as(f64, @floatFromInt(y)) / unit)) return null;
    const point: [2]Fixed = .{ @intCast(x), @intCast(y) };
    var local: [2]Fixed = undefined;
    return if (c.surface_local(surface, point[0], point[1], false, &local[0], &local[1])) point else null;
}

fn wantedBy(seat: *const Seat) ?*Constraint {
    if (@import("native_canvas.zig").transformed(seat.server)) return null;
    if (seat.server.*.locker != null or !seat.inside or !seat.active or seat.hover == null or seat.focus == null or
        seat.hover.*.root != seat.focus.*.root or seat.grab.target != null or seat.transfer != null or seat.touch.emulating) return null;
    return @ptrCast(@alignCast(seat.hover.*.constraint));
}

// A confirmed lock owns the stationary pointer even when another surface
// covers its anchor. Actual input/focus loss still invalidates eligibility.
export fn pointer_holds_focus(seat: *const Seat) bool {
    const constraint = current(seat) orelse return false;
    return constraint.active and constraint.locked and constraint.surface != null and wantedBy(seat) == constraint;
}

pub fn sync(seat: *Seat) void {
    const active = current(seat);
    const candidate = wantedBy(seat);
    const changed = if (candidate) |constraint| constraint.updateAllowed() else false;
    const wanted = if (candidate != null and contains(&candidate.?.allowed, seat.x, seat.y)) candidate else null;
    if (active != wanted) {
        if (active) |constraint| constraint.deactivate(true);
        if (wanted) |constraint| constraint.activate();
    } else if (active) |constraint| {
        if (changed and !seat.protocols.local) constraint.publishRegion();
    }
}

// False when the motion must not move the pointer at all.
export fn pointer_constrain(seat: *Seat, x: *Fixed, y: *Fixed) bool {
    const constraint = current(seat) orelse return true;
    if (!constraint.active) return true;
    if (constraint.locked) return false;
    if (contains(&constraint.allowed, x.*, y.*)) return true;
    var box: c.pixman_box32_t = undefined;
    if (c.pixman_region32_contains_point(&constraint.allowed, c.wl_fixed_to_int(seat.x), c.wl_fixed_to_int(seat.y), &box) == 0) return false;
    x.* = @max(c.wl_fixed_from_int(box.x1), @min(x.*, c.wl_fixed_from_int(box.x2) - 1));
    y.* = @max(c.wl_fixed_from_int(box.y1), @min(y.*, c.wl_fixed_from_int(box.y2) - 1));
    return true;
}

fn hintPoint(self: *Constraint) ?[2]Fixed {
    const surface = self.surface orelse return null;
    if (!self.active or !self.locked or self.seat.server.*.publish == null) return null;
    const rules: *Rules = surface.pointer_rules;
    return if (rules.hint) layoutPoint(surface, rules.x, rules.y) else null;
}

fn gone(resource: Resource) callconv(.c) void {
    const self = wl.owner(Constraint, resource).?;
    const seat = self.seat;
    const held = self.active and self.locked and current(seat) == self;
    const hint = hintPoint(self);
    if (trace.allowed(seat)) trace.note(.constraint, "event=constraint_destroy locked={d} confirmed={d} committed_hint={d} surface={d}", .{
        @intFromBool(self.locked), @intFromBool(self.active), @intFromBool(hint != null), trace.surfaceId(self.surface),
    });
    if (hint) |point| if (self.lock) |lock| {
        c.zwp_locked_pointer_v1_set_cursor_position_hint(lock, point[0], point[1]);
        c.wl_surface_commit(seat.protocols.window);
    };
    self.deactivate(false);
    self.detach();
    c.pixman_region32_fini(&self.allowed);
    alloc.destroy(self);
    if (hint) |point| {
        if (seat.protocols.local) {
            c.seat_motion(seat, null, 0, point[0], point[1]);
            @import("native_repaint_origin.zig").emit(seat.server, .pointer_constraints_gone);
            return;
        }
    }
    if (held and seat.server.*.publish != null) {
        // A parent cursor hint may not produce an absolute motion report.
        // Repick after retirement before another relative sample is sent.
        c.seat_pointer_lock_released(seat);
    }
}

fn surfaceGone(listener: [*c]c.struct_wl_listener, _: ?*anyopaque) callconv(.c) void {
    const destroyed: *c.struct_wl_listener = listener;
    const self: *Constraint = @fieldParentPtr("destroyed", destroyed);
    if (trace.allowed(self.seat)) trace.note(.constraint, "event=surface_destroy surface={d}", .{trace.surfaceId(self.surface)});
    self.deactivate(true);
    self.detach();
}

fn setHint(_: Client, resource: Resource, x: Fixed, y: Fixed) callconv(.c) void {
    const self = wl.owner(Constraint, resource).?;
    const rules = self.edit() orelse return;
    if (trace.allowed(self.seat)) trace.note(.constraint, "event=hint surface={d} x256={d} y256={d}", .{
        trace.surfaceId(self.surface), x, y,
    });
    rules.hint = true;
    rules.x = x;
    rules.y = y;
}

fn setRegion(client: Client, resource: Resource, value: Resource) callconv(.c) void {
    const rules = wl.owner(Constraint, resource).?.edit() orelse return;
    rules.limited = value != null;
    if (value != null and c.pixman_region32_copy(&rules.region, wl.owner(Region, value)) == 0) c.wl_client_post_no_memory(client);
}

const lock_requests: c.struct_zwp_locked_pointer_v1_interface = .{
    .destroy = wl.destroy_request,
    .set_region = setRegion,
    .set_cursor_position_hint = setHint,
};
const confine_requests: c.struct_zwp_confined_pointer_v1_interface = .{ .destroy = wl.destroy_request, .set_region = setRegion };

fn constrain(client: Client, manager: Resource, id: u32, base: Resource, pointer: Resource, value: Resource, lifetime: u32, lock: bool) void {
    const surface = wl.owner(Surface, base).?;
    if (surface.constraint != null)
        return c.wl_resource_post_error(manager, c.ZWP_POINTER_CONSTRAINTS_V1_ERROR_ALREADY_CONSTRAINED, "pointer already constrained");
    const self = alloc.create(Constraint) catch return c.wl_client_post_no_memory(client);
    self.* = .{
        .seat = wl.owner(Seat, pointer).?,
        .surface = surface,
        .locked = lock,
        .oneshot = lifetime == c.ZWP_POINTER_CONSTRAINTS_V1_LIFETIME_ONESHOT,
    };
    c.pixman_region32_init(&self.allowed);
    self.resource = if (lock)
        wl.create_resource(client, id, &c.zwp_locked_pointer_v1_interface, &lock_requests, self, gone)
    else
        wl.create_resource(client, id, &c.zwp_confined_pointer_v1_interface, &confine_requests, self, gone);
    if (self.resource == null) return alloc.destroy(self);
    if (trace.allowed(self.seat)) trace.note(.constraint, "event=request locked={d} surface={d} hover={d} focus={d}", .{
        @intFromBool(lock), trace.surfaceId(surface), trace.surfaceId(self.seat.hover), trace.surfaceId(self.seat.focus),
    });
    self.destroyed.notify = surfaceGone;
    c.wl_resource_add_destroy_listener(base, &self.destroyed);
    surface.constraint_generation += 1;
    surface.constraint = @ptrCast(self);
    setRegion(client, self.resource, value);
    if (surface.pending_rules == null) return self.detach();
    surface.pointer_rules = c.rules_ref(surface.pending_rules);
    c.pointer_sync(self.seat);
}

fn lockPointer(client: Client, manager: Resource, id: u32, base: Resource, pointer: Resource, value: Resource, lifetime: u32) callconv(.c) void {
    constrain(client, manager, id, base, pointer, value, lifetime, true);
}

fn confinePointer(client: Client, manager: Resource, id: u32, base: Resource, pointer: Resource, value: Resource, lifetime: u32) callconv(.c) void {
    constrain(client, manager, id, base, pointer, value, lifetime, false);
}

const manager_requests: c.struct_zwp_pointer_constraints_v1_interface = .{
    .destroy = wl.destroy_request,
    .lock_pointer = lockPointer,
    .confine_pointer = confinePointer,
};

pub fn bind(client: Client, data: ?*anyopaque, _: u32, id: u32) callconv(.c) void {
    _ = wl.create_resource(client, id, &c.zwp_pointer_constraints_v1_interface, &manager_requests, data, null);
}
