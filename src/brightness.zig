//! One operation per backlight. Key repeats accumulate during discovery,
//! logind writes, readback or the optional brightnessctl fallback.
const std = @import("std");
const wl = @import("wayland").server.wl;
const dbus = @import("dbus");
const login = @import("session/login_manager.zig");
const platform = @import("platform");
const backlight = platform.backlight;
const Device = backlight.Device;
const Child = @import("session/child.zig");
const Link = @import("session/power_link.zig");
const c = @import("c");
pub const Kind = backlight.Kind;
const timeout_ms = 2000;
const step_percent = 5;

pub const Request = union(enum) {
    query,
    percent: u32,
    steps: i32,

    fn target(self: Request, kind: Kind, device: Device) u32 {
        const value: i64 = switch (self) {
            .query => unreachable,
            .percent => |percent| @divTrunc(@as(i64, device.maximum) * percent + 50, 100),
            .steps => |steps| blk: {
                // Even a panel with fewer than 20 levels must move one tick.
                const delta: i64 = @max(1, @divTrunc(@as(i64, device.maximum) * step_percent + 50, 100));
                break :blk @as(i64, device.current) + delta * steps;
            },
        };
        return @intCast(std.math.clamp(value, if (kind == .screen) @as(i64, 1) else 0, device.maximum));
    }
};

