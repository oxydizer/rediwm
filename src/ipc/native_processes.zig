//! Native IPC process sample lifecycle. The detached worker owns only copied
//! records and its wake descriptor; the event loop owns connection authority.
const std = @import("std");
const wl = @import("wayland").server.wl;
const p = @import("protocol.zig");
const native = @import("native_server.zig");
const platform = @import("platform");
const a = std.heap.c_allocator;

pub const Job = struct {
    arena: std.heap.ArenaAllocator,
    client: *native.Client,
    id: ?p.RequestId,
    fd: std.posix.fd_t,
    source: ?*wl.EventSource = null,
    refs: std.atomic.Value(u32) = .init(1),
    canceled: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    rows: []p.ProcessData,
    sample_ms: u32 = 0,
    failed: bool = false,
    /// The session locked meanwhile, even if it is unlocked again.
    revoked: bool = false,

    fn unref(self: *Job) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        _ = std.posix.system.close(self.fd);
        self.arena.deinit();
        a.destroy(self);
    }

    pub fn cancel(self: *Job) void {
        self.canceled.store(true, .release);
        if (self.source) |source| source.remove();
        self.source = null;
        self.unref();
    }

    fn run(self: *Job) void {
        defer self.unref();
        self.sample_ms = (sampling: {
            break :sampling @import("process_sampling.zig").take(self.arena.allocator(), self.rows, &self.canceled) catch {
                self.failed = true;
                break :sampling 0;
            };
        }) orelse return;
        if (self.canceled.load(.acquire)) return;
        self.done.store(true, .release);
        platform.wake.signal(self.fd);
    }

    fn ready(_: c_int, _: wl.EventMask, self: *Job) c_int {
        if (!self.done.load(.acquire)) return 0;
        const client = self.client;
        // Detach before delivery, which could close the client. Only this
        // event-loop callback can read the completed sample.
        client.process_job = null;
        const response: p.Response = if (self.revoked)
            .{ .err = "SessionLocked" }
        else if (self.failed)
            .{ .err = "ProcessSampleFailed" }
        else
            .{ .ok = .{ .processes = .{ .processes = self.rows, .sample_ms = self.sample_ms } } };
        client.server.respond(.{ .client = client.id, .request = self.id }, response);
        self.cancel();
        return 0;
    }
};

pub fn start(client: *native.Client, id: ?p.RequestId) !void {
    if (client.process_job != null) return error.ProcessSampleBusy;
    var pending: usize = 0;
    for (client.server.clients.items) |peer| {
        if (peer.process_job != null) pending += 1;
    }
    if (pending >= 4) return error.ProcessSampleBusy;
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const owned = arena.allocator();
    const port = &client.server.port;
    const snapshot = try port.query(port.context, owned, .windows);
    if (snapshot != .ok or snapshot.ok != .windows) return error.Unavailable;
    var rows: std.ArrayList(p.ProcessData) = .empty;
    if (snapshot.ok.windows.len > 4096) return error.TooManyProcesses;
    for (snapshot.ok.windows) |window| {
        // The native WindowData PID is the actual Wayland peer credential,
        // not a client-published hint or the Xwayland bridge PID.
        const pid = window.pid orelse continue;
        if (pid <= 0) continue;
        const found = for (rows.items) |*row| {
            if (row.pid == pid) break row;
        } else null;
        if (found) |row| {
            const ids = try owned.alloc(u64, row.window_ids.len + 1);
            @memcpy(ids[0..row.window_ids.len], row.window_ids);
            ids[ids.len - 1] = window.id;
            row.window_ids = ids;
        } else {
            const ids = try owned.alloc(u64, 1);
            ids[0] = window.id;
            try rows.append(owned, .{ .pid = pid, .app_id = try owned.dupe(u8, window.app_id orelse ""), .window_ids = ids });
        }
    }
    const caller: native.Caller = try (native.Caller{ .client = client.id, .request = id }).own(owned);
    const fd = platform.wake.create() orelse return error.EventFdFailed;
    errdefer _ = std.posix.system.close(fd);
    const job = try a.create(Job);
    errdefer a.destroy(job);
    job.* = .{ .arena = arena, .client = client, .id = caller.request, .fd = fd, .rows = rows.items };
    job.source = try client.server.loop.addFd(*Job, fd, .{ .readable = true }, Job.ready, job);
    errdefer job.source.?.remove();
    job.refs.store(2, .release);
    const thread = try std.Thread.spawn(.{}, Job.run, .{job});
    thread.detach();
    client.process_job = job;
}
