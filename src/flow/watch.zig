//! One headless listener per display. The desktop's event stream doubles as
//! the session lifetime. Reload from an atomic state-file replacement and
//! re-baseline hardware without replaying already attached devices.
const std = @import("std");
const kit = @import("app_kit");
const c = kit.c;
const platform = @import("platform");
const ipc = @import("../app_ipc.zig");
const volumes = @import("../storage/volumes.zig");
const rules = @import("rules.zig");
const schedule = @import("schedule.zig");
const actions = @import("actions.zig");
const files = @import("files.zig");
const eq = @import("../utility.zig").eq;
const a = std.heap.c_allocator;

const Output = extern struct {
    sink: [256]u8,
    port: [128]u8,
    description: [128]u8,
};
extern fn rediflow_audio_start(fd: c_int) ?*anyopaque;
extern fn rediflow_audio_stop(monitor: *anyopaque) void;

fn lockPath(env: std.process.Environ, buf: []u8) ![:0]const u8 {
    const runtime = env.getPosix("XDG_RUNTIME_DIR") orelse return error.NoRuntimeDirectory;
    const display = env.getPosix("WAYLAND_DISPLAY") orelse return error.NoDisplay;
    const stat = platform.fs.stat(runtime.ptr) orelse return error.NoRuntimeDirectory;
    if (stat.uid != c.getuid() or stat.mode & 0o077 != 0) return error.RuntimeDirectoryNotPrivate;
    return std.fmt.bufPrintSentinel(buf, "{s}/flow-{x}.lock", .{ runtime, std.hash.Wyhash.hash(0, display) }, 0);
}

/// The owner records the loaded revision only once its desktop event stream
/// has acknowledged the subscription. An unlocked leftover file is stale.
pub fn status(env: std.process.Environ, bytes: []const u8) []const u8 {
    var buffer: [std.posix.PATH_MAX]u8 = undefined;
    const path = lockPath(env, &buffer) catch return "inactive";
    const fd = c.open(path, c.O_RDONLY | c.O_CLOEXEC | c.O_NOFOLLOW | c.O_NONBLOCK);
    if (fd < 0) return "inactive";
    defer _ = c.close(fd);
    if (c.flock(fd, c.LOCK_SH | c.LOCK_NB) == 0) return "inactive";
    var revision: u64 = 0;
    if (c.pread(fd, &revision, @sizeOf(u64), 0) != @sizeOf(u64)) return "loading";
    return if (revision == std.hash.Wyhash.hash(0, bytes)) "listening" else "loading";
}

pub fn start(env: std.process.Environ) !void {
    var buf: [platform.exe.max_path]u8 = undefined;
    try ipc.launch(env, &.{ platform.exe.siblingOrName(&buf, "rediwm-flow"), "--watch" });
}

pub fn run(init: std.process.Init, path: []const u8) !void {
    const env = init.minimal.environ;
    var buffer: [std.posix.PATH_MAX]u8 = undefined;
    const lock = c.open(try lockPath(env, &buffer), c.O_CREAT | c.O_RDWR | c.O_CLOEXEC | c.O_NOFOLLOW, @as(c_uint, 0o600));
    if (lock < 0) return error.OpenLock;
    defer _ = c.close(lock);
    if (c.flock(lock, c.LOCK_EX | c.LOCK_NB) != 0) return;
    while (true) {
        if (c.ftruncate(lock, 0) != 0) return error.LockFailed;
        var listener = Listener{ .io = init.io, .env = env };
        defer listener.deinit();
        listener.watch = try platform.watch.Watcher.init();
        listener.settings = listener.watch.add(std.fs.path.dirname(path).?, .{ .written = true, .moved_to = true, .deleted = true }) orelse return;
        var store = try rules.Store.load(init.io, env, path);
        defer store.deinit();
        if (!store.data.value.automatic()) return;
        listener.book = store.data.value;
        try listener.book.checkLaunchers(init.io, env);
        try listener.prepare();
        if (!try listener.readDesktop()) return error.SubscriptionFailed;
        const revision = std.hash.Wyhash.hash(0, store.original);
        if (c.pwrite(lock, &revision, @sizeOf(u64), 0) != @sizeOf(u64)) return error.LockFailed;
        try listener.listen();
        if (!listener.reload) return;
    }
}