/// Reuse discovery, serialization, pinned login-manager writes, readback
/// and bounded helper lifetime. Hosts provide only session policy and
/// notification/presentation callbacks.
pub fn For(comptime Host: type, comptime Hooks: type) type {
    return struct {
        const Brightness = @This();
        kind: Kind = .screen,
        server: ?*Host = null,
        pending: ?Request = null,
        active: ?Request = null,
        /// They come from the settings, not from the user at this moment.
        pending_auto: bool = false,
        active_auto: bool = false,
        /// The settings no longer ask for the active one.
        withdrawn: bool = false,
        /// It ended before the device was asked: the session or the settings
        /// changed. Says nothing about the device.
        interrupted: bool = false,
        timer: ?*wl.EventSource = null,
        failed: bool = false,
        level: ?f32 = null,

        // Only the read worker touches snapshot until join. The wake fd is reused
        // for the next operation, with no periodic refresh.
        reader: ?std.Thread = null,
        wake_fd: ?c_int = null,
        wake_source: ?*wl.EventSource = null,
        snapshot: ?Device = null,
        device: ?Device = null,
        waiting_session: bool = false,
        generation: u64 = 0,

        child: ?std.process.Child = null,
        source: ?*wl.EventSource = null,
        watch: ?*Child = null,
        bytes: [1024]u8 = undefined,
        len: usize = 0,

        pub fn query(self: *Brightness, server: *Host) void {
            if (self.pending == null) {
                self.pending = .query;
                self.pending_auto = false;
            }
            self.start(server);
        }

        pub fn set(self: *Brightness, server: *Host, level: f32) void {
            if (self.kind == .screen) Hooks.manual(server);
            self.ask(server, level, false);
        }

        pub fn setAuto(self: *Brightness, server: *Host, level: f32) void {
            self.ask(server, level, true);
        }

        /// Takes back what `setAuto` asked, unless the device was asked already.
        pub fn cancelAuto(self: *Brightness) void {
            if (self.pending_auto) self.pending = null;
            self.pending_auto = false;
            if (self.active_auto and self.active != null) self.withdrawn = true;
        }

        pub fn busy(self: *const Brightness) bool {
            return self.active != null or self.pending != null;
        }

        fn ask(self: *Brightness, server: *Host, level: f32, auto: bool) void {
            self.pending_auto = auto;
            const percent: u32 = @intFromFloat(@round(std.math.clamp(level, 0, 1) * 100));
            self.pending = .{ .percent = if (self.kind == .screen) @max(1, percent) else percent };
            self.start(server);
        }

        pub fn adjust(self: *Brightness, server: *Host, steps: i32) void {
            if (self.kind == .screen) Hooks.manual(server);
            const pending = self.pending orelse .query;
            self.pending_auto = false;
            if (pending == .percent) {
                const percent = @as(i64, pending.percent) + steps * step_percent;
                self.pending = .{ .percent = @intCast(std.math.clamp(percent, 1, 100)) };
            } else {
                const previous = if (pending == .steps) pending.steps else 0;
                const total = std.math.clamp(previous + steps, -20, 20);
                self.pending = if (total == 0) null else .{ .steps = total };
            }
            self.start(server);
        }

        fn start(self: *Brightness, server: *Host) void {
            if (!Hooks.allowed(server)) {
                // A pending key repeat must not survive a retired login.
                self.pending = null;
                self.pending_auto = false;
                return;
            }
            if (self.active != null or self.pending == null) return;
            self.server = server;
            self.active = self.pending;
            self.active_auto = self.pending_auto;
            self.pending = null;
            self.pending_auto = false;
            self.withdrawn = false;
            self.interrupted = false;
            self.device = null;
            self.failed = false;
            if (Hooks.link(server)) |link| {
                if (link.loginSessionId() != null) {
                    self.readAsync(server) catch self.fallback();
                    return;
                }
            }
            self.fallback();
        }

        fn readAsync(self: *Brightness, server: *Host) !void {
            if (self.wake_fd == null) {
                const fd = platform.wake.create() orelse return error.WakeUnavailable;
                errdefer _ = c.close(fd);
                self.wake_source = try Hooks.loop(server).addFd(*Brightness, fd, .{ .readable = true }, readReady, self);
                self.wake_fd = fd;
            }
            self.reader = try std.Thread.spawn(.{}, readWorker, .{ self, Hooks.io(server) });
        }

        fn readWorker(self: *Brightness, io: std.Io) void {
            self.snapshot = backlight.read(io, self.kind, if (self.device) |*device| device else null);
            platform.wake.signal(self.wake_fd.?);
        }

        fn readReady(fd: c_int, _: wl.EventMask, self: *Brightness) c_int {
            platform.wake.drain(fd);
            self.reader.?.join();
            self.reader = null;
            self.onRead();
            return 0;
        }

        fn onRead(self: *Brightness) void {
            if (self.device != null) {
                // Readback after a write. Never repeat an adjustment if confirmation
                // was lost, and never publish a result from a previous login owner.
                const link = Hooks.link(self.server.?) orelse return self.finish(null);
                if (link.owner_generation != self.generation) return self.discardStale();
                return self.finish(if (self.snapshot) |device| device.level() else null);
            }
            if (self.active_auto) {
                // A newer level is known by now: only that one is written.
                if (self.pending) |newer| if (newer == .percent) {
                    self.active = newer;
                    self.active_auto = self.pending_auto;
                    self.pending = null;
                    self.pending_auto = false;
                    self.withdrawn = false;
                };
                if (self.withdrawn) return self.interrupt();
            }
            const device = self.snapshot orelse return self.fallback();
            if (self.active.? == .query or self.active.?.target(self.kind, device) == device.current)
                return self.finish(device.level());
            const link = Hooks.link(self.server.?) orelse return self.finish(null);
            self.device = device;
            // The initial power policy can run before the asynchronous GetSession.
            const conn = link.connection() catch return self.fallback();
            if (link.session_path != null) return self.writeNative();
            if (link.signal_sender != null) link.watchSession(conn);
            self.armTimer() catch return self.fallback();
            self.waiting_session = true;
        }

        pub fn sessionResolved(self: *Brightness) void {
            if (!self.waiting_session) return;
            self.waiting_session = false;
            self.timer.?.timerUpdate(0) catch {};
            self.writeNative();
        }

        fn writeNative(self: *Brightness) void {
            if (self.withdrawn or !Hooks.active(self.server.?)) return self.interrupt();
            const link = Hooks.link(self.server.?) orelse return self.finish(null);
            const device = &self.device.?;
            const path = link.session_path orelse return self.fallback();
            const sender = link.signal_sender orelse return self.fallback();
            self.generation = link.owner_generation;
            _ = login.call(link.conn.?, .{ .brightness = .{
                .path = path,
                .subsystem = self.kind.subsystem(),
                .device = device.name(),
                .value = self.active.?.target(self.kind, device.*),
            } }, sender, self, onWritten, timeout_ms) catch self.fallback();
        }

        fn onWritten(owner: ?*anyopaque, conn: *dbus.Connection, result: dbus.Connection.Failure!dbus.wire.Message) void {
            const self: *Brightness = @ptrCast(@alignCast(owner.?));
            const server = self.server orelse return; // Teardown closes the shared bus last.
            const link = Hooks.link(server) orelse return;
            if (Hooks.closing(server)) return;
            if (link.owner_generation != self.generation or conn != link.conn) return self.discardStale();
            const msg = result catch return self.finish(null);
            if (msg.kind == .error_reply) {
                const name = msg.headers.error_name orelse return self.finish(null);
                std.log.warn("logind SetBrightness: {s}", .{name});
                switch (login.actionError(name)) {
                    .denied, .authorization_required => return self.finish(null),
                    else => {},
                }
                return self.fallback();
            }
            if (msg.kind != .method_return or msg.headers.signature.len != 0) return self.finish(null);
            self.readAsync(server) catch self.finish(null);
        }

        fn armTimer(self: *Brightness) !void {
            if (self.timer == null) self.timer = try Hooks.loop(self.server.?).addTimer(*Brightness, timeout, self);
            try self.timer.?.timerUpdate(timeout_ms);
        }

        fn fallback(self: *Brightness) void {
            const server = self.server.?;
            if (self.withdrawn or !Hooks.active(server)) return self.interrupt();
            // A helper cannot be stopped for sure when the session changes.
            const helper_for_auto = !@hasDecl(Hooks, "automatic_helper") or Hooks.automatic_helper;
            if (!Hooks.allowHelper(server) or (self.active_auto and !helper_for_auto)) return self.finish(null);
            self.startHelper(server) catch |err| {
                std.log.warn("brightnessctl: {}", .{err});
                self.finish(null);
            };
        }

        fn startHelper(self: *Brightness, server: *Host) !void {
            const request = self.active.?;
            var value_buf: [16]u8 = undefined;
            var device_buf: [272]u8 = undefined;
            var argv: [7][]const u8 = undefined;
            var args = std.ArrayList([]const u8).initBuffer(&argv);
            args.appendAssumeCapacity("brightnessctl");
            args.appendAssumeCapacity(if (self.kind == .screen) "--class=backlight" else "--class=leds");
            if (self.device) |*device| {
                // brightnessctl interprets the device argument as a glob.
                if (std.mem.indexOfAny(u8, device.name(), "*?[\\") != null) return error.InvalidDevice;
                args.appendAssumeCapacity(try std.fmt.bufPrint(&device_buf, "--device={s}", .{device.name()}));
            } else if (self.kind == .keyboard) args.appendAssumeCapacity("--device=*::kbd_backlight");
            args.appendAssumeCapacity("--machine-readable");
            if (request == .query) {
                args.appendAssumeCapacity("info");
            } else {
                if (self.kind == .screen) args.appendAssumeCapacity("--min-value=1");
                args.appendAssumeCapacity("set");
                // If native discovery succeeded, use the same device and absolute
                // target. A retry can never apply a relative key step twice.
                args.appendAssumeCapacity(if (self.device) |device|
                    try std.fmt.bufPrint(&value_buf, "{d}", .{request.target(self.kind, device)})
                else switch (request) {
                    .percent => |percent| try std.fmt.bufPrint(&value_buf, "{d}%", .{percent}),
                    .steps => |steps| try std.fmt.bufPrint(&value_buf, "{d}%{s}", .{ @abs(steps) * step_percent, if (steps > 0) "+" else "-" }),
                    .query => unreachable,
                });
            }
            var child = try std.process.spawn(Hooks.io(server), .{ .argv = args.items, .stdin = .ignore, .stdout = .pipe, .stderr = .ignore });
            errdefer child.kill(Hooks.io(server));
            if (c.fcntl(child.stdout.?.handle, c.F_SETFL, @as(c_int, c.O_NONBLOCK)) < 0) return error.NonblockingFailed;
            self.source = try Hooks.loop(server).addFd(*Brightness, child.stdout.?.handle, .{ .readable = true }, readable, self);
            errdefer {
                self.source.?.remove();
                self.source = null;
            }
            try self.armTimer();
            errdefer self.timer.?.timerUpdate(0) catch {};
            self.watch = try Child.watch(Hooks.allocator(server), Hooks.loop(server), child.id.?, self, exited);
            self.child = child;
            self.len = 0;
            self.failed = false;
        }

        fn drain(self: *Brightness) void {
            const child = if (self.child) |*child| child else return;
            while (true) {
                var scratch: [1024]u8 = undefined;
                const got = std.c.read(child.stdout.?.handle, &scratch, scratch.len);
                if (got <= 0) break;
                const count: usize = @intCast(got);
                if (count <= self.bytes.len - self.len) {
                    @memcpy(self.bytes[self.len..][0..count], scratch[0..count]);
                    self.len += count;
                } else self.failed = true;
                // Bound event-loop work even if a broken helper writes forever.
                if (self.failed) break;
            }
            if (self.failed) self.watch.?.signal(.KILL);
        }

        fn readable(_: c_int, mask: wl.EventMask, self: *Brightness) c_int {
            drain(self);
            if (mask.hangup or mask.@"error" or self.failed) {
                if (self.source) |source| source.remove();
                self.source = null;
            }
            return 0;
        }

        fn timeout(self: *Brightness) c_int {
            if (self.waiting_session) {
                self.waiting_session = false;
                self.fallback();
                return 0;
            }
            if (self.watch) |watch| {
                self.failed = true;
                watch.signal(.KILL);
            }
            return 0;
        }

        fn exited(owner: ?*anyopaque, _: *Child, status: ?u32) void {
            const self: *Brightness = @ptrCast(@alignCast(owner.?));
            const server = self.server.?;
            // Nonblocking even when a descendant retained stdout.
            drain(self);
            self.watch = null;
            self.timer.?.timerUpdate(0) catch {};
            if (self.source) |source| source.remove();
            self.source = null;
            const child = &self.child.?;
            child.stdout.?.close(Hooks.io(server));
            self.child = null;
            const level = if (status == 0 and !self.failed) parseLevelKind(self.bytes[0..self.len], self.kind) else null;
            if (level == null) std.log.warn("brightnessctl failed or returned no backlight state", .{});
            self.finish(level);
        }

        fn discardStale(self: *Brightness) void {
            self.active = null;
            self.start(self.server.?);
        }

        fn interrupt(self: *Brightness) void {
            self.interrupted = true;
            self.finish(null);
        }

        fn finish(self: *Brightness, level: ?f32) void {
            const server = self.server.?;
            const request = self.active.?;
            self.active = null;
            self.level = level;
            self.failed = level == null;
            Hooks.changed(server, self.kind, request, level);
            self.start(server);
        }

        pub fn deinit(self: *Brightness, server: *Host) void {
            if (self.reader) |thread| thread.join();
            if (self.wake_source) |source| source.remove();
            if (self.wake_fd) |fd| _ = c.close(fd);
            if (self.timer) |timer| timer.remove();
            if (self.source) |source| source.remove();
            if (self.watch) |watch| {
                watch.signal(.KILL);
                watch.detach();
            }
            if (self.child) |child| child.stdout.?.close(Hooks.io(server));
            self.* = .{};
        }
    };
}

