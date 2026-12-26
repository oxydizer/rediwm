//! Event-driven directory listing worker for the native audio queue.
//! Directory I/O and watch registration run off the D-Bus/engine owner
//! loop. Explicit folder requests replace older pending requests; only a
//! complete successful scan may replace the queue.
const std = @import("std");
const platform = @import("platform");
const formats = @import("formats.zig");
const a = std.heap.c_allocator;
const io = std.Io.Threaded.global_single_threaded;
const watch = platform.watch;

const max_paths = 262144;
const max_path_bytes = 64 * 1024 * 1024;
const interest: watch.Flags = .{ .created = true, .deleted = true, .moved_from = true, .moved_to = true };

fn less(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.lessThan(u8, left, right);
}

const Request = struct {
    epoch: u64,
    folder: []const u8,

    fn free(self: Request) void {
        a.free(self.folder);
    }
};

pub const Result = struct {
    epoch: u64,
    // Null indicates failed/incomplete enumeration, not an empty folder.
    paths: ?[]const []const u8 = null,

    pub fn deinit(self: Result) void {
        if (self.paths) |paths| {
            for (paths) |path| a.free(path);
            a.free(paths);
        }
    }
};

fn scan(folder: []const u8) ![]const []const u8 {
    var directory = std.Io.Dir.openDirAbsolute(io.io(), folder, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return a.alloc([]const u8, 0),
        else => return err,
    };
    defer directory.close(io.io());
    var paths: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (paths.items) |path| a.free(path);
        paths.deinit(a);
    }
    var total: usize = 0;
    var entries = directory.iterate();
    while (try entries.next(io.io())) |entry| {
        if (!formats.candidate(entry.name)) continue;
        const kind = switch (entry.kind) {
            .sym_link, .unknown => blk: {
                const info = directory.statFile(io.io(), entry.name, .{}) catch |err| switch (err) {
                    error.FileNotFound => continue,
                    else => return err,
                };
                break :blk info.kind;
            },
            else => entry.kind,
        };
        if (kind != .file) continue;
        if (paths.items.len == max_paths) return error.ListingTooLarge;
        const path = try std.fs.path.join(a, &.{ folder, entry.name });
        errdefer a.free(path);
        total += path.len;
        if (total > max_path_bytes) return error.ListingTooLarge;
        try paths.append(a, path);
    }
    std.mem.sort([]const u8, paths.items, {}, less);
    return paths.toOwnedSlice(a);
}

const WatchState = struct {
    watcher: ?watch.Watcher = null,
    descriptor: watch.Watch = watch.none,
    parent: bool = false,
    dirty: bool = false,
    reset: bool = false,

    fn clear(self: *WatchState) void {
        if (self.watcher) |*w| w.deinit();
        self.* = .{};
    }

    fn install(self: *WatchState, folder: []const u8) void {
        // A new event stream avoids a stale reused inotify watch descriptor
        // crossing a folder change.
        self.clear();
        self.watcher = watch.Watcher.init() catch return;
        const w = self.watcher.?;
        if (w.add(folder, interest)) |descriptor| self.descriptor = descriptor else {
            self.parent = true;
            self.descriptor = w.addOrParent(folder, interest) orelse watch.none;
        }
    }

    fn event(self: *WatchState, ev: watch.Event) void {
        if (ev.flags.overflow) {
            self.dirty = true;
            return;
        }
        if (ev.watch != self.descriptor) return;
        if (ev.flags.lost()) {
            self.dirty = true;
            self.reset = true;
            return;
        }
        if (!ev.flags.matches(interest)) return;
        if (self.parent) {
            self.dirty = true;
            self.reset = true;
        } else if (!ev.flags.is_dir and formats.candidate(ev.name)) {
            self.dirty = true;
        }
    }
};

