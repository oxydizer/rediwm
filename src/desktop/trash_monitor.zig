//! Observe the native home Trash without borrowing compositor state or I/O.
const std = @import("std");
const c = @import("c_gfx");
const platform = @import("platform");
const trash = @import("../files/trash.zig");
const watch = platform.watch;
const a = std.heap.c_allocator;

pub const State = packed struct(u8) {
    presence: trash.Presence = .unknown,
    last_full: bool = false,
    stopped: bool = false,
    _: u4 = 0,
};

const Probe = struct {
    context: ?*anyopaque = null,
    read: *const fn (?*anyopaque, [:0]const u8) trash.Presence = readPresence,

    fn readPresence(_: ?*anyopaque, path: [:0]const u8) trash.Presence {
        return trash.presence(path);
    }
};

pub const Monitor = struct {
    path: [:0]const u8,
    ready_fd: c_int,
    stop_fd: c_int,
    state: std.atomic.Value(u8) = .init(@bitCast(State{})),
    refs: std.atomic.Value(u32) = .init(2),

    pub fn start(path: []const u8) !*Monitor {
        return startWithProbe(path, .{});
    }

    fn startWithProbe(path: []const u8, probe: Probe) !*Monitor {
        const owned_path = try a.dupeSentinel(u8, path, 0);
        errdefer a.free(owned_path);
        const ready_fd = platform.wake.create() orelse return error.WakeUnavailable;
        errdefer _ = c.close(ready_fd);
        const stop_fd = platform.wake.create() orelse return error.WakeUnavailable;
        errdefer _ = c.close(stop_fd);
        const self = try a.create(Monitor);
        errdefer a.destroy(self);
        self.* = .{ .path = owned_path, .ready_fd = ready_fd, .stop_fd = stop_fd };
        const thread = try std.Thread.spawn(.{}, run, .{ self, probe });
        thread.detach();
        return self;
    }

    pub fn current(self: *const Monitor) State {
        return @bitCast(self.state.load(.acquire));
    }

    /// The caller stops polling ready_fd before relinquishing ownership.
    /// The observer may still be in a filesystem call, with only its own
    /// descriptors and path. A later desktop uses a separate monitor.
    pub fn stop(self: *Monitor) void {
        const stop_bit: u8 = @bitCast(State{ .stopped = true });
        _ = self.state.fetchOr(stop_bit, .acq_rel);
        signal(self.stop_fd);
        self.release();
    }

    fn release(self: *Monitor) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        _ = c.close(self.ready_fd);
        _ = c.close(self.stop_fd);
        a.free(self.path);
        a.destroy(self);
    }

    fn publish(self: *Monitor, presence: trash.Presence) void {
        const previous = self.current();
        if (previous.stopped or previous.presence == presence) return;
        const next = State{
            .presence = presence,
            .last_full = if (presence == .unknown) previous.last_full else presence == .full,
        };
        if (self.state.cmpxchgStrong(@bitCast(previous), @bitCast(next), .acq_rel, .acquire) == null)
            signal(self.ready_fd);
    }

    fn run(self: *Monitor, probe: Probe) void {
        defer self.release();
        var watcher = watch.Watcher.init() catch {
            if (!self.current().stopped) self.publish(probe.read(probe.context, self.path));
            return;
        };
        defer watcher.deinit();
        var paths: Watches = .{};
        var needs_read = true;
        while (!self.current().stopped) {
            if (needs_read) {
                paths.arm(watcher, self.path);
                if (self.current().stopped) return;
                const presence = probe.read(probe.context, self.path);
                // Changes during the read invalidate the answer, including
                // replacement of a directory we had just opened.
                if (paths.changed(watcher) catch break) continue;
                self.publish(presence);
                needs_read = false;
            }
            var fds = [_]c.struct_pollfd{
                .{ .fd = self.stop_fd, .events = c.POLLIN, .revents = 0 },
                .{ .fd = watcher.fd, .events = c.POLLIN, .revents = 0 },
            };
            switch (std.posix.errno(c.poll(&fds, fds.len, -1))) {
                .SUCCESS => {},
                .INTR => continue,
                else => break,
            }
            if (fds[0].revents != 0) return;
            if (fds[1].revents & c.POLLIN == 0) break;
            needs_read = paths.changed(watcher) catch break;
        }
        self.publish(.unknown);
    }
};

fn signal(fd: c_int) void {
    const one: u64 = 1;
    while (std.posix.errno(c.write(fd, &one, @sizeOf(u64))) == .INTR) {}
}

