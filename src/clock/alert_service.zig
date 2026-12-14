//! The session owner is a windowless process. Wait on display disconnect,
//! clock changes, deadlines, notifications, settings and client commands.
//! A closed window contributes no work.
const std = @import("std");
const c = @import("c_gfx");
const kit = @import("app_kit");
const platform = @import("platform");
const wayland = @import("wayland");
const wl = wayland.client.wl;
const Bell = wayland.client.xdg.SystemBellV1;
const model = @import("alert_model.zig");
const Zone = @import("timezone.zig").Zone;
const wire = @import("alert_state.zig");
const Notices = @import("alert_notices.zig").Notices;
const a = std.heap.c_allocator;
const max_clients = 16;
const chime_ms = 1800;
const chime_count = 3;

pub fn run(init: std.process.Init, restore: bool) !void {
    platform.process.ignoreBrokenPipes();
    const env = init.minimal.environ;
    const endpoint = try wire.Endpoint.init(env);
    const store = try wire.Store.init(init, &endpoint);
    defer store.deinit();

    // Keep the lock for the owner's lifetime. Only the lock holder may
    // remove a stale socket or restore a snapshot after a crash.
    var lock_path: [std.posix.PATH_MAX]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&lock_path, "{s}.lock", .{endpoint.path()}, 0);
    const lock = c.open(path, c.O_CREAT | c.O_RDWR | c.O_CLOEXEC | c.O_NOFOLLOW, @as(c_uint, 0o600));
    if (lock < 0) return error.OpenLock;
    defer _ = c.close(lock);
    if (c.flock(lock, c.LOCK_EX | c.LOCK_NB) != 0) return;

    defer kit.settings.deinitTheme();
    var settings = try kit.settings_watch.Watch.init(init.io, env);
    defer settings.deinit();
    var zone = Zone.local();
    defer zone.deinit();
    const state = try store.restore(&zone);
    if (restore and state.nextWallDeadline() == null and state.timer.mode != .running) return;

    const listener = try wire.Endpoint.open();
    defer _ = c.close(listener);
    _ = c.unlink(endpoint.path().ptr);
    if (std.c.bind(listener, @ptrCast(&endpoint.address), @sizeOf(c.struct_sockaddr_un)) != 0) return error.Bind;
    defer _ = c.unlink(endpoint.path().ptr);
    if (c.chmod(endpoint.path().ptr, 0o600) != 0 or c.listen(listener, max_clients) != 0) return error.Listen;

    const display = try wl.Display.connect(null);
    defer display.disconnect();
    const registry = try display.getRegistry();
    defer registry.destroy();
    const timer_fd = c.timerfd_create(c.CLOCK_REALTIME, c.TFD_CLOEXEC | c.TFD_NONBLOCK);
    if (timer_fd < 0) return error.TimerCreate;
    defer _ = c.close(timer_fd);
    const loop = try wayland.server.wl.EventLoop.create();
    defer loop.destroy();
    var server: Server = .{
        .store = store,
        .state = state,
        .zone = &zone,
        .display = display,
        .settings = &settings,
        .listener = listener,
        .timer_fd = timer_fd,
    };
    defer server.deinit();
    registry.setListener(*Server, Server.registryEvent, &server);
    if (display.roundtrip() != .SUCCESS) return error.DisplayFailed;
    server.notices.open(loop, env);
    try server.runLoop(loop);
}

const TimerEvent = struct {
    due: model.State.Due,
    rescheduled: bool,
};

/// Manual and automatic steps both cancel the realtime timer. Skip crossed
/// occurrences and choose the next strictly future local time, respecting
/// last_day on rollback. Snoozes keep their absolute deadlines and countdowns
/// keep boot time. Ordinary late wakes (including resume) still deliver.
pub fn timerEvent(state: *model.State, zone: *Zone, now: model.Moment, status: std.posix.E) !TimerEvent {
    const rescheduled = switch (status) {
        .CANCELED => state.nextWallDeadline() != null,
        .SUCCESS, .AGAIN => false,
        else => return error.TimerRead,
    };
    if (rescheduled) state.refreshZone(now, zone);
    return .{ .due = state.advance(now, zone), .rescheduled = rescheduled };
}

