//! Ordered named layout persistence. Snapshot and application belong to the
//! compositor; only owned bytes and paths cross to the disk worker.
const std = @import("std");
const wl = @import("wayland").server.wl;
const Server = @import("../Server.zig");
const actions = @import("../config_runtime/actions.zig");
const persistence = @import("../workspace_persistence.zig");
const wake = @import("platform").wake;
const c = std.posix.system;
const alloc = std.heap.c_allocator;
const log = std.log.scoped(.config);
const max_pending = 32;

const Job = struct {
    arena: std.heap.ArenaAllocator,
    name: []const u8,
    path: []const u8,
    /// `scrub` takes window titles out of every layout saved earlier.
    op: enum { save, restore, scrub },
    // Null for a save whose capture must wait behind an earlier restore.
    bytes: ?[]const u8 = null,
    result: anyerror!void = error.NotFinished,

    fn destroy(self: *Job) void {
        self.arena.deinit();
        alloc.destroy(self);
    }
};

pub const Worker = struct {
    server: *Server,
    io: std.Io,
    fd: c_int,
    source: *wl.EventSource,
    thread: std.Thread,
    // Only the compositor accesses pending and active.
    pending: std.ArrayList(*Job) = .empty,
    active: ?*Job = null,
    mutex: std.Io.Mutex = .init,
    ready: std.Io.Condition = .init,
    request: ?*Job = null,
    completed: bool = false,
    closing: bool = false,

    pub fn start(server: *Server) !*Worker {
        const fd = wake.create() orelse return error.EventFdFailed;
        errdefer _ = c.close(fd);
        const self = try alloc.create(Worker);
        errdefer alloc.destroy(self);
        self.* = .{ .server = server, .io = server.io, .fd = fd, .source = undefined, .thread = undefined };
        self.source = try server.wl_server.getEventLoop().addFd(*Worker, fd, .{ .readable = true }, onReady, self);
        errdefer self.source.remove();
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        self.submit(.scrub, "") catch |err| log.warn("saved layouts: {}", .{err});
        return self;
    }

    pub fn submit(self: *Worker, op: @FieldType(Job, "op"), name: []const u8) !void {
        if (self.pending.items.len == max_pending) return error.LayoutQueueFull;
        const job = try alloc.create(Job);
        errdefer alloc.destroy(job);
        var arena = std.heap.ArenaAllocator.init(alloc);
        errdefer arena.deinit();
        const a = arena.allocator();
        const dir = std.fs.path.dirname(self.server.config.path) orelse ".";
        const path = if (op == .scrub) try std.fmt.allocPrint(a, "{s}/layouts", .{dir}) else try std.fmt.allocPrint(a, "{s}/layouts/{s}.toml", .{ dir, name });
        job.* = .{
            .arena = arena,
            .name = try a.dupe(u8, name),
            .path = path,
            .op = op,
            .bytes = if (op == .save and !self.hasPendingRestore()) try actions.captureSavedLayout(self.server, a) else null,
        };
        try self.pending.append(alloc, job);
        self.dispatch();
    }

    fn hasPendingRestore(self: *const Worker) bool {
        if (self.active) |job| if (job.op == .restore) return true;
        for (self.pending.items) |job| if (job.op == .restore) return true;
        return false;
    }

    fn dispatch(self: *Worker) void {
        while (self.active == null and self.pending.items.len != 0) {
            const job = self.pending.orderedRemove(0);
            if (job.op == .save and job.bytes == null) {
                job.bytes = actions.captureSavedLayout(self.server, job.arena.allocator()) catch |err| {
                    log.warn("save_layout '{s}': {}", .{ job.name, err });
                    job.destroy();
                    continue;
                };
            }
            self.active = job;
            self.mutex.lockUncancelable(self.io);
            self.completed = false;
            self.request = job;
            self.ready.signal(self.io);
            self.mutex.unlock(self.io);
        }
    }

    fn onReady(_: c_int, _: wl.EventMask, self: *Worker) c_int {
        var count: u64 = undefined;
        _ = c.read(self.fd, std.mem.asBytes(&count).ptr, @sizeOf(u64));
        self.mutex.lockUncancelable(self.io);
        const done = self.completed;
        self.mutex.unlock(self.io);
        if (done) self.complete();
        return 0;
    }

    fn complete(self: *Worker) void {
        const job = self.active orelse return;
        self.active = null;
        defer self.dispatch();
        defer job.destroy();

        job.result catch |err| {
            if (job.op != .restore or err != error.FileNotFound)
                log.warn("{s}_layout '{s}': {}", .{ @tagName(job.op), job.name, err });
            return;
        };
        if (job.op == .restore and self.server.locker == null and !self.server.greeter_mode) {
            actions.applyLayoutBytes(self.server, job.bytes.?) catch |err| {
                log.warn("restore_layout '{s}': {}", .{ job.name, err });
                return;
            };
            log.info("restored layout '{s}'", .{job.name});
        }
    }

    fn run(self: *Worker) void {
        while (true) {
            self.mutex.lockUncancelable(self.io);
            while (self.request == null and !self.closing) self.ready.waitUncancelable(self.io, &self.mutex);
            const next = self.request;
            self.request = null;
            self.mutex.unlock(self.io);
            const job = next orelse return;

            job.result = switch (job.op) {
                .save => if (job.bytes.?.len == 0) {} else persistence.writeSnapshot(self.io, job.path, job.bytes.?, null),
                .restore => blk: {
                    job.bytes = std.Io.Dir.cwd().readFileAlloc(self.io, job.path, job.arena.allocator(), .limited(1 << 20)) catch |err| break :blk err;
                    break :blk {};
                },
                .scrub => scrub(self.io, job.arena.allocator(), job.path),
            };

            self.mutex.lockUncancelable(self.io);
            self.completed = true;
            self.ready.broadcast(self.io);
            self.mutex.unlock(self.io);
            const one: u64 = 1;
            while (std.posix.errno(c.write(self.fd, std.mem.asBytes(&one).ptr, @sizeOf(u64))) == .INTR) {}
        }
    }

    fn scrub(io: std.Io, a: std.mem.Allocator, path: []const u8) !void {
        var folder = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| return if (err == error.FileNotFound) {} else err;
        defer folder.close(io);
        var files = folder.iterate();
        while (try files.next(io)) |entry| {
            if (!std.mem.endsWith(u8, entry.name, ".toml")) continue;
            const file = try std.fs.path.join(a, &.{ path, entry.name });
            scrubFile(io, a, file) catch |err| log.warn("saved layout '{s}' keeps its window titles: {}", .{ entry.name, err });
        }
    }

    /// Writes through a link, so a layout kept elsewhere stays there.
    fn scrubFile(io: std.Io, a: std.mem.Allocator, path: []const u8) !void {
        const stat = try std.Io.Dir.cwd().statFile(io, path, .{});
        if (stat.kind != .file) return;
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20));
        const clean = try @import("config").workspace_layout.withoutTitles(a, bytes) orelse return;
        const target = try std.Io.Dir.cwd().realPathFileAlloc(io, path, a);
        try persistence.writeSnapshot(io, target, clean, null);
    }

    /// Called only after the live event loop, with the workspace still intact.
    pub fn finish(self: *Worker) void {
        self.source.remove();
        while (self.active != null) {
            self.mutex.lockUncancelable(self.io);
            while (!self.completed) self.ready.waitUncancelable(self.io, &self.mutex);
            self.mutex.unlock(self.io);
            self.complete();
        }
        self.mutex.lockUncancelable(self.io);
        self.closing = true;
        self.ready.signal(self.io);
        self.mutex.unlock(self.io);
        self.thread.join();
        _ = c.close(self.fd);
        self.pending.deinit(alloc);
        alloc.destroy(self);
    }
};
