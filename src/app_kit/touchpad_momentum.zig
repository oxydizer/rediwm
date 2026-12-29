//! Opt-in client-side momentum for explicitly negotiated native physical
//! finger events. An app provides its own viewport identity and observed
//! displacement; never inject a generic axis into an application.
const std = @import("std");
const log = std.log.scoped(.client_touchpad);

pub const Api = struct {
    library: std.DynLib,
    state: *anyopaque,
    destroy: *const fn (*anyopaque) callconv(.c) void,
    reset: *const fn (*anyopaque) callconv(.c) void,
    observe: *const fn (*anyopaque, u64, f64, f64) callconv(.c) void,
    end: *const fn (*anyopaque, u64) callconv(.c) c_int,
    tick: *const fn (*anyopaque, u64, *f64, *f64) callconv(.c) c_int,

    pub fn open(path: []const u8) !Api {
        if (path.len == 0 or path[0] != '/') return error.AbsolutePathRequired;
        var library = try std.DynLib.open(path);
        errdefer library.close();
        const abi = library.lookup(*const fn () callconv(.c) u32, "rediwm_tpp_abi") orelse return error.MissingSymbol;
        if (abi() != 1) return error.UnsupportedAbi;
        const create = library.lookup(*const fn () callconv(.c) ?*anyopaque, "rediwm_tpp_create") orelse return error.MissingSymbol;
        const destroy = library.lookup(@FieldType(Api, "destroy"), "rediwm_tpp_destroy") orelse return error.MissingSymbol;
        const reset = library.lookup(@FieldType(Api, "reset"), "rediwm_tpp_reset") orelse return error.MissingSymbol;
        const observe = library.lookup(@FieldType(Api, "observe"), "rediwm_tpp_observe") orelse return error.MissingSymbol;
        const end = library.lookup(@FieldType(Api, "end"), "rediwm_tpp_end") orelse return error.MissingSymbol;
        const tick = library.lookup(@FieldType(Api, "tick"), "rediwm_tpp_tick") orelse return error.MissingSymbol;
        return .{ .library = library, .state = create() orelse return error.CreateFailed, .destroy = destroy, .reset = reset, .observe = observe, .end = end, .tick = tick };
    }

    pub fn deinit(self: *Api) void {
        self.destroy(self.state);
        self.library.close();
    }
};

/// The ABI supplies its final delta even when a tick ends. Reject non-finite
/// or implausible output rather than narrowing it into a widget coordinate.
pub fn validTick(status: c_int, dx: f64, dy: f64) bool {
    return (status == 0 or status == 1) and std.math.isFinite(dx) and std.math.isFinite(dy) and dx == 0 and @abs(dy) <= 4096;
}

pub const Scope = struct {
    viewport: usize,
    generation: u64,
    x: f64,
    y: f64,
    offset: f32,

    pub fn matches(a: Scope, b: Scope) bool {
        return std.meta.eql(a, b);
    }

    fn sameView(a: Scope, b: Scope) bool {
        var copy = a;
        copy.offset = b.offset;
        return copy.matches(b);
    }
};

pub const Sample = struct { before: Scope, after: Scope };

/// Only the explicitly negotiated physical native path uses libinput's
/// monotonic time. Unwrap its low 32-bit milliseconds near the local clock;
/// do not treat future or stale events as fresh samples.
pub fn eventTimeNs(now_ns: u64, wire_ms: u32) ?u64 {
    if (now_ns == 0) return null;
    const now_ms = now_ns / std.time.ns_per_ms;
    const age: u32 = @as(u32, @truncate(now_ms)) -% wire_ms;
    if (age > 80 or age > now_ms) return null;
    const result = (now_ms - age) * std.time.ns_per_ms;
    return if (result != 0) result else null;
}