const Entry = struct {
    dir: ?[]const u8 = null,
    descriptor: platform.watch.Watch = platform.watch.none,
    deadline: ?schedule.Deadline = null,
    last_launch: ?i64 = null,
    connected: bool = false,
};

const Listener = struct {
    io: std.Io,
    env: std.process.Environ,
    book: rules.Book = .{},
    entries: [rules.max_rules]Entry = @splat(.{}),
    watch: platform.watch.Watcher = .{},
    settings: platform.watch.Watch = platform.watch.none,
    reload: bool = false,
    stream: c_int = -1,
    line: std.ArrayList(u8) = .empty,
    timer: c_int = -1,
    audio: ?*anyopaque = null,
    audio_pipe: [2]c_int = .{ -1, -1 },
    usb: ?volumes.Monitor = null,
    baseline: u64 = 0,
    settings_only: bool = false,

    fn deinit(self: *Listener) void {
        if (self.usb) |monitor| monitor.stop();
        if (self.audio) |monitor| rediflow_audio_stop(monitor);
        for (self.audio_pipe) |fd| if (fd >= 0) {
            _ = c.close(fd);
        };
        if (self.stream >= 0) _ = c.close(self.stream);
        if (self.timer >= 0) _ = c.close(self.timer);
        self.line.deinit(a);
        self.watch.deinit();
        for (&self.entries) |*entry| if (entry.dir) |path| a.free(path);
    }

    fn startAudio(self: *Listener) !void {
        if (c.pipe2(&self.audio_pipe, c.O_CLOEXEC | c.O_NONBLOCK) != 0) return error.PipeFailed;
        self.audio = rediflow_audio_start(self.audio_pipe[1]) orelse {
            for (self.audio_pipe) |fd| _ = c.close(fd);
            self.audio_pipe = .{ -1, -1 };
            return error.AudioUnavailable;
        };
    }

    fn prepare(self: *Listener) !void {
        var attempted_usb = false;
        var attempted_audio = false;
        for (self.book.workflows, 0..) |rule, i| {
            if (!rule.automatic()) continue;
            const entry = &self.entries[i];
            switch (rule.trigger) {
                .screenshot, .download => {
                    const dir = files.directory(self.io, self.env, rule) catch |err| {
                        self.failed(rule, err);
                        continue;
                    };
                    entry.dir = dir;
                    entry.descriptor = self.watch.add(dir, .{ .moved_to = true, .written = true }) orelse {
                        self.failed(rule, error.FolderUnavailable);
                        continue;
                    };
                },
                .daily, .sunset => {
                    if (self.timer < 0) {
                        self.timer = c.timerfd_create(c.CLOCK_REALTIME, c.TFD_CLOEXEC | c.TFD_NONBLOCK);
                        if (self.timer < 0) return error.TimerUnavailable;
                    }
                    entry.deadline = try schedule.next(rule, c.time(null));
                },
                .usb => if (!attempted_usb) {
                    attempted_usb = true;
                    self.usb = volumes.Monitor.start();
                    if (self.usb == null) self.failed(rule, error.NoVolumeMonitor);
                },
                .headphones => if (!attempted_audio) {
                    attempted_audio = true;
                    self.startAudio() catch |err| self.failed(rule, err);
                },
                else => {},
            }
        }
        try self.arm();
        self.stream = try ipc.desktop(self.env);
        try ipc.request(self.stream, "event_stream", .{ .events = [_][]const u8{"window_opened"} });
    }

    fn arm(self: *Listener) !void {
        if (self.timer < 0) return;
        var next: i64 = std.math.maxInt(i64);
        for (&self.entries) |*entry| {
            if (entry.deadline) |deadline| next = @min(next, deadline.epoch);
        }
        var spec = std.mem.zeroes(c.struct_itimerspec);
        spec.it_value.tv_sec = next;
        const cancel = if (@hasDecl(c, "TFD_TIMER_CANCEL_ON_SET")) c.TFD_TIMER_CANCEL_ON_SET else 0;
        if (c.timerfd_settime(self.timer, c.TFD_TIMER_ABSTIME | cancel, &spec, null) != 0) return error.TimerArmFailed;
    }

    fn timed(self: *Listener) !void {
        var ticks: u64 = undefined;
        const result = c.read(self.timer, &ticks, @sizeOf(u64));
        const reset = result < 0 and std.posix.errno(result) == .CANCELED;
        const now = c.time(null);
        for (self.book.workflows, 0..) |rule, i| {
            const entry = &self.entries[i];
            const deadline = entry.deadline orelse continue;
            if (!reset and deadline.epoch > now) continue;
            entry.deadline = try schedule.next(rule, now);
            if (deadline.trigger and !reset) self.fire(i, .{});
        }
        try self.arm();
    }

    fn listen(self: *Listener) !void {
        const slot = struct {
            const settings = 0;
            const desktop = 1;
            const timer = 2;
            const audio = 3;
            const usb = 4;
        };
        var fds = [_]c.struct_pollfd{
            .{ .fd = self.watch.fd, .events = c.POLLIN },
            .{ .fd = self.stream, .events = c.POLLIN },
            .{ .fd = self.timer, .events = c.POLLIN },
            .{ .fd = self.audio_pipe[0], .events = c.POLLIN },
            .{ .fd = if (self.usb) |monitor| monitor.wakeFd() else -1, .events = c.POLLIN },
        };
        while (!self.reload) {
            const n = c.poll(&fds, fds.len, -1);
            if (n < 0) {
                if (std.posix.errno(n) == .INTR) continue;
                return error.PollFailed;
            }
            if (fds[slot.desktop].revents & (c.POLLERR | c.POLLHUP | c.POLLNVAL) != 0) return;
            if (fds[slot.settings].revents != 0) try self.watch.drainBounded(self, fileEvent, 4);
            if (self.reload) return;
            if (fds[slot.desktop].revents != 0 and !try self.readDesktop()) return;
            if (fds[slot.timer].revents != 0) try self.timed();
            if (fds[slot.audio].revents != 0) self.headphones();
            if (fds[slot.usb].revents != 0) self.drives();
        }
    }

    fn fileEvent(self: *Listener, event: platform.watch.Event) void {
        if (self.reload) return;
        if (event.flags.overflow or event.flags.lost() or (event.watch == self.settings and eq(event.name, rules.filename))) {
            self.reload = true;
            return;
        }
        if (event.flags.is_dir or (!event.flags.written and !event.flags.moved_to)) return;
        for (self.book.workflows, 0..) |rule, i| {
            const entry = &self.entries[i];
            if (entry.descriptor != event.watch or !files.complete(event.name, rule.trigger == .screenshot)) continue;
            const path = std.fs.path.join(a, &.{ entry.dir.?, event.name }) catch continue;
            defer a.free(path);
            const info = std.Io.Dir.cwd().statFile(self.io, path, .{ .follow_symlinks = false }) catch continue;
            if (info.kind == .file) self.fire(i, .{ .path = path });
        }
    }

    fn readDesktop(self: *Listener) !bool {
        var buffer: [16384]u8 = undefined;
        const n = c.read(self.stream, &buffer, buffer.len);
        if (n <= 0) return false;
        var chunks = std.mem.splitScalar(u8, buffer[0..@intCast(n)], '\n');
        while (chunks.next()) |chunk| {
            if (self.line.items.len + chunk.len > 4 * 1024 * 1024) return error.EventTooLarge;
            try self.line.appendSlice(a, chunk);
            if (chunks.index == null) break;
            defer self.line.clearRetainingCapacity();
            if (std.mem.startsWith(u8, self.line.items, "{\"StateSnapshot\"")) continue;
            const Message = struct {
                Err: ?[]const u8 = null,
                WindowOpened: ?struct { window: struct { app_id: ?[]const u8 = null } } = null,
            };
            const parsed = try std.json.parseFromSlice(Message, a, self.line.items, .{ .ignore_unknown_fields = true });
            defer parsed.deinit();
            if (parsed.value.Err) |err| {
                // Clint exposes settings changes but lacks window events.
                // Keep the session lifetime stream for independent triggers.
                if (self.settings_only or !eq(err, "Unsupported")) return error.SubscriptionDenied;
                self.settings_only = true;
                std.log.warn("Window-open triggers unavailable on this desktop", .{});
                self.line.clearRetainingCapacity();
                try ipc.request(self.stream, "event_stream", .{ .events = [_][]const u8{"settings_changed"} });
                return self.readDesktop();
            }
            const opened = parsed.value.WindowOpened orelse continue;
            const app_id = opened.window.app_id orelse continue;
            for (self.book.workflows, 0..) |rule, i| {
                if (rule.trigger == .application and eq(rule.match, app_id)) self.fire(i, .{});
            }
        }
        return true;
    }

    fn headphones(self: *Listener) void {
        var output: Output = undefined;
        if (c.read(self.audio_pipe[0], &output, @sizeOf(Output)) != @sizeOf(Output)) return;
        const sink = std.mem.sliceTo(&output.sink, 0);
        if (sink.len == 0) {
            if (self.audio) |monitor| rediflow_audio_stop(monitor);
            self.audio = rediflow_audio_start(self.audio_pipe[1]);
            if (self.audio == null) std.log.warn("Headphone triggers unavailable", .{});
            return;
        }
        const description = std.mem.sliceTo(&output.description, 0);
        for (self.book.workflows, 0..) |rule, i| {
            if (rule.trigger != .headphones) continue;
            if (rule.match.len > 0 and std.ascii.findIgnoreCase(sink, rule.match) == null and std.ascii.findIgnoreCase(description, rule.match) == null) continue;
            self.fire(i, .{ .sink = sink, .port = std.mem.sliceTo(&output.port, 0) });
        }
    }

    fn drives(self: *Listener) void {
        const monitor = self.usb orelse return;
        monitor.clearWake();
        const generation = monitor.readyGeneration();
        // The monitor wakes even for its first empty snapshot, which has
        // no changed records. The very first insertion must still fire.
        const records = monitor.takeRecords() orelse {
            self.baseline = generation;
            return;
        };
        defer volumes.freeRecords(records);
        for (self.book.workflows, 0..) |rule, i| {
            if (rule.trigger != .usb) continue;
            const entry = &self.entries[i];
            const connected = entry.connected;
            entry.connected = false;
            for (records) |*record| {
                if (!@import("backup.zig").matches(record, rule.match)) continue;
                entry.connected = true;
                const uuid = volumes.text(&record.uuid);
                if (generation != 0 and self.baseline == generation and !connected) self.fire(i, .{
                    .drive = if (uuid.len > 0) uuid else rule.match,
                    .object = volumes.text(&record.object),
                });
                break;
            }
        }
        self.baseline = generation;
    }

    fn fire(self: *Listener, i: usize, event: actions.Event) void {
        const rule = self.book.workflows[i];
        if (!rule.automatic()) return;
        if (rule.trigger == .application) {
            // Validation rejects known cycles. Also coalesce bursts from
            // programs that open several windows or use a different app ID.
            const now = platform.clock.monotonicMs();
            if (self.entries[i].last_launch) |last| if (now - last < 3000) return;
            self.entries[i].last_launch = now;
        }
        const outcome = actions.run(self.io, self.env, rule, event, null) catch |err| {
            if (err != error.SessionLocked) self.failed(rule, err);
            return;
        };
        std.log.info("RediFlow {s} {s}", .{ if (outcome == .skipped) "skipped" else "completed", rule.name });
    }

    fn failed(self: *Listener, rule: rules.Rule, err: anyerror) void {
        std.log.warn("RediFlow failed {s}: {s}", .{ rule.name, @errorName(err) });
        ipc.call(self.env, "version", struct {}{}) catch return;
        actions.notify(self.env, rule.name, rules.explain(err)) catch {};
    }
};