const Server = @import("Server.zig");
pub const Wlr = For(Server, struct {
    pub fn allowed(server: *Server) bool {
        return !server.greeter_mode;
    }
    pub fn active(server: *Server) bool {
        return if (server.session) |session| session.active else true;
    }
    pub fn allowHelper(_: *Server) bool {
        return true;
    }
    pub fn link(server: *Server) ?*Link {
        return if (server.power) |power| &power.link else null;
    }
    pub fn closing(server: *Server) bool {
        return if (server.power) |power| power.closing else true;
    }
    pub fn io(server: *Server) std.Io {
        return server.io;
    }
    pub fn loop(server: *Server) *wl.EventLoop {
        return server.wl_server.getEventLoop();
    }
    pub fn allocator(_: *Server) std.mem.Allocator {
        return @import("main.zig").gpa;
    }
    pub fn manual(server: *Server) void {
        server.power_policy.manualBrightness();
    }
    pub fn changed(server: *Server, kind: Kind, request: Request, level: ?f32) void {
        if (level) |confirmed| {
            if (request == .steps and kind == .screen) @import("osd.zig").show(server, .{ .kind = .brightness, .level = confirmed });
        } else if (request != .query) server.power_policy.failed(@import("i18n").tr("Brightness could not be changed. Check backlight support and permissions."));
        server.settingsChanged();
        if (server.locker) |lock| lock.controlsChanged();
        if (kind == .screen and request == .query and level != null) {
            if (server.idle) |idle| if (idle.dimmed and !idle.isBlanked()) server.power_policy.dim();
        }
    }
});
pub fn parseLevel(bytes: []const u8) ?f32 {
    return parseLevelKind(bytes, .screen);
}