pub const Gesture = struct {
    const Source = enum { none, finger, other };

    source: Source = .none,
    axes: u2 = 0,
    stops: u2 = 0,
    blocked: bool = false,
    scope: ?Scope = null,
    pending: f64 = 0,
    coast: bool = false,
    next_ns: u64 = 0,
    deadline_ns: u64 = 0,
    last_event_ns: u64 = 0,

    const tick_ns = 16 * std.time.ns_per_ms;
    const max_coast_ns = 4 * std.time.ns_per_s;

    /// Revocation keeps contact occupancy until physical stops arrive.
    /// Missing stops (e.g. on focus loss) conservatively block the next
    /// unfinished sequence rather than letting its tail launch a new coast.
    pub fn interrupt(self: *Gesture, api: anytype) void {
        if (self.scope != null or self.coast) api.reset(api.state);
        self.scope = null;
        self.pending = 0;
        self.coast = false;
        self.next_ns = 0;
        self.deadline_ns = 0;
        self.last_event_ns = 0;
        if (self.axes != 0) self.blocked = true;
    }

    pub fn axisSource(self: *Gesture, api: anytype, finger: bool) void {
        if (!finger) self.interrupt(api);
        self.source = if (finger) .finger else .other;
    }

    pub fn axis(self: *Gesture, api: anytype, horizontal: bool, delta: f64, sample: ?Sample) void {
        if (self.source != .finger) {
            self.interrupt(api);
            return;
        }
        if (delta == 0) return;
        if (self.axes == 0) self.interrupt(api);
        self.axes |= if (horizontal) @as(u2, 2) else @as(u2, 1);
        if (horizontal or self.blocked or !std.math.isFinite(delta)) {
            self.interrupt(api);
            return;
        }
        const observed = sample orelse {
            self.interrupt(api);
            return;
        };
        const moved = @as(f64, observed.after.offset) - @as(f64, observed.before.offset);
        if (!observed.before.sameView(observed.after) or !std.math.isFinite(moved) or
            moved == 0 or @abs(moved) > @abs(delta) + 0.01 or moved * delta <= 0 or
            (self.scope != null and !self.scope.?.matches(observed.before)))
        {
            self.interrupt(api);
            return;
        }
        self.scope = observed.after;
        self.pending += moved;
    }

    pub fn stop(self: *Gesture, api: anytype, horizontal: bool) void {
        if (self.source != .finger) {
            self.interrupt(api);
            return;
        }
        self.stops |= if (horizontal) @as(u2, 2) else @as(u2, 1);
    }

    pub fn frame(self: *Gesture, api: anytype, now_ns: u64, current: ?Scope) void {
        defer {
            self.source = .none;
            self.stops = 0;
            self.pending = 0;
        }
        if (self.axes == 0) return;
        if (self.source != .finger or now_ns == 0 or now_ns < self.last_event_ns or
            (self.scope != null and (current == null or !current.?.matches(self.scope.?))))
            self.interrupt(api);
        if (!self.blocked and self.scope != null and self.pending != 0) {
            api.observe(api.state, now_ns, 0, self.pending);
            self.last_event_ns = now_ns;
        }

        const before = self.axes;
        self.axes &= ~self.stops;
        if (self.axes != 0) return;
        const admitted = !self.blocked and self.scope != null and before == 1 and self.stops & 1 != 0;
        self.blocked = false;
        if (admitted and api.end(api.state, now_ns) == 1) {
            self.coast = true;
            self.next_ns = now_ns +| tick_ns;
            self.deadline_ns = now_ns +| max_coast_ns;
        } else self.interrupt(api);
    }

    pub fn timeoutMs(self: *const Gesture, now_ns: u64) ?i64 {
        if (!self.coast) return null;
        const remaining = self.next_ns -| now_ns;
        return @intCast((remaining +| (std.time.ns_per_ms - 1)) / std.time.ns_per_ms);
    }

    /// Returns an admitted delta, including a nonzero final one. The caller
    /// verifies its exact viewport still exists and updates the scope offset.
    pub fn tick(self: *Gesture, api: anytype, now_ns: u64, current: ?Scope) ?f64 {
        if (!self.coast) return null;
        if (current == null or self.scope == null or !current.?.matches(self.scope.?) or
            now_ns == 0 or now_ns >= self.deadline_ns)
        {
            self.interrupt(api);
            return null;
        }
        if (now_ns < self.next_ns) return null;
        var dx: f64 = 0;
        var dy: f64 = 0;
        const status = api.tick(api.state, now_ns, &dx, &dy);
        if (!validTick(status, dx, dy)) {
            self.interrupt(api);
            return null;
        }
        if (status == 0) self.interrupt(api) else self.next_ns = now_ns +| tick_ns;
        return dy;
    }
};

