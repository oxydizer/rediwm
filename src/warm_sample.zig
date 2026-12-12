//! One off-thread PSS sample after a third-party application maps. Keep the
//! launch handle alive, count each process once and discard incomplete data.
const std = @import("std");
const platform = @import("platform");
const proc = @import("system_monitor/proc.zig");
const wl = @import("wayland").server.wl;
const c = @import("c");
const a = std.heap.c_allocator;
const Self = @This();

pid: i32,
handle: platform.child.Handle,
fd: c_int,
source: *wl.EventSource,
thread: std.Thread,
owner: *anyopaque,
callback: *const fn (*anyopaque, ?u64) void,
result: ?u64 = null,

pub fn start(loop: *wl.EventLoop, pid: i32, owner: *anyopaque, callback: @FieldType(Self, "callback")) !*Self {
    const job = try a.create(Self);
    errdefer a.destroy(job);
    const handle = try platform.child.Handle.open(pid);
    errdefer handle.close();
    const fd = platform.wake.create() orelse return error.WakeFailed;
    errdefer _ = c.close(fd);
    const source = try loop.addFd(*Self, fd, .{ .readable = true }, done, job);
    errdefer source.remove();
    job.* = .{ .pid = pid, .handle = handle, .fd = fd, .source = source, .thread = undefined, .owner = owner, .callback = callback };
    job.thread = try std.Thread.spawn(.{}, run, .{job});
    return job;
}

fn sample(job: *Self) ?u64 {
    if (job.handle.exited()) return null;
    var tree = proc.descendants(a, job.pid) catch return null;
    defer tree.deinit(a);
    var total = proc.processPss(job.pid) orelse return null;
    for (tree.keys()) |pid| {
        if (pid != job.pid) total +|= proc.processPss(pid) orelse return null;
    }
    if (job.handle.exited()) return null;
    return total;
}

fn run(job: *Self) void {
    job.result = job.sample();
    const one: u64 = 1;
    while (c.write(job.fd, &one, @sizeOf(u64)) < 0) {
        if (std.posix.errno(-1) != .INTR) break;
    }
}

fn done(_: c_int, _: wl.EventMask, job: *Self) c_int {
    job.thread.join();
    job.callback(job.owner, job.result);
    job.free();
    return 0;
}

fn free(job: *Self) void {
    job.source.remove();
    job.handle.close();
    _ = c.close(job.fd);
    a.destroy(job);
}

pub fn deinit(job: *Self) void {
    job.thread.join();
    job.free();
}