const Server = struct {
    zone: *Zone,
    store: wire.Store,
    state: model.State,
    listener: c_int,
    clients: [max_clients]c_int = @splat(-1),
    timer_fd: c_int,
    settings: *kit.settings_watch.Watch,
    display: *wl.Display,
    bell: ?*Bell = null,
    notices: Notices = .{},
    rings_left: u8 = 0,
    ring_at: i64 = 0,
    save_failed: bool = false,

    fn deinit(self: *Server) void {
        for (self.clients) |fd| if (fd >= 0) {
            _ = c.close(fd);
        };
        if (self.bell) |bell| bell.destroy();
        self.notices.deinit();
    }

    fn registryEvent(registry: *wl.Registry, event: wl.Registry.Event, self: *Server) void {
        switch (event) {
            .global => |global| if (std.mem.eql(u8, std.mem.span(global.interface), "xdg_system_bell_v1")) {
                self.bell = registry.bind(global.name, Bell, 1) catch null;
            },
            .global_remove => {},
        }
    }

    fn close(fd: *c_int) void {
        _ = c.close(fd.*);
        fd.* = -1;
    }

    fn publish(self: *Server, fd: *c_int, failed: bool) void {
        var snapshot = wire.Snapshot.make(&self.state);
        snapshot.failed = failed or self.save_failed;
        wire.send(fd.*, snapshot) catch close(fd);
    }

    fn broadcast(self: *Server) void {
        for (&self.clients) |*fd| {
            if (fd.* >= 0) self.publish(fd, false);
        }
    }

    fn accept(self: *Server) void {
        const fd = std.c.accept4(self.listener, null, null, c.SOCK_NONBLOCK | c.SOCK_CLOEXEC);
        if (fd < 0) return;
        if (wire.trusted(fd)) {
            for (&self.clients) |*slot| {
                if (slot.* >= 0) continue;
                slot.* = fd;
                self.publish(slot, false);
                return;
            }
        }
        _ = c.close(fd);
    }

    fn change(self: *Server, command: model.Command) !void {
        var next = self.state;
        try next.apply(command, model.Moment.now(), self.zone);
        if (command.isTimer()) {
            try self.store.saveTimer(next.timer);
        } else {
            try self.store.saveAlarms(&next, self.zone);
        }
        self.state = next;
        self.save_failed = false;
        self.broadcast();
    }

    fn receive(self: *Server, fd: *c_int) void {
        var packet: [2048]u8 = undefined;
        const bytes = wire.read(fd.*, &packet) catch return close(fd);
        const parsed = std.json.parseFromSlice(model.Command, a, bytes, .{}) catch return self.publish(fd, true);
        defer parsed.deinit();
        self.change(parsed.value) catch self.publish(fd, true);
    }

    fn reload(self: *Server) void {
        if (!self.settings.poll()) return;
        const replacement = Zone.local();
        if (!std.mem.eql(u8, replacement.identifier(), self.zone.identifier())) {
            self.zone.deinit();
            self.zone.* = replacement;
            self.state.refreshZone(model.Moment.now(), self.zone);
            self.store.saveAlarms(&self.state, self.zone) catch {
                self.save_failed = true;
            };
            self.broadcast();
        } else replacement.deinit();
    }

    // Another descriptor or EINTR can wake the loop before poll reports
    // the timer. Sample before checking for cancellation so a later step
    // cannot make us advance stale deadlines against a newer wall time.
    fn checkTimer(self: *Server) !void {
        while (true) {
            const now = model.Moment.now();
            var count: u64 = undefined;
            const status = std.posix.errno(c.read(self.timer_fd, &count, @sizeOf(u64)));
            if (status == .INTR) continue;
            return self.fire(if (status == .CANCELED) model.Moment.now() else now, status);
        }
    }

    fn fire(self: *Server, now: model.Moment, status: std.posix.E) !void {
        const event = try timerEvent(&self.state, self.zone, now, status);
        const due = event.due;
        if (!event.rescheduled and !due.any()) return;
        if (due.timer) self.store.saveTimer(self.state.timer) catch {
            self.save_failed = true;
        };
        if (event.rescheduled or due.alarms.count() > 0) self.store.saveAlarms(&self.state, self.zone) catch {
            self.save_failed = true;
        };
        self.broadcast();
        if (!due.any()) return;
        self.notices.queue(&self.state, due);
        if (self.state.chime and !kit.settings.dnd()) {
            self.rings_left = chime_count;
            self.ring_at = now.boot_ms;
        }
    }

    fn hasAlert(self: *const Server) bool {
        if (self.state.timer.mode == .done) return true;
        for (self.state.alarms[0..self.state.count]) |alarm| if (alarm.ringing) return true;
        return false;
    }

    fn chime(self: *Server, boot_ms: i64) void {
        if (self.rings_left == 0) return;
        if (self.bell == null or !self.state.chime or kit.settings.dnd() or !self.hasAlert()) {
            self.rings_left = 0;
            return;
        }
        if (boot_ms >= self.ring_at) {
            self.bell.?.ring(null);
            self.rings_left -= 1;
            self.ring_at = boot_ms + chime_ms;
        }
    }

    /// A realtime timerfd becomes readable across suspend. Clock steps
    /// cancel it, letting us translate the same boot deadline afresh.
    fn arm(self: *Server, boot_ms: i64) !bool {
        const timer = self.state.timer;
        var after_ms: ?i64 = if (timer.mode == .running) @max(1, timer.deadline_ms - boot_ms) else null;
        if (self.rings_left > 0) after_ms = @min(after_ms orelse chime_ms, @max(1, self.ring_at - boot_ms));
        var deadline_ns: i64 = if (self.state.nextWallDeadline()) |seconds| seconds * std.time.ns_per_s else 0;
        if (after_ms) |left| {
            var wall: c.struct_timespec = undefined;
            if (c.clock_gettime(c.CLOCK_REALTIME, &wall) != 0) return error.Clock;
            const wake_ns = wall.tv_sec *| std.time.ns_per_s +| wall.tv_nsec +| left *| std.time.ns_per_ms;
            if (deadline_ns == 0 or wake_ns < deadline_ns) deadline_ns = wake_ns;
        }
        var spec = std.mem.zeroes(c.struct_itimerspec);
        spec.it_value.tv_sec = @divFloor(deadline_ns, std.time.ns_per_s);
        spec.it_value.tv_nsec = @mod(deadline_ns, std.time.ns_per_s);
        const cancel = if (@hasDecl(c, "TFD_TIMER_CANCEL_ON_SET")) c.TFD_TIMER_CANCEL_ON_SET else 0;
        if (c.timerfd_settime(self.timer_fd, c.TFD_TIMER_ABSTIME | cancel, &spec, null) != 0) {
            if (std.posix.errno(@as(c_int, -1)) != .CANCELED) return error.TimerArm;
            // A step raced rearming. Replace the stale deadline before polling.
            try self.fire(model.Moment.now(), .CANCELED);
            return false;
        }
        return true;
    }

    fn active(self: *const Server) bool {
        if (self.state.nextWallDeadline() != null or self.state.timer.mode != .idle or self.hasAlert()) return true;
        for (self.clients) |fd| if (fd >= 0) return true;
        return false;
    }

    const Slot = enum(usize) { display, timer, settings, listener, bus };
    const client_start = @typeInfo(Slot).@"enum".field_names.len;
    const startup_ms = 3000;

    fn descriptor(fd: c_int) c.struct_pollfd {
        return .{ .fd = fd, .events = c.POLLIN, .revents = 0 };
    }

    fn runLoop(self: *Server, loop: *wayland.server.wl.EventLoop) !void {
        const expiry = platform.clock.monotonicMs() + startup_ms;
        var fds: [client_start + max_clients]c.struct_pollfd = undefined;
        const display = &fds[@backingInt(Slot.display)];
        const timer = &fds[@backingInt(Slot.timer)];
        const settings = &fds[@backingInt(Slot.settings)];
        const listener = &fds[@backingInt(Slot.listener)];
        const bus = &fds[@backingInt(Slot.bus)];
        display.* = descriptor(self.display.getFd());
        timer.* = descriptor(self.timer_fd);
        settings.* = descriptor(self.settings.fd());
        listener.* = descriptor(self.listener);
        bus.* = descriptor(loop.getFd());

        while (true) {
            try self.checkTimer();
            self.notices.sync(&self.state);
            const boot_ms = platform.clock.bootMs();
            self.chime(boot_ms);
            if (!try self.arm(boot_ms)) continue;
            display.events = c.POLLIN;
            switch (self.display.flush()) {
                .SUCCESS => {},
                .AGAIN => display.events |= c.POLLOUT,
                else => break,
            }
            for (self.clients, fds[client_start..]) |fd, *entry| entry.* = descriptor(fd);
            var timeout: c_int = -1;
            if (!self.active()) {
                const remaining = expiry - platform.clock.monotonicMs();
                if (remaining <= 0) {
                    self.store.clearTimer();
                    return;
                }
                timeout = @intCast(remaining);
            }
            if (c.poll(&fds, fds.len, timeout) < 0) {
                if (std.posix.errno(@as(c_int, -1)) == .INTR) continue;
                return error.Poll;
            }
            if (display.revents & (c.POLLERR | c.POLLHUP) != 0) break;
            if (display.revents & c.POLLIN != 0 and self.display.dispatch() != .SUCCESS) break;
            if (timer.revents != 0) try self.checkTimer();
            if (settings.revents != 0) self.reload();
            if (bus.revents != 0) {
                try loop.dispatch(0);
                while (self.notices.takeAction()) |command| self.change(command) catch {
                    self.save_failed = true;
                    self.broadcast();
                };
            }
            for (fds[client_start..], &self.clients) |entry, *fd| {
                if (entry.revents != 0 and fd.* >= 0 and entry.fd == fd.*) self.receive(fd);
            }
            if (listener.revents != 0) self.accept();
        }
        // Explicit Wayland disconnect ends this session's countdown.
        self.store.clearTimer();
    }
};

test {
    _ = @import("alert_service_tests.zig");
}