// The mock proves ownership logic independently of the actual dynamic model.
// ABI1 itself is qualified by the upstream-linked replay.
const Fake = struct {
    state: *Fake,
    observed: f64 = 0,
    observations: usize = 0,
    ends: usize = 0,
    resets: usize = 0,

    fn reset(_: *Fake, ptr: *Fake) void {
        ptr.resets += 1;
    }
    fn observe(_: *Fake, ptr: *Fake, _: u64, _: f64, dy: f64) void {
        ptr.observations += 1;
        ptr.observed += dy;
    }
    fn end(_: *Fake, ptr: *Fake, _: u64) c_int {
        ptr.ends += 1;
        return 1;
    }
    fn tick(_: *Fake, _: *Fake, _: u64, dx: *f64, dy: *f64) c_int {
        dx.* = 0;
        dy.* = 2;
        return 0;
    }
};

const first: Scope = .{ .viewport = 7, .generation = 2, .x = 40, .y = 50, .offset = 100 };
fn at(offset: f32) Scope {
    var value = first;
    value.offset = offset;
    return value;
}

test "observes only actual combined frame displacement and waits for a vertical stop" {
    var api: Fake = undefined;
    api = .{ .state = &api };
    var g: Gesture = .{};
    g.axisSource(&api, true);
    g.axis(&api, false, 4, .{ .before = first, .after = at(104) });
    g.axis(&api, false, 5, .{ .before = at(104), .after = at(109) });
    try std.testing.expectEqual(@as(usize, 0), api.observations);
    g.frame(&api, 10, at(109));
    try std.testing.expectEqual(@as(usize, 1), api.observations);
    try std.testing.expectEqual(@as(f64, 9), api.observed);
    try std.testing.expect(!g.coast);
    g.axisSource(&api, true);
    g.stop(&api, false);
    g.frame(&api, 20, at(109));
    try std.testing.expect(g.coast);
    try std.testing.expectEqual(@as(usize, 1), api.ends);
    try std.testing.expectEqual(@as(?f64, null), g.tick(&api, g.next_ns - 1, at(109)));
    try std.testing.expectEqual(@as(?f64, 2), g.tick(&api, g.next_ns, at(109)));
    try std.testing.expect(!g.coast);
    try std.testing.expectEqual(@as(?i64, null), g.timeoutMs(20));
}

test "horizontal contact, stale geometry and interruption cannot launch a tail" {
    var api: Fake = undefined;
    api = .{ .state = &api };
    var g: Gesture = .{};
    g.axisSource(&api, true);
    g.axis(&api, false, 3, .{ .before = first, .after = at(103) });
    g.axis(&api, true, 1, null);
    g.frame(&api, 10, at(103));
    g.axisSource(&api, true);
    g.stop(&api, false);
    g.frame(&api, 20, at(103));
    try std.testing.expect(!g.coast);
    g.axisSource(&api, true);
    g.stop(&api, true);
    g.frame(&api, 30, at(103));
    try std.testing.expectEqual(@as(usize, 0), api.ends);
    try std.testing.expect(!g.blocked);

    g.axisSource(&api, true);
    g.axis(&api, false, 3, .{ .before = first, .after = at(103) });
    var stale = at(103);
    stale.generation += 1;
    g.frame(&api, 40, stale);
    g.interrupt(&api);
    g.axisSource(&api, true);
    g.stop(&api, false);
    g.frame(&api, 50, stale);
    try std.testing.expectEqual(@as(usize, 0), api.ends);
    try std.testing.expectEqual(@as(usize, 0), api.observations);
}