pub const Worker = struct {
    mutex: std.Io.Mutex = .init,
    retire: std.Io.Condition = .init,
    input: c_int,
    output: c_int,
    stopping: bool = false,
    pending: ?Request = null,
    result: ?Result = null,

    pub fn start() !*Worker {
        const self = try a.create(Worker);
        errdefer a.destroy(self);
        const input = platform.wake.create() orelse return error.WakeUnavailable;
        errdefer _ = std.posix.system.close(input);
        const output = platform.wake.create() orelse return error.WakeUnavailable;
        errdefer _ = std.posix.system.close(output);
        self.* = .{ .input = input, .output = output };
        const thread = try std.Thread.spawn(.{}, run, .{self});
        thread.detach();
        return self;
    }

    /// Stops asynchronously: the worker owns its resources from now on.
    pub fn stop(self: *Worker) void {
        self.lock();
        defer self.unlock();
        self.stopping = true;
        self.retire.signal(io.io());
        platform.wake.signal(self.input);
    }

    fn lock(self: *Worker) void {
        self.mutex.lockUncancelable(io.io());
    }

    fn unlock(self: *Worker) void {
        self.mutex.unlock(io.io());
    }

    pub fn wakeFd(self: *const Worker) c_int {
        return self.output;
    }

    /// Epoch is assigned by the runtime on folder selection or explicit
    /// refresh. All subsequent watch-driven results retain that epoch.
    pub fn request(self: *Worker, folder: []const u8, epoch: u64) !void {
        const next = Request{ .epoch = epoch, .folder = try a.dupe(u8, folder) };
        errdefer next.free();
        self.lock();
        defer self.unlock();
        if (self.stopping) return error.Stopped;
        if (self.pending) |old| old.free();
        self.pending = next;
        if (self.result) |old| old.deinit();
        self.result = null;
        platform.wake.signal(self.input);
    }

    pub fn take(self: *Worker) ?Result {
        platform.wake.drain(self.output);
        self.lock();
        defer self.unlock();
        const result = self.result;
        self.result = null;
        return result;
    }

    fn publish(self: *Worker, result: Result) void {
        self.lock();
        defer self.unlock();
        if (self.stopping or self.pending != null) {
            result.deinit();
            return;
        }
        if (self.result) |old| old.deinit();
        self.result = result;
        platform.wake.signal(self.output);
    }

    fn run(self: *Worker) void {
        var current: ?Request = null;
        defer if (current) |request_value| request_value.free();
        var state: WatchState = .{};
        defer state.clear();
        defer {
            if (self.pending) |request_value| request_value.free();
            if (self.result) |result_value| result_value.deinit();
            _ = std.posix.system.close(self.input);
            _ = std.posix.system.close(self.output);
            a.destroy(self);
        }
        var needed = false;
        while (true) {
            self.lock();
            const stopping = self.stopping;
            const request_value = self.pending;
            self.pending = null;
            self.unlock();
            if (stopping) {
                if (request_value) |value| value.free();
                return;
            }
            if (request_value) |value| {
                if (current) |old| old.free();
                current = value;
                state.install(value.folder);
                needed = true;
            }
            if (current) |value| {
                if (state.reset) state.install(value.folder);
                if (needed) {
                    needed = false;
                    const paths = scan(value.folder) catch null;
                    self.publish(.{ .epoch = value.epoch, .paths = paths });
                }
            }
            var fds = [_]std.posix.pollfd{
                .{ .fd = self.input, .events = std.posix.POLL.IN, .revents = 0 },
                .{ .fd = if (state.watcher) |w| w.fd else -1, .events = std.posix.POLL.IN, .revents = 0 },
            };
            const result = std.posix.system.poll(&fds, fds.len, -1);
            switch (std.posix.errno(result)) {
                .SUCCESS => {},
                .INTR => continue,
                else => {
                    // An unexpected descriptor failure must not free a
                    // handle still owned by the caller. Wait for stop.
                    if (current) |value| self.publish(.{ .epoch = value.epoch });
                    self.lock();
                    while (!self.stopping) self.retire.waitUncancelable(io.io(), &self.mutex);
                    self.unlock();
                    return;
                },
            }
            if (fds[0].revents != 0) platform.wake.drain(self.input);
            if (fds[1].revents != 0) {
                if (state.watcher) |w| {
                    state.dirty = false;
                    w.drainBounded(&state, WatchState.event, 4) catch {
                        state.clear();
                        state.dirty = true;
                    };
                    needed = needed or state.dirty;
                }
            }
        }
    }
};

fn wait(worker: *Worker) !Result {
    var fd = [_]std.posix.pollfd{.{ .fd = worker.wakeFd(), .events = std.posix.POLL.IN, .revents = 0 }};
    const rc = std.posix.system.poll(&fd, 1, 5000);
    if (std.posix.errno(rc) != .SUCCESS or rc <= 0) return error.ListingTimeout;
    return worker.take() orelse error.MissingListing;
}

test "player listing follows actual folder changes without periodic polling" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const folder = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(folder);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "b.wav", .data = "" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a.mp3", .data = "" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "ignored.txt", .data = "" });
    const worker = try Worker.start();
    defer worker.stop();
    try worker.request(folder, 42);
    const first = try wait(worker);
    defer first.deinit();
    try t.expectEqual(@as(u64, 42), first.epoch);
    const paths = first.paths orelse return error.ListingFailed;
    try t.expectEqual(@as(usize, 2), paths.len);
    try t.expectEqualStrings("a.mp3", std.fs.path.basename(paths[0]));
    var fd = [_]std.posix.pollfd{.{ .fd = worker.wakeFd(), .events = std.posix.POLL.IN, .revents = 0 }};
    try t.expect(std.posix.system.poll(&fd, 1, 150) == 0);
    try tmp.dir.deleteFile(t.io, "a.mp3");
    const second = try wait(worker);
    defer second.deinit();
    try t.expectEqual(@as(u64, 42), second.epoch);
    try t.expectEqual(@as(usize, 1), (second.paths orelse return error.ListingFailed).len);
}