const Watches = struct {
    const entries: watch.Flags = .{ .created = true, .deleted = true, .moved_from = true, .moved_to = true };
    const interest: watch.Flags = .{ .created = true, .deleted = true, .moved_from = true, .moved_to = true, .attrib = true };

    files: watch.Watch = watch.none,
    parent: watch.Watch = watch.none,
    child_name: []const u8 = "",

    fn arm(self: *Watches, watcher: watch.Watcher, path: []const u8) void {
        var next: Watches = .{};
        var child = path;
        // The Trash root can be missing. Follow creation down from the
        // nearest watchable ancestor, filtering out unrelated siblings.
        while (std.fs.path.dirname(child)) |parent| {
            if (watcher.add(parent, interest)) |id| {
                next.parent = id;
                // Probe down again with the ancestor armed. This closes the
                // gap where creation could precede installing its watch.
                var prefix = parent;
                while (true) {
                    const remaining = std.mem.trimStart(u8, path[prefix.len..], "/");
                    const split = std.mem.indexOfScalar(u8, remaining, '/') orelse {
                        next.child_name = remaining;
                        break;
                    };
                    next.child_name = remaining[0..split];
                    prefix = path[0 .. path.len - remaining.len + split];
                    const deeper = watcher.add(prefix, interest) orelse break;
                    if (next.parent != deeper and next.parent != self.parent and next.parent != self.files)
                        watcher.remove(next.parent);
                    next.parent = deeper;
                }
                break;
            }
            child = parent;
        }
        next.files = watcher.add(path, interest) orelse watch.none;
        for ([_]watch.Watch{ self.files, self.parent }) |old| {
            if (old != watch.none and old != next.files and old != next.parent) watcher.remove(old);
        }
        self.* = next;
    }

    fn changed(self: *const Watches, watcher: watch.Watcher) !bool {
        const Batch = struct {
            paths: *const Watches,
            dirty: bool = false,

            fn event(batch: *@This(), ev: watch.Event) void {
                if (ev.flags.overflow) batch.dirty = true;
                if (ev.watch == batch.paths.files) {
                    batch.dirty = batch.dirty or ev.flags.lost() or
                        (if (ev.name.len == 0) ev.flags.isChange() else ev.flags.matches(entries));
                }
                if (ev.watch == batch.paths.parent) {
                    batch.dirty = batch.dirty or ev.flags.lost() or
                        (if (ev.name.len == 0) ev.flags.isChange() else
                            std.mem.eql(u8, ev.name, batch.paths.child_name) and ev.flags.isChange());
                }
            }
        };
        var batch: Batch = .{ .paths = self };
        try watcher.drainBounded(&batch, Batch.event, 8);
        return batch.dirty;
    }
};

test "Trash observer discards a read invalidated by events or stop" {
    const T = struct {
        entered: c_int,
        resume_read: c_int,
        calls: usize = 0,

        fn sample(context: ?*anyopaque, path: [:0]const u8) trash.Presence {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            const presence = trash.presence(path);
            self.calls += 1;
            if (self.calls == 1) {
                signal(self.entered);
                // Keep the test bounded even if retirement mistakenly joins.
                if (!readable(self.resume_read, 3000)) return .unknown;
            }
            return presence;
        }

        fn readable(fd: c_int, timeout: c_int) bool {
            var slot: c.struct_pollfd = .{ .fd = fd, .events = c.POLLIN, .revents = 0 };
            return c.poll(@ptrCast(&slot), 1, timeout) > 0 and slot.revents & c.POLLIN != 0;
        }

        fn awaitExit(monitor: *const Monitor) void {
            const deadline = platform.clock.monotonicMs() + 3000;
            while (monitor.refs.load(.acquire) > 1) {
                if (platform.clock.monotonicMs() >= deadline) @panic("retired Trash observer did not exit");
                std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake) catch {};
            }
        }
    };
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    for ([_]bool{ false, true }) |stop_during_read| {
        try tmp.dir.writeFile(io, .{ .sub_path = "payload", .data = "" });
        const entered = platform.wake.create() orelse return error.WakeUnavailable;
        defer _ = c.close(entered);
        const resume_read = platform.wake.create() orelse return error.WakeUnavailable;
        defer _ = c.close(resume_read);
        var gate: T = .{ .entered = entered, .resume_read = resume_read };
        const monitor = try Monitor.startWithProbe(path, .{ .context = &gate, .read = T.sample });
        _ = monitor.refs.fetchAdd(1, .monotonic);
        var stopped = false;
        defer {
            if (!stopped) monitor.stop();
            signal(resume_read);
            T.awaitExit(monitor);
            monitor.release();
        }

        try std.testing.expect(T.readable(entered, 3000));
        try tmp.dir.deleteFile(io, "payload");
        if (stop_during_read) {
            monitor.stop();
            stopped = true;
            try std.testing.expectEqual(@as(u32, 2), monitor.refs.load(.acquire));
            signal(resume_read);
            T.awaitExit(monitor);
            try std.testing.expect(!T.readable(monitor.ready_fd, 0));
            try std.testing.expectEqual(trash.Presence.unknown, monitor.current().presence);
        } else {
            for (0..12) |_| {
                try tmp.dir.writeFile(io, .{ .sub_path = "payload", .data = "" });
                try tmp.dir.deleteFile(io, "payload");
            }
            signal(resume_read);
            try std.testing.expect(T.readable(monitor.ready_fd, 3000));
            var updates: u64 = 0;
            try std.testing.expectEqual(@as(isize, @sizeOf(u64)), c.read(monitor.ready_fd, &updates, @sizeOf(u64)));
            try std.testing.expectEqual(@as(u64, 1), updates);
            try std.testing.expectEqual(trash.Presence.empty, monitor.current().presence);
        }
    }
}

test {
    _ = @import("trash_monitor_tests.zig");
}