test "no unclassified axis, wheel, missing stop or clipped gesture can launch momentum" {
    var api: Fake = undefined;
    api = .{ .state = &api };
    var g: Gesture = .{};
    g.axis(&api, false, 3, .{ .before = first, .after = at(103) });
    g.frame(&api, 10, at(103));
    g.axisSource(&api, false);
    g.axis(&api, false, 3, .{ .before = first, .after = at(103) });
    g.frame(&api, 20, at(103));
    try std.testing.expectEqual(@as(usize, 0), api.observations);
    g.axisSource(&api, true);
    g.axis(&api, false, 3, .{ .before = first, .after = at(103) });
    g.frame(&api, 30, at(103));
    try std.testing.expectEqual(@as(usize, 1), api.observations);
    try std.testing.expect(!g.coast);
    g.axisSource(&api, true);
    g.axis(&api, false, 3, .{ .before = at(103), .after = at(103) });
    g.stop(&api, false);
    g.frame(&api, 40, at(103));
    try std.testing.expectEqual(@as(usize, 0), api.ends);
    try std.testing.expect(!g.coast);
}

test "coast rejects a replaced viewport rather than routing a delta to it" {
    var api: Fake = undefined;
    api = .{ .state = &api };
    var g: Gesture = .{};
    g.axisSource(&api, true);
    g.axis(&api, false, 3, .{ .before = first, .after = at(103) });
    g.stop(&api, false);
    g.frame(&api, 10, at(103));
    try std.testing.expect(g.coast);
    var stale = at(103);
    stale.generation += 1;
    try std.testing.expectEqual(@as(?f64, null), g.tick(&api, g.next_ns, stale));
    try std.testing.expect(!g.coast);
}

test "real opt-in ABI1 runs through this gesture lease" {
    const path = std.c.getenv("REDIWM_NATIVE_TOUCHPAD_PHYSICS") orelse return error.SkipZigTest;
    var api = try Api.open(std.mem.span(path));
    defer api.deinit();
    var g: Gesture = .{};
    const start_ns = 100 * std.time.ns_per_ms;
    const period = 10 * std.time.ns_per_ms;
    var offset: f32 = first.offset;
    for (0..8) |i| {
        g.axisSource(&api, true);
        const next = offset + 5;
        g.axis(&api, false, 5, .{ .before = at(offset), .after = at(next) });
        offset = next;
        g.frame(&api, start_ns + @as(u64, @intCast(i)) * period, at(offset));
        try std.testing.expect(!g.coast);
    }
    g.axisSource(&api, true);
    g.stop(&api, false);
    g.frame(&api, start_ns + 8 * period, at(offset));
    try std.testing.expect(g.coast);
    const release = offset;
    var count: usize = 0;
    while (g.coast and count < 256) : (count += 1) {
        const delta = g.tick(&api, g.next_ns, at(offset)) orelse return error.MissingCoastTick;
        try std.testing.expect(delta >= 0);
        offset += @as(f32, @floatCast(delta));
        if (g.coast) g.scope = at(offset);
    }
    try std.testing.expect(!g.coast);
    try std.testing.expect(offset > release);
    try std.testing.expectEqual(@as(?i64, null), g.timeoutMs(0));
}

test "native event timestamps unwrap without accepting stale or future events" {
    const ms = std.time.ns_per_ms;
    const wrap: u64 = 1 << 32;
    try std.testing.expectEqual(@as(?u64, (wrap - 7) * ms), eventTimeNs((wrap + 12) * ms, 0xfffffff9));
    try std.testing.expectEqual(@as(?u64, (wrap + 12) * ms), eventTimeNs((wrap + 12) * ms + 123, 12));
    try std.testing.expectEqual(@as(?u64, null), eventTimeNs((wrap + 12) * ms, 13));
    try std.testing.expectEqual(@as(?u64, null), eventTimeNs(500 * ms, 419));
    try std.testing.expectEqual(@as(?u64, null), eventTimeNs(100, 0));

    var api: Fake = undefined;
    api = .{ .state = &api };
    var g: Gesture = .{};
    g.axisSource(&api, true);
    g.axis(&api, false, 3, .{ .before = first, .after = at(103) });
    g.frame(&api, 20 * ms, at(103));
    g.axisSource(&api, true);
    g.stop(&api, false);
    g.frame(&api, 19 * ms, at(103));
    try std.testing.expect(!g.coast);
    try std.testing.expectEqual(@as(usize, 0), api.ends);
}

