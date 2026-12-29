//! Idle notification, surface-based inhibition, and display blanking policy.
const std = @import("std");
const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");

const Server = @import("../Server.zig");
const Output = @import("../Output.zig");
const Toplevel = @import("../Toplevel.zig");
const LayerSurface = @import("../LayerSurface.zig");
const loader = @import("config").loader;
const IdleConfig = loader.IdleConfig;

const log = std.log.scoped(.idle);

pub const State = enum {
    active,
    blanked,
    suspend_pending,
};

pub const ActivitySource = enum {
    keyboard,
    pointer,
    touch,
    tablet,
    virtual,
    lid,
};

pub const Clock = struct {
    now_ms_fn: ?*const fn () i64 = null,
    mock_now_ms: ?i64 = null,

    pub fn nowMs(self: Clock) i64 {
        if (self.mock_now_ms) |mock_now_ms| return mock_now_ms;
        if (self.now_ms_fn) |now_ms_fn| return now_ms_fn();
        return @import("platform").clock.monotonicMs();
    }
};

pub const TrackedInhibitor = struct {
    inhibitor: *wlr.IdleInhibitorV1,
    manager: *IdleManager,
    destroy_listener: wl.Listener(*wlr.Surface) = .init(handleInhibitorDestroy),
    link: wl.list.Link = undefined,
    is_effective: bool = false,
    reason: []const u8 = "",

    fn handleInhibitorDestroy(listener: *wl.Listener(*wlr.Surface), _: *wlr.Surface) void {
        const tracked: *TrackedInhibitor = @fieldParentPtr("destroy_listener", listener);
        const manager = tracked.manager;
        tracked.destroy_listener.link.remove();
        tracked.link.remove();
        @import("../main.zig").gpa.destroy(tracked);
        manager.recheckInhibitors();
    }
};

pub const SurfaceVisibility = struct {
    visible: bool,
    window_id: ?u64 = null,
    app_id: ?[]const u8 = null,
    title: ?[]const u8 = null,
    reason: []const u8 = "",
};

/// An org.freedesktop.ScreenSaver Inhibit call: no surface, so it counts
/// regardless of visibility (as on GNOME and KDE) until its sender calls
/// UnInhibit or leaves the bus. Strings are owned by the manager.
pub const BusInhibitor = struct {
    cookie: u32,
    /// The caller's unique bus name.
    owner: []u8,
    app: []u8,
    reason: []u8,
};

/// Bounds memory a misbehaving session client can pin.
pub const max_bus_inhibitors = 256;
const max_bus_text = 256;