fn parseLevelKind(bytes: []const u8, kind: Kind) ?f32 {
    var fields = std.mem.splitScalar(u8, std.mem.trim(u8, bytes, " \r\n"), ',');
    _ = fields.next() orelse return null;
    if (!std.mem.eql(u8, fields.next() orelse return null, kind.subsystem())) return null;
    const current = std.fmt.parseInt(u64, fields.next() orelse return null, 10) catch return null;
    _ = fields.next() orelse return null;
    const max = std.fmt.parseInt(u64, fields.next() orelse return null, 10) catch return null;
    if (max == 0 or current > max or fields.next() != null) return null;
    return @as(f32, @floatFromInt(current)) / @as(f32, @floatFromInt(max));
}

test "brightness result uses actual values and rejects invalid or ambiguous devices" {
    try std.testing.expectApproxEqAbs(@as(f32, 0.7), parseLevel("intel,backlight,700,70%,1000\n").?, 0.0001);
    for ([_][]const u8{ "", "dev,leds,1,1%,100", "dev,backlight,1,0%,0", "dev,backlight,101,100%,100", "a,backlight,1,1%,100\nb,backlight,1,1%,100" }) |bad| try std.testing.expectEqual(null, parseLevel(bad));
}

test "backlight steps move coarse devices, clamp at the limits and never turn the screen off" {
    const coarse: Device = .{ .current = 1, .maximum = 3 };
    const up: Request = .{ .steps = 1 };
    const down: Request = .{ .steps = -1 };
    const off: Request = .{ .percent = 0 };
    try std.testing.expectEqual(2, up.target(.screen, coarse));
    try std.testing.expectEqual(1, down.target(.screen, coarse));
    try std.testing.expectEqual(0, off.target(.keyboard, coarse));
    try std.testing.expectEqual(1, off.target(.screen, coarse));
    const panel: Device = .{ .current = 19000, .maximum = 19200 };
    try std.testing.expectEqual(19200, up.target(.screen, panel));
    try std.testing.expectEqual(18040, down.target(.screen, panel));
}