test "loader refuses an implicit search and invalid tick output is fail closed" {
    const t = std.testing;
    try t.expectError(error.AbsolutePathRequired, Api.open(""));
    try t.expectError(error.AbsolutePathRequired, Api.open("librediwm_tpp.so"));
    try t.expect(validTick(0, 0, 1.25));
    try t.expect(validTick(1, 0, -2));
    try t.expect(!validTick(-1, 0, 1));
    try t.expect(!validTick(1, 1, 1));
    try t.expect(!validTick(1, 0, std.math.inf(f64)));
    try t.expect(!validTick(1, 0, 4097));
}

pub const marker_interface = "rediwm_touchpad_momentum_v1";

/// Native synthetic IPC input is restricted to a verified simulated card.
/// Do not advertise client momentum on that fixture, on nested or headless
/// sessions, or before the explicit ABI1 model successfully loaded.
pub fn advertisePhysical(managed_direct: bool, simulated: bool, abi_loaded: bool) bool {
    return managed_direct and !simulated and abi_loaded;
}

/// One owner per retained app window. Authorization is explicit and separate
/// from the environment's library path. The same model serves Settings'
/// existing IPC capability or an app's same-connection Wayland registry
/// marker. Neither authorization path turns core events into synthetic input.
pub const Client = struct {
    api: ?Api = null,
    gesture: Gesture = .{},
    authorized: bool = false,
    tried: bool = false,
    marker: ?u32 = null,
    retired_marker: bool = false,
    event_time: ?u32 = null,
    time_conflict: bool = false,

    pub fn enabled(self: *const Client) bool {
        return self.authorized and self.api != null;
    }

    /// Settings already verifies its connected native Settings IPC state.
    /// False cancels a live lease; retain the loaded library across a lock.
    pub fn setCapability(self: *Client, path: ?[]const u8, capable: bool) void {
        self.authorized = capable;
        if (!capable) {
            self.interrupt();
            return;
        }
        if (self.tried or self.api != null) return;
        const explicit_path = path orelse return;
        self.tried = true;
        self.api = Api.open(explicit_path) catch |err| {
            log.warn("disabled: {t}", .{err});
            return;
        };
    }

    /// This marker is advertised through the same live Wayland connection.
    /// The client need not bind it; presence authorizes only its local engine.
    pub fn global(self: *Client, path: ?[]const u8, name: u32, interface: []const u8, version: u32) void {
        if (version < 1 or !std.mem.eql(u8, interface, marker_interface) or self.marker != null) return;
        self.marker = name;
        self.setCapability(path, true);
        if (self.retired_marker and self.enabled()) self.gesture.blocked = true;
    }

    pub fn globalRemove(self: *Client, name: u32) void {
        if (self.marker == null or self.marker.? != name) return;
        self.deinit();
        self.retired_marker = true;
    }

    pub fn axisSource(self: *Client, finger: bool) void {
        if (self.enabled()) self.gesture.axisSource(&self.api.?, finger);
    }

    pub fn axisTime(self: *Client, time: u32) void {
        if (!self.enabled()) return;
        if (self.event_time) |previous| {
            if (previous != time) self.time_conflict = true;
        } else self.event_time = time;
    }

    pub fn axis(self: *Client, horizontal: bool, delta: f64, sample: ?Sample) void {
        if (self.enabled()) self.gesture.axis(&self.api.?, horizontal, delta, sample);
    }

    pub fn stop(self: *Client, horizontal: bool) void {
        if (self.enabled()) self.gesture.stop(&self.api.?, horizontal);
    }

    pub fn frame(self: *Client, now_ns: u64, current: ?Scope) void {
        defer {
            self.event_time = null;
            self.time_conflict = false;
        }
        if (!self.enabled()) return;
        const event_ns = if (!self.time_conflict and self.event_time != null)
            eventTimeNs(now_ns, self.event_time.?) orelse 0
        else
            0;
        self.gesture.frame(&self.api.?, event_ns, current);
    }

    pub fn currentScope(self: *const Client) ?Scope {
        return if (self.enabled()) self.gesture.scope else null;
    }

    pub fn hasScope(self: *const Client) bool {
        return self.currentScope() != null;
    }

    pub fn coasting(self: *const Client) bool {
        return self.enabled() and self.gesture.coast;
    }

    pub fn interrupt(self: *Client) void {
        if (self.api) |*api| self.gesture.interrupt(api);
    }

    /// Also revokes an observation lease before coast when its app target
    /// changed. A valid final delta may be returned after coast became false.
    pub fn tick(self: *Client, now_ns: u64, current: ?Scope) ?f64 {
        if (!self.enabled()) return null;
        if (self.gesture.scope) |previous| {
            if (current == null or !previous.matches(current.?)) {
                self.interrupt();
                return null;
            }
        }
        return self.gesture.tick(&self.api.?, now_ns, current);
    }

    /// Only the existing view may adopt the new measured offset following an
    /// admitted tick. A replacement view never inherits old momentum.
    pub fn advance(self: *Client, current: ?Scope) void {
        if (!self.coasting()) return;
        const previous = self.gesture.scope orelse {
            self.interrupt();
            return;
        };
        if (current == null or !previous.sameView(current.?)) {
            self.interrupt();
            return;
        }
        self.gesture.scope = current;
    }

    pub fn timeoutMs(self: *const Client, now_ns: u64) ?i64 {
        return if (self.enabled()) self.gesture.timeoutMs(now_ns) else null;
    }

    pub fn deinit(self: *Client) void {
        if (self.api) |*api| api.deinit();
        self.* = .{};
    }
};

