//! Native player process. Audio, directory watching, preference publication
//! and D-Bus ownership are independent; the owner loop never polls playback.
const std = @import("std");
const wl = @import("wayland").server.wl;
const dbus = @import("dbus");
const wire = dbus.wire;
const platform = @import("platform");
const Controller = @import("controller.zig").Controller;
const Worker = @import("directory_worker.zig").Worker;
const settings = @import("settings_storage.zig");
const service = @import("mpris_service.zig");
const codec = @import("mpris_codec.zig");
const signals = @import("mpris_signals.zig");
const scope = @import("../session/scope_request.zig");
const session_address = @import("session_address.zig");
const log = std.log.scoped(.player);
const a = std.heap.c_allocator;

var signal_fd = std.atomic.Value(c_int).init(-1);
var stopping = std.atomic.Value(bool).init(false);

fn onSignal(_: std.posix.SIG) callconv(.c) void {
    stopping.store(true, .release);
    const fd = signal_fd.load(.acquire);
    if (fd >= 0) {
        const increment: u64 = 1;
        _ = std.posix.system.write(fd, @ptrCast(&increment), @sizeOf(u64));
    }
}

const Runtime = struct {
    controller: Controller,
    worker: *Worker,
    writer: settings.Writer = .{},
    preference_path: ?[]const u8,
    io: std.Io,
    initial_path: []const u8,
    use_scope: bool,
    publisher: signals.Publisher = .{},
    epoch: u64 = 0,
    blocked: bool = false,
    phase: enum { starting, serving, forwarded, failed } = .starting,

    fn snapshot(ptr: *anyopaque) codec.Snapshot {
        const self: *Runtime = @ptrCast(@alignCast(ptr));
        return self.controller.snapshot();
    }

    fn command(ptr: *anyopaque, cmd: service.Command) bool {
        const self: *Runtime = @ptrCast(@alignCast(ptr));
        if (self.phase != .serving or self.controller.quit) return false;
        return self.controller.command(cmd);
    }

    fn hello(ptr: ?*anyopaque, conn: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
        const self: *Runtime = @ptrCast(@alignCast(ptr.?));
        const msg = result catch {
            self.phase = .failed;
            return;
        };
        if (msg.kind != .method_return) {
            self.phase = .failed;
            return;
        }
        _ = conn.requestName(codec.service, 4, self, named) catch {
            self.phase = .failed;
        };
    }

    fn named(ptr: ?*anyopaque, conn: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
        const self: *Runtime = @ptrCast(@alignCast(ptr.?));
        const msg = result catch {
            self.phase = .failed;
            return;
        };
        var body = msg.body;
        if (msg.kind != .method_return or !std.mem.eql(u8, msg.headers.signature, "u")) {
            self.phase = .failed;
            return;
        }
        switch (body.uint32() catch 0) {
            1, 4 => {
                // Prepare the first track before another call can observe the
                // newly acquired name. No second process starts audio.
                if (self.preference_path) |path| self.writer.start(self.io, path) catch |err| {
                    log.warn("settings writer unavailable: {s}", .{@errorName(err)});
                };
                self.controller.openPath(self.initial_path) catch |err| {
                    log.warn("initial audio open failed: {s}", .{@errorName(err)});
                    self.phase = .failed;
                    return;
                };
                self.phase = .serving;
                if (self.use_scope) self.placeScope(conn) catch |err| {
                    log.warn("player scope unavailable: {s}", .{@errorName(err)});
                };
            },
            3 => self.forward(conn) catch {
                self.phase = .failed;
            },
            else => self.phase = .failed,
        }
    }

    fn forward(self: *Runtime, conn: *dbus.Connection) !void {
        const uri = try codec.fileUri(a, self.initial_path);
        defer a.free(uri);
        var body = wire.Writer{ .allocator = a };
        defer body.deinit();
        try body.string(uri);
        // Never start another instance after an ambiguous delivery failure.
        _ = try conn.callWithFlags(codec.service, codec.path, codec.player, "OpenUri", "s", &body, self, forwarded, 5000, wire.flag_no_auto_start);
    }

    fn forwarded(ptr: ?*anyopaque, _: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
        const self: *Runtime = @ptrCast(@alignCast(ptr.?));
        const msg = result catch {
            self.phase = .failed;
            return;
        };
        self.phase = if (msg.kind == .method_return and msg.headers.signature.len == 0) .forwarded else .failed;
    }

    fn placeScope(_: *Runtime, conn: *dbus.Connection) !void {
        var name: [64]u8 = undefined;
        const pid = std.c.getpid();
        const unit = try std.fmt.bufPrint(&name, "app-rediwm-player-{d}.scope", .{pid});
        var body = wire.Writer{ .allocator = a };
        defer body.deinit();
        try scope.writeStart(&body, unit, pid, null);
        _ = try conn.callWithFlags(scope.destination, scope.path, scope.interface, scope.member, scope.signature, &body, null, null, 1500, wire.flag_no_auto_start);
    }

    fn engineReady(_: c_int, _: wl.EventMask, self: *Runtime) c_int {
        self.controller.drainEngine();
        return 0;
    }

    fn listingReady(_: c_int, _: wl.EventMask, self: *Runtime) c_int {
        const result = self.worker.take() orelse return 0;
        defer result.deinit();
        if (result.epoch != self.epoch or self.controller.listing_needed or self.controller.quit) return 0;
        if (result.paths) |paths| {
            self.controller.reconcile(self.controller.tracks.beginListing(), paths) catch |err| {
                log.warn("cannot reconcile player queue: {s}", .{@errorName(err)});
            };
        }
        return 0;
    }

    fn signalReady(fd: c_int, _: wl.EventMask, self: *Runtime) c_int {
        platform.wake.drain(fd);
        if (stopping.load(.acquire)) self.controller.stop();
        return 0;
    }

    fn capacity(ptr: ?*anyopaque, _: *dbus.Connection) void {
        const self: *Runtime = @ptrCast(@alignCast(ptr.?));
        self.blocked = false;
    }

    fn pump(self: *Runtime, conn: *dbus.Connection) !void {
        if (self.controller.listing_needed and !self.controller.quit) {
            self.epoch +%= 1;
            if (self.controller.tracks.folder) |folder| self.worker.request(folder, self.epoch) catch |err| {
                log.warn("cannot request player listing: {s}", .{@errorName(err)});
            };
            self.controller.listing_needed = false;
        }
        if (self.controller.settings_dirty) {
            self.writer.submit(self.io, self.controller.playback.repeat) catch |err| {
                log.warn("cannot submit player preferences: {s}", .{@errorName(err)});
            };
            self.controller.settings_dirty = false;
        }
        if (!self.controller.changed or self.blocked) return;
        self.publisher.notify(conn, self.controller.snapshot(), self.controller.seek_serial) catch |err| switch (err) {
            error.QueueFull => {
                self.blocked = true;
                try conn.armCapacityInterest(.{ .outbound_bytes = dbus.connection.queue_limit });
                return;
            },
            else => return err,
        };
        self.controller.changed = false;
    }
};