test "an automatic level gives way to a newer one, a withdrawal and another session" {
    const Fake = struct {
        const Self = @This();
        const Light = For(Self, struct {
            pub const automatic_helper = false;
            pub fn allowed(self: *Self) bool {
                return self.in_front;
            }
            pub fn active(self: *Self) bool {
                return self.in_front;
            }
            pub fn allowHelper(_: *Self) bool {
                return true;
            }
            // Never reached by what is tested here.
            pub fn link(_: *Self) ?*Link {
                return null;
            }
            pub fn closing(_: *Self) bool {
                return false;
            }
            pub fn io(_: *Self) std.Io {
                return std.testing.io;
            }
            pub fn loop(_: *Self) *wl.EventLoop {
                unreachable;
            }
            pub fn allocator(_: *Self) std.mem.Allocator {
                return std.testing.allocator;
            }
            pub fn manual(_: *Self) void {}
            pub fn changed(self: *Self, _: Kind, request: Request, level: ?f32) void {
                self.results.append(std.testing.allocator, .{ .request = request, .level = level, .interrupted = self.light.interrupted }) catch unreachable;
            }
        });
        in_front: bool = true,
        results: std.ArrayList(struct { request: Request, level: ?f32, interrupted: bool }) = .empty,
        light: Light = .{ .kind = .keyboard },
        /// As if the device was being read for `percent`.
        fn reading(self: *Self, percent: u32) void {
            self.results.clearRetainingCapacity();
            self.light = .{ .kind = .keyboard, .server = self, .active = .{ .percent = percent }, .active_auto = true };
            self.light.snapshot = .{ .current = 1, .maximum = 100 };
        }
    };
    const t = std.testing;
    var fake: Fake = .{};
    defer fake.results.deinit(t.allocator);
    // Withdrawn while the device is read: it is never asked.
    fake.reading(50);
    fake.light.cancelAuto();
    fake.light.onRead();
    try t.expect(fake.results.items.len == 1 and fake.results.items[0].interrupted);
    // Another session is in front when it is time to write.
    fake.reading(50);
    fake.in_front = false;
    fake.light.writeNative();
    try t.expect(fake.results.items.len == 1 and fake.results.items[0].interrupted and !fake.light.busy());
    fake.in_front = true;
    // Read already, and waiting for the login manager when a newer one comes:
    // the older one is not written, and the newer one starts over.
    fake.reading(50);
    fake.light.device = fake.light.snapshot;
    fake.light.waiting_session = true;
    fake.light.cancelAuto();
    fake.light.setAuto(&fake, 0.7);
    try t.expect(fake.results.items.len == 0);
    fake.light.writeNative();
    try t.expect(fake.results.items.len == 2 and fake.results.items[0].interrupted and fake.results.items[0].request.percent == 50);
    try t.expect(fake.results.items[1].request.percent == 70);
    // The newer level takes the place of the older one.
    fake.reading(50);
    fake.light.pending = .{ .percent = 1 };
    fake.light.pending_auto = true;
    fake.light.onRead();
    try t.expect(fake.results.items.len == 1 and fake.results.items[0].request.percent == 1);
    try t.expectEqual(@as(?f32, 0.01), fake.results.items[0].level);
    // No helper for an automatic level; and that is a real failure.
    fake.reading(50);
    fake.light.fallback();
    try t.expect(fake.results.items.len == 1 and !fake.results.items[0].interrupted and fake.results.items[0].level == null);
}