pub const IdleManager = struct {
    server: ?*Server = null,
    config: IdleConfig,
    state: State = .active,
    clock: Clock = .{},

    last_activity_ms: i64 = 0,
    timer_source: ?*wl.EventSource = null,

    idle_notifier: ?*wlr.IdleNotifierV1 = null,
    idle_inhibit_manager: ?*wlr.IdleInhibitManagerV1 = null,

    new_inhibitor_listener: wl.Listener(*wlr.IdleInhibitorV1) = .init(handleNewInhibitor),
    inhibitors: wl.list.Head(TrackedInhibitor, .link) = undefined,

    bus_inhibitors: std.ArrayList(BusInhibitor) = .empty,
    screensaver_serving: bool = false,
    last_bus_cookie: u32 = 0,

    is_inhibited: bool = false,
    effective_inhibitor_count: usize = 0,

    wake_consume_pending_key: ?u32 = null,
    wake_consume_pending_button: ?u32 = null,

    suspend_request_count: usize = 0,
    dimmed: bool = false,
    suspend_requested: bool = false,
    suspend_from_blanked: bool = false,
    // A partial wake leaves the lit desktop usable while later input retries the other outputs.
    wake_retry_pending: bool = false,

    pub fn create(server: *Server, config: IdleConfig) !*IdleManager {
        const gpa = @import("../main.zig").gpa;
        const self = try gpa.create(IdleManager);
        errdefer gpa.destroy(self);

        self.* = .{
            .server = server,
            .config = config,
        };
        self.inhibitors.init();
        self.last_activity_ms = self.clock.nowMs();

        // Create Wayland globals for idle notification and idle inhibition
        self.idle_notifier = wlr.IdleNotifierV1.create(server.wl_server) catch |err| blk: {
            log.warn("create: failed to create ext-idle-notify global: {}", .{err});
            break :blk null;
        };

        self.idle_inhibit_manager = wlr.IdleInhibitManagerV1.create(server.wl_server) catch |err| blk: {
            log.warn("create: failed to create idle-inhibit global: {}", .{err});
            break :blk null;
        };

        if (self.idle_inhibit_manager) |mgr| {
            mgr.events.new_inhibitor.add(&self.new_inhibitor_listener);
        }

        const loop = server.wl_server.getEventLoop();
        self.timer_source = loop.addTimer(*IdleManager, handleTimerCallback, self) catch |err| blk: {
            log.warn("create: failed to register timer: {}", .{err});
            break :blk null;
        };

        self.armNextTimeout();
        return self;
    }

    pub fn destroy(self: *IdleManager) void {
        const gpa = @import("../main.zig").gpa;

        if (self.timer_source) |source| {
            source.remove();
            self.timer_source = null;
        }

        if (self.idle_inhibit_manager != null) {
            self.new_inhibitor_listener.link.remove();
        }

        while (self.inhibitors.first()) |tracked| {
            tracked.destroy_listener.link.remove();
            tracked.link.remove();
            gpa.destroy(tracked);
        }
        self.clearBusInhibitors(gpa);

        gpa.destroy(self);
    }

    fn handleNewInhibitor(listener: *wl.Listener(*wlr.IdleInhibitorV1), inhibitor: *wlr.IdleInhibitorV1) void {
        const self: *IdleManager = @fieldParentPtr("new_inhibitor_listener", listener);
        const gpa = @import("../main.zig").gpa;
        const tracked = gpa.create(TrackedInhibitor) catch |err| {
            log.err("handleNewInhibitor: out of memory: {}", .{err});
            return;
        };
        tracked.* = .{
            .inhibitor = inhibitor,
            .manager = self,
        };
        inhibitor.events.destroy.add(&tracked.destroy_listener);
        self.inhibitors.append(tracked);
        self.recheckInhibitors();
    }

    fn handleTimerCallback(self: *IdleManager) c_int {
        self.tickTimer();
        return 0;
    }

    pub fn isPolicyEnabled(self: *const IdleManager) bool {
        if (self.server) |server| {
            if (server.greeter_mode) return false;
            if (server.session) |session| if (!session.active) return false;
        }
        if (self.config.enabled) |enabled| return enabled;
        if (self.server) |server| return server.backend.hasDrm();
        return false;
    }

    pub fn isBlanked(self: *const IdleManager) bool {
        return self.state == .blanked or (self.state == .suspend_pending and self.suspend_from_blanked);
    }

    pub fn tickTimer(self: *IdleManager) void {
        if (!self.isPolicyEnabled() or self.is_inhibited) return;
        const now = self.clock.nowMs();
        const elapsed = now - self.last_activity_ms;

        const suspend_ms = @as(i64, self.config.suspend_after_seconds) * 1000;
        if (!self.suspend_requested and self.config.suspend_after_seconds > 0 and elapsed >= suspend_ms) {
            self.suspend_requested = true;
            self.suspend_from_blanked = self.isBlanked();
            self.state = .suspend_pending;
            self.suspend_request_count += 1;
            if (self.server) |server| if (server.power) |power| power.requestSuspendAuto();
        }
        if (self.server) |server| {
            const dim_seconds = if (server.power_policy.enabled()) server.power_policy.effective.dim_after_seconds else 0;
            if (!self.isBlanked() and !self.dimmed and dim_seconds > 0 and elapsed >= @as(i64, dim_seconds) * 1000) {
                self.dimmed = true;
                server.power_policy.dim();
            }
        }
        if (!self.isBlanked() and self.config.blank_after_seconds > 0 and elapsed >= @as(i64, self.config.blank_after_seconds) * 1000) self.blankOutputs();
        self.armNextTimeout();
    }

    pub fn armNextTimeout(self: *IdleManager) void {
        if (!self.isPolicyEnabled() or self.is_inhibited) {
            self.disarmTimer();
            return;
        }
        const elapsed = self.clock.nowMs() - self.last_activity_ms;
        var remaining: i64 = std.math.maxInt(i32);
        var armed = false;
        const dim_seconds = if (self.server) |server| (if (server.power_policy.enabled() and !self.dimmed and !self.isBlanked()) server.power_policy.effective.dim_after_seconds else 0) else 0;
        for ([_]u32{ if (!self.isBlanked()) self.config.blank_after_seconds else 0, if (!self.suspend_requested) self.config.suspend_after_seconds else 0, dim_seconds }) |seconds| {
            if (seconds == 0) continue;
            remaining = @min(remaining, @max(1, @as(i64, seconds) * 1000 - elapsed));
            armed = true;
        }
        if (armed) self.setTimerMs(@intCast(remaining)) else self.disarmTimer();
    }

    fn setTimerMs(self: *IdleManager, ms: u32) void {
        if (self.timer_source) |source| {
            source.timerUpdate(@intCast(ms)) catch |err| {
                log.warn("setTimerMs: timerUpdate failed: {}", .{err});
            };
        }
    }

    fn disarmTimer(self: *IdleManager) void {
        if (self.timer_source) |source| {
            source.timerUpdate(0) catch {};
        }
    }

    pub fn blankOutputs(self: *IdleManager) void {
        if (self.isBlanked()) return;
        if (self.state == .suspend_pending) self.suspend_from_blanked = true else self.state = .blanked;
        if (self.server) |server| {
            var iterator = server.outputs.iterator(.forward);
            while (iterator.next()) |output| {
                _ = output.setIdleBlanked(true);
            }
        }
        log.info("displays blanked by idle policy", .{});
        self.armNextTimeout();
    }

    pub fn wakeOutputs(self: *IdleManager) void {
        self.dimmed = false;
        if (self.server) |server| server.power_policy.undim();
        const needs_wake = self.isBlanked() or self.wake_retry_pending;
        self.state = .active;
        self.suspend_requested = false;
        self.suspend_from_blanked = false;
        self.wake_retry_pending = false;
        if (needs_wake) {
            var any_lit = false;
            if (self.server) |server| {
                var iterator = server.outputs.iterator(.forward);
                while (iterator.next()) |output| {
                    if (output.user_disabled or output.lid_blanked or output.power_off) continue;
                    if (!output.setIdleBlanked(false)) self.wake_retry_pending = true;
                    any_lit = any_lit or output.isAvailable();
                }
            }
            if (!self.wake_retry_pending) {
                log.info("displays restored from idle", .{});
            } else if (!any_lit) {
                self.state = .blanked;
            }
        }
        self.armNextTimeout();
    }

    pub fn notifyActivity(self: *IdleManager, source: ActivitySource) void {
        self.dimmed = false;
        if (self.server) |server| switch (source) {
            .keyboard, .pointer, .touch, .tablet => server.laser.noteInput(server, @import("ui").anim.nowMs()),
            .virtual, .lid => {},
        };
        if (self.server) |server| server.power_policy.undim();
        const now = self.clock.nowMs();
        self.last_activity_ms = now;

        if (self.server) |server| {
            if (self.idle_notifier) |notifier| {
                notifier.notifyActivity(server.input.seat);
            }
        }

        if (self.state != .active or self.wake_retry_pending) {
            self.wakeOutputs();
        } else if (!self.is_inhibited and self.isPolicyEnabled()) {
            self.armNextTimeout();
        }
        if (self.server) |server| @import("../output_power.zig").wakeIfAllDark(server);
    }

    /// Consumes the first key press when blanked and absorbs its matching release.
    /// Returns true if the key event should be dropped.
    pub fn interceptWakeKey(self: *IdleManager, keycode: u32, key_state: wl.Keyboard.KeyState) bool {
        if (key_state == .pressed and self.isBlanked()) {
            self.wake_consume_pending_key = keycode;
            self.notifyActivity(.keyboard);
            return true;
        }
        if (key_state == .released and self.wake_consume_pending_key == keycode) {
            self.wake_consume_pending_key = null;
            return true;
        }
        return false;
    }

    /// Consumes the first button press when blanked and absorbs its matching release.
    /// Returns true if the button event should be dropped.
    pub fn interceptWakeButton(self: *IdleManager, button: u32, btn_state: wl.Pointer.ButtonState) bool {
        if (btn_state == .pressed and self.isBlanked()) {
            self.wake_consume_pending_button = button;
            self.notifyActivity(.pointer);
            return true;
        }
        if (btn_state == .released and self.wake_consume_pending_button == button) {
            self.wake_consume_pending_button = null;
            return true;
        }
        return false;
    }

    pub fn checkSurfaceVisibility(self: *IdleManager, surface: *wlr.Surface) SurfaceVisibility {
        const server = self.server orelse return .{ .visible = false, .reason = "no server" };
        if (Toplevel.fromSurface(server, surface)) |toplevel| {
            const win_id = toplevel.id;
            const title = toplevel.title();
            const app_id = toplevel.appId();

            if (!toplevel.isMapped()) {
                return .{ .visible = false, .window_id = win_id, .app_id = app_id, .title = title, .reason = "unmapped toplevel" };
            }
            if (toplevel.minimized) {
                return .{ .visible = false, .window_id = win_id, .app_id = app_id, .title = title, .reason = "minimized" };
            }

            const bounds = server.world.bounds;
            const camera = server.world.camera;
            const x: f64 = @floatFromInt(toplevel.x);
            const y: f64 = @floatFromInt(toplevel.y);
            const w: f64 = @floatFromInt(toplevel.chrome_width);
            const h: f64 = @floatFromInt(toplevel.chrome_height);

            const top_left = camera.toLayout(bounds, x, y);
            const bottom_right = camera.toLayout(bounds, x + w, y + h);
            const min_x = @min(top_left.x, bottom_right.x);
            const max_x = @max(top_left.x, bottom_right.x);
            const min_y = @min(top_left.y, bottom_right.y);
            const max_y = @max(top_left.y, bottom_right.y);

            var iterator = server.outputs.iterator(.forward);
            var intersects_any = false;
            while (iterator.next()) |output| {
                if (!output.isLogicallyEnabled()) continue;
                const obox = output.cached_box;
                const ox1: f64 = @floatFromInt(obox.x);
                const oy1: f64 = @floatFromInt(obox.y);
                const ox2: f64 = @floatFromInt(obox.x + obox.width);
                const oy2: f64 = @floatFromInt(obox.y + obox.height);

                if (max_x > ox1 and min_x < ox2 and max_y > oy1 and min_y < oy2) {
                    intersects_any = true;
                    break;
                }
            }

            if (!intersects_any) {
                return .{ .visible = false, .window_id = win_id, .app_id = app_id, .title = title, .reason = "off-canvas" };
            }
            return .{ .visible = true, .window_id = win_id, .app_id = app_id, .title = title, .reason = "visible toplevel" };
        }

        var lit = server.layer_surfaces.iterator(.forward);
        while (lit.next()) |layer| {
            if (layer.layer.surface == surface or layer.layer.surface == surface.getRootSurface()) {
                if (!layer.layer.surface.mapped) {
                    return .{ .visible = false, .reason = "unmapped layer surface" };
                }
                if (layer.layer.output) |out| {
                    if (Output.fromWlr(out)) |output| {
                        if (output.isLogicallyEnabled()) {
                            return .{ .visible = true, .reason = "visible layer surface" };
                        }
                    }
                }
                return .{ .visible = false, .reason = "layer surface on disabled output" };
            }
        }

        if (wlr.XwaylandSurface.tryFromWlrSurface(surface)) |xwayland_surface| {
            if (xwayland_surface.override_redirect) {
                if (xwayland_surface.data) |data| {
                    const unmanaged: *@import("../xwayland_unmanaged.zig") = @ptrCast(@alignCast(data));
                    if (!unmanaged.tree.node.enabled) {
                        return .{ .visible = false, .reason = "unmapped xwayland unmanaged" };
                    }
                    const bounds = server.world.bounds;
                    const camera = server.world.camera;
                    const x = @as(f64, @floatFromInt(unmanaged.tree.node.x));
                    const y = @as(f64, @floatFromInt(unmanaged.tree.node.y));
                    const w = @as(f64, @floatFromInt(xwayland_surface.width));
                    const h = @as(f64, @floatFromInt(xwayland_surface.height));
                    const top_left = camera.toLayout(bounds, x, y);
                    const bottom_right = camera.toLayout(bounds, x + w, y + h);
                    var oit = server.outputs.iterator(.forward);
                    while (oit.next()) |output| {
                        if (!output.isLogicallyEnabled()) continue;
                        const obox = output.cached_box;
                        if (@max(top_left.x, bottom_right.x) > @as(f64, @floatFromInt(obox.x)) and
                            @min(top_left.x, bottom_right.x) < @as(f64, @floatFromInt(obox.x + obox.width)) and
                            @max(top_left.y, bottom_right.y) > @as(f64, @floatFromInt(obox.y)) and
                            @min(top_left.y, bottom_right.y) < @as(f64, @floatFromInt(obox.y + obox.height)))
                        {
                            return .{ .visible = true, .reason = "visible xwayland unmanaged" };
                        }
                    }
                    return .{ .visible = false, .reason = "off-canvas xwayland unmanaged" };
                }
            }
        }

        return .{ .visible = false, .reason = "unknown or unattached surface" };
    }

    pub fn recheckInhibitors(self: *IdleManager) void {
        var effective_count: usize = 0;
        var iterator = self.inhibitors.iterator(.forward);
        while (iterator.next()) |tracked| {
            const vis = self.checkSurfaceVisibility(tracked.inhibitor.surface);
            tracked.is_effective = vis.visible;
            tracked.reason = vis.reason;
            if (vis.visible) effective_count += 1;
        }
        effective_count += self.bus_inhibitors.items.len;

        self.effective_inhibitor_count = effective_count;
        const now_inhibited = (effective_count > 0);
        const was_inhibited = self.is_inhibited;

        if (now_inhibited != was_inhibited) {
            self.is_inhibited = now_inhibited;
            if (self.idle_notifier) |notifier| {
                notifier.setInhibited(now_inhibited);
            }

            if (now_inhibited) {
                self.dimmed = false;
                if (self.server) |server| server.power_policy.undim();
                if (self.state != .active) {
                    self.wakeOutputs();
                }
                self.disarmTimer();
            } else {
                self.last_activity_ms = self.clock.nowMs();
                self.armNextTimeout();
            }
        }
    }

    pub fn inhibitorCount(self: *IdleManager) usize {
        var count: usize = 0;
        var iterator = self.inhibitors.iterator(.forward);
        while (iterator.next()) |_| count += 1;
        return count + self.bus_inhibitors.items.len;
    }

    /// Adds a D-Bus inhibitor for `owner` and returns its nonzero cookie.
    pub fn addBusInhibitor(self: *IdleManager, allocator: std.mem.Allocator, owner: []const u8, app: []const u8, reason: []const u8) !u32 {
        if (self.bus_inhibitors.items.len >= max_bus_inhibitors) return error.TooManyInhibitors;
        var cookie = self.last_bus_cookie;
        while (true) {
            cookie +%= 1;
            if (cookie != 0 and self.findBusInhibitor(cookie) == null) break;
        }
        const owned_owner = try allocator.dupe(u8, owner);
        errdefer allocator.free(owned_owner);
        const owned_app = try allocator.dupe(u8, clip(app));
        errdefer allocator.free(owned_app);
        const owned_reason = try allocator.dupe(u8, clip(reason));
        errdefer allocator.free(owned_reason);
        try self.bus_inhibitors.append(allocator, .{ .cookie = cookie, .owner = owned_owner, .app = owned_app, .reason = owned_reason });
        self.last_bus_cookie = cookie;
        log.info("idle inhibited over D-Bus by {s} ({s}): {s}", .{ owned_app, owned_owner, owned_reason });
        self.recheckInhibitors();
        return cookie;
    }

    /// Removes `cookie` if `owner` holds it; another client's cookie is left alone.
    pub fn removeBusInhibitor(self: *IdleManager, allocator: std.mem.Allocator, owner: []const u8, cookie: u32) bool {
        const index = self.findBusInhibitor(cookie) orelse return false;
        if (!std.mem.eql(u8, self.bus_inhibitors.items[index].owner, owner)) return false;
        freeBusInhibitor(allocator, self.bus_inhibitors.orderedRemove(index));
        self.recheckInhibitors();
        return true;
    }

    /// Drops every inhibitor of a client that left the bus.
    pub fn dropBusOwner(self: *IdleManager, allocator: std.mem.Allocator, owner: []const u8) void {
        var removed = false;
        var i: usize = 0;
        while (i < self.bus_inhibitors.items.len) {
            if (std.mem.eql(u8, self.bus_inhibitors.items[i].owner, owner)) {
                freeBusInhibitor(allocator, self.bus_inhibitors.orderedRemove(i));
                removed = true;
            } else i += 1;
        }
        if (removed) self.recheckInhibitors();
    }

    /// Losing the service name or session bus voids all D-Bus inhibitors.
    /// Surface inhibitors remain effective and the idle timeout is recomputed.
    pub fn stopScreenSaver(self: *IdleManager, allocator: std.mem.Allocator) void {
        if (!self.screensaver_serving) return;
        self.screensaver_serving = false;
        self.clearBusInhibitors(allocator);
        self.recheckInhibitors();
    }

    pub fn clearBusInhibitors(self: *IdleManager, allocator: std.mem.Allocator) void {
        for (self.bus_inhibitors.items) |inhibitor| freeBusInhibitor(allocator, inhibitor);
        self.bus_inhibitors.deinit(allocator);
        self.bus_inhibitors = .empty;
    }

    fn findBusInhibitor(self: *const IdleManager, cookie: u32) ?usize {
        for (self.bus_inhibitors.items, 0..) |inhibitor, i| {
            if (inhibitor.cookie == cookie) return i;
        }
        return null;
    }

    fn freeBusInhibitor(allocator: std.mem.Allocator, inhibitor: BusInhibitor) void {
        allocator.free(inhibitor.owner);
        allocator.free(inhibitor.app);
        allocator.free(inhibitor.reason);
    }

    /// Bus strings are valid UTF-8; cut on a character boundary.
    fn clip(text: []const u8) []const u8 {
        if (text.len <= max_bus_text) return text;
        var end: usize = max_bus_text;
        while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
        return text[0..end];
    }

    pub fn applyConfig(self: *IdleManager, new_cfg: IdleConfig) void {
        self.config = new_cfg;
        // An inactive VT cannot commit a wake. Retain blanking state so the
        // session activation's notifyActivity can restore the displays.
        if (self.server) |server| if (server.session) |session| if (!session.active) {
            self.disarmTimer();
            return;
        };

        if (!self.isPolicyEnabled()) {
            self.wakeOutputs();
            self.disarmTimer();
            return;
        }

        if (self.isBlanked() and self.config.blank_after_seconds == 0) {
            self.wakeOutputs();
            return;
        }

        self.recheckInhibitors();
        if (!self.is_inhibited) {
            self.armNextTimeout();
        }
    }
};

test {
    _ = @import("idle_tests.zig");
}