test "client capability needs both a physical server marker and an explicit library" {
    try std.testing.expect(advertisePhysical(true, false, true));
    try std.testing.expect(!advertisePhysical(false, false, true));
    try std.testing.expect(!advertisePhysical(true, true, true));
    try std.testing.expect(!advertisePhysical(true, false, false));
    var client: Client = .{};
    defer client.deinit();
    client.global(null, 2, marker_interface, 1);
    try std.testing.expect(!client.enabled());
    client.globalRemove(2);
    const path = std.c.getenv("REDIWM_NATIVE_TOUCHPAD_PHYSICS") orelse return error.SkipZigTest;
    client.global(std.mem.span(path), 3, "wl_seat", 1);
    try std.testing.expect(!client.enabled());
    client.global(std.mem.span(path), 3, marker_interface, 1);
    try std.testing.expect(client.enabled());
    client.globalRemove(4);
    try std.testing.expect(client.enabled());
    client.globalRemove(3);
    try std.testing.expect(!client.enabled());
    try std.testing.expectEqual(@as(?i64, null), client.timeoutMs(0));
    try std.testing.expectEqual(@as(?Scope, null), client.currentScope());
    client.global(std.mem.span(path), 5, marker_interface, 1);
    try std.testing.expect(client.enabled());
    try std.testing.expect(client.gesture.blocked);
}

test "neutral client wrapper uses real ABI and exact wrapped frame timestamps" {
    const path = std.c.getenv("REDIWM_NATIVE_TOUCHPAD_PHYSICS") orelse return error.SkipZigTest;
    var client: Client = .{};
    defer client.deinit();
    client.global(std.mem.span(path), 7, marker_interface, 1);
    try std.testing.expect(client.enabled());
    const ms = std.time.ns_per_ms;
    const start_ms: u64 = (1 << 32) - 30;
    var offset = first.offset;
    for (0..8) |i| {
        const time = start_ms + @as(u64, @intCast(i)) * 10;
        client.axisSource(true);
        client.axisTime(@truncate(time));
        const next = offset + 5;
        client.axis(false, 5, .{ .before = at(offset), .after = at(next) });
        offset = next;
        client.frame((time + 2) * ms, at(offset));
        try std.testing.expect(!client.coasting());
    }
    const stop_ms = start_ms + 80;
    client.axisSource(true);
    client.axisTime(@truncate(stop_ms));
    client.stop(false);
    client.frame((stop_ms + 2) * ms, at(offset));
    try std.testing.expect(client.coasting());
    const released = offset;
    var ticks: usize = 0;
    while (client.coasting() and ticks < 256) : (ticks += 1) {
        const delta = client.tick(client.gesture.next_ns, at(offset)) orelse return error.MissingCoastTick;
        offset += @as(f32, @floatCast(delta));
        client.advance(at(offset));
    }
    try std.testing.expect(!client.coasting());
    try std.testing.expect(offset > released);
    try std.testing.expectEqual(@as(?i64, null), client.timeoutMs(0));
    client.globalRemove(7);
    try std.testing.expect(!client.enabled());
}