pub fn run(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var use_scope = false;
    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        if (std.mem.eql(u8, args[index], "--scope")) {
            use_scope = true;
        } else if (std.mem.eql(u8, args[index], "--no-scope")) {
            use_scope = false;
        } else if (std.mem.eql(u8, args[index], "--")) {
            index += 1;
            break;
        } else break;
    }
    if (index >= args.len) return error.ExpectedAudioPath;
    const cwd = try std.Io.Dir.cwd().realPathFileAlloc(init.io, ".", a);
    defer a.free(cwd);
    const path = try std.fs.path.resolve(a, &.{ cwd, args[index] });
    defer a.free(path);
    platform.process.ignoreBrokenPipes();
    const preference_path = settings.resolvePath(a, init.minimal.environ) catch null;
    defer if (preference_path) |value| a.free(value);
    const loop = try wl.EventLoop.create();
    defer loop.destroy();
    const address = try session_address.resolve(a, init.minimal.environ);
    defer a.free(address);
    const conn = try dbus.Connection.open(a, loop, address);
    defer conn.destroy();
    const worker = try Worker.start();
    defer worker.stop();
    var runtime = Runtime{
        .controller = try Controller.init(a),
        .worker = worker,
        .preference_path = preference_path,
        .io = init.io,
        .initial_path = path,
        .use_scope = use_scope,
    };
    defer runtime.controller.deinit();
    defer runtime.writer.finish(init.io) catch |err| log.warn("player settings not saved: {s}", .{@errorName(err)});
    if (preference_path) |value| runtime.controller.playback.repeat = settings.loadPath(init.io, value) catch .none;
    var provider = service.Provider{ .owner = &runtime, .snapshot = Runtime.snapshot, .command = Runtime.command };
    try provider.install(conn);
    defer provider.uninstall(conn);
    try conn.registerCapacityObserverWithWake(.{ .owner = &runtime, .callback = Runtime.capacity });
    defer conn.unregisterCapacityObserver();
    const engine_source = try loop.addFd(*Runtime, runtime.controller.engine.wakeFd(), .{ .readable = true }, Runtime.engineReady, &runtime);
    defer engine_source.remove();
    const listing_source = try loop.addFd(*Runtime, worker.wakeFd(), .{ .readable = true }, Runtime.listingReady, &runtime);
    defer listing_source.remove();
    const fd = platform.wake.create() orelse return error.WakeUnavailable;
    defer _ = std.posix.system.close(fd);
    const signal_source = try loop.addFd(*Runtime, fd, .{ .readable = true }, Runtime.signalReady, &runtime);
    defer signal_source.remove();
    stopping.store(false, .release);
    signal_fd.store(fd, .release);
    const action: std.posix.Sigaction = .{ .handler = .{ .handler = onSignal }, .mask = std.posix.sigemptyset(), .flags = std.posix.SA.RESTART };
    var old_term: std.posix.Sigaction = undefined;
    var old_int: std.posix.Sigaction = undefined;
    std.posix.sigaction(.TERM, &action, &old_term);
    std.posix.sigaction(.INT, &action, &old_int);
    defer {
        signal_fd.store(-1, .release);
        std.posix.sigaction(.TERM, &old_term, null);
        std.posix.sigaction(.INT, &old_int, null);
    }
    _ = try conn.hello(&runtime, Runtime.hello);
    while (!conn.closed and runtime.phase == .starting and !stopping.load(.acquire)) {
        loop.dispatch(-1) catch |err| {
            if (!stopping.load(.acquire)) return err;
            return;
        };
    }
    if (stopping.load(.acquire) and runtime.phase != .serving) return;
    if (runtime.phase == .forwarded) return;
    if (runtime.phase != .serving) return error.PlayerStartupFailed;
    var deadline: ?i64 = null;
    while (!conn.closed) {
        try runtime.pump(conn);
        if (runtime.controller.quit) {
            if (!runtime.controller.changed and conn.write_offset == conn.write_buf.items.len) return;
            if (deadline == null) deadline = platform.clock.monotonicMs() + 3000;
            if (platform.clock.monotonicMs() >= deadline.?) return error.PlayerFlushTimeout;
            try loop.dispatch(20);
        } else {
            loop.dispatch(-1) catch |err| {
                // A POSIX signal can interrupt the blocking dispatch before
                // the wake callback runs. Still publish Stopped and flush.
                if (!stopping.load(.acquire)) return err;
                runtime.controller.stop();
            };
        }
    }
    return error.PlayerDisconnected;
}
