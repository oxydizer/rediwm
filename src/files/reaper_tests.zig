//! The reaper: a window's teardown never waits on a helper thread
//! (threading §12, "Teardown").
const std = @import("std");
const c = @import("c.zig").api;
const reaper_mod = @import("reaper.zig");
const worker_mod = @import("worker.zig");

/// A helper whose thread sits in a read that a stop request cannot cut short,
/// like a listing worker in a syscall on a hung mount.
const Parked = struct {
    gate: [2]c_int,
    thread: std.Thread = undefined,
    stop_requested: bool = false,
    order: *std.ArrayList(u8),
    tag: u8,

    fn start(self: *Parked) !void {
        self.thread = try std.Thread.spawn(.{}, park, .{self});
    }

    fn park(self: *Parked) void {
        var byte: u8 = 0;
        _ = c.read(self.gate[0], &byte, 1);
    }

    fn open(self: *Parked) void {
        const byte: u8 = 1;
        _ = c.write(self.gate[1], &byte, 1);
    }

    pub fn requestStop(self: *Parked) void {
        self.stop_requested = true;
    }

    fn finish(self: *Parked) void {
        self.thread.join();
        self.order.append(std.heap.c_allocator, self.tag) catch {};
    }
};

fn makeParked(order: *std.ArrayList(u8), tag: u8) !Parked {
    var fds: [2]c_int = undefined;
    if (c.pipe(&fds) != 0) return error.PipeFailed;
    return .{ .gate = fds, .order = order, .tag = tag };
}

fn closeGate(p: *Parked) void {
    _ = c.close(p.gate[0]);
    _ = c.close(p.gate[1]);
}

test "retiring a parked helper returns at once; the reaper joins it once it can" {
    var reaper: reaper_mod.Reaper = undefined;
    try reaper.start();
    var order: std.ArrayList(u8) = .empty;
    defer order.deinit(std.heap.c_allocator);

    var parked = try makeParked(&order, 1);
    defer closeGate(&parked);
    try parked.start();

    reaper_mod.retire(&reaper, &parked, Parked.finish);
    try std.testing.expect(parked.stop_requested);
    try std.testing.expectEqual(@as(usize, 0), reaper.finishedCount());

    parked.open();
    reaper.deinit();
    try std.testing.expectEqualSlices(u8, &.{1}, order.items);
}

test "the reaper finishes helpers in the order they were handed over" {
    var reaper: reaper_mod.Reaper = undefined;
    try reaper.start();
    var order: std.ArrayList(u8) = .empty;
    defer order.deinit(std.heap.c_allocator);

    var first = try makeParked(&order, 1);
    defer closeGate(&first);
    var second = try makeParked(&order, 2);
    defer closeGate(&second);
    try first.start();
    try second.start();

    reaper_mod.retire(&reaper, &first, Parked.finish);
    reaper_mod.retire(&reaper, &second, Parked.finish);
    second.open();
    first.open();
    reaper.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 1, 2 }, order.items);
}

test "without a reaper a helper is finished in place" {
    var order: std.ArrayList(u8) = .empty;
    defer order.deinit(std.heap.c_allocator);
    var parked = try makeParked(&order, 7);
    defer closeGate(&parked);
    try parked.start();
    parked.open();
    reaper_mod.retire(null, &parked, Parked.finish);
    try std.testing.expectEqualSlices(u8, &.{7}, order.items);
}

test "a listing worker handed to the reaper is stopped, joined and freed" {
    var reaper: reaper_mod.Reaper = undefined;
    try reaper.start();
    const worker = try worker_mod.Worker.init(std.heap.c_allocator, std.testing.io, std.process.Environ.empty, "/");
    reaper_mod.retire(&reaper, worker, worker_mod.Worker.deinit);
    reaper.deinit();
}

test "recent history commands preserve FIFO order through shutdown" {
    const recent = @import("recent.zig");
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const data_env = try std.fmt.allocPrintSentinel(a, "XDG_DATA_HOME={s}", .{root}, 0);
    defer a.free(data_env);
    const home_env = try std.fmt.allocPrintSentinel(a, "HOME={s}", .{root}, 0);
    defer a.free(home_env);
    const vars = [_:null]?[*:0]const u8{ data_env.ptr, home_env.ptr };
    const env: std.process.Environ = .{ .block = .{ .slice = &vars } };

    const first = try std.fs.path.join(a, &.{ root, "first.txt" });
    defer a.free(first);
    const second = try std.fs.path.join(a, &.{ root, "second.txt" });
    defer a.free(second);
    try tmp.dir.writeFile(io, .{ .sub_path = "first.txt", .data = "first contents" });
    try tmp.dir.writeFile(io, .{ .sub_path = "second.txt", .data = "second contents" });

    {
        const worker = try worker_mod.Worker.init(std.heap.c_allocator, io, env, root);
        defer worker.deinit();
        worker.recordOpened(first);
        try worker.clearRecent();
        worker.recordOpened(second);
        try worker.forgetRecent(second);
        worker.recordOpened(first);
        worker.requestStop();
        try std.testing.expectError(error.WorkerStopping, worker.clearRecent());
        try std.testing.expectError(error.WorkerStopping, worker.forgetRecent(first));
    }

    const entries = try recent.read(a, io, env);
    defer {
        for (entries) |entry| a.free(entry.path);
        a.free(entries);
    }
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings(first, entries[0].path);

    const first_contents = try tmp.dir.readFileAlloc(io, "first.txt", a, .limited(1024));
    defer a.free(first_contents);
    try std.testing.expectEqualStrings("first contents", first_contents);
    const second_contents = try tmp.dir.readFileAlloc(io, "second.txt", a, .limited(1024));
    defer a.free(second_contents);
    try std.testing.expectEqualStrings("second contents", second_contents);
}

test "accepted recent history clear survives immediate worker retirement" {
    const recent = @import("recent.zig");
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const data_env = try std.fmt.allocPrintSentinel(a, "XDG_DATA_HOME={s}", .{root}, 0);
    defer a.free(data_env);
    const home_env = try std.fmt.allocPrintSentinel(a, "HOME={s}", .{root}, 0);
    defer a.free(home_env);
    const vars = [_:null]?[*:0]const u8{ data_env.ptr, home_env.ptr };
    const env: std.process.Environ = .{ .block = .{ .slice = &vars } };

    const target = try std.fs.path.join(a, &.{ root, "keep.txt" });
    defer a.free(target);
    try tmp.dir.writeFile(io, .{ .sub_path = "keep.txt", .data = "preserved" });
    try recent.record(a, io, env, target);

    {
        const worker = try worker_mod.Worker.init(std.heap.c_allocator, io, env, root);
        defer worker.deinit();
        try worker.clearRecent();
        worker.requestStop();
    }

    const entries = try recent.read(a, io, env);
    defer {
        for (entries) |entry| a.free(entry.path);
        a.free(entries);
    }
    try std.testing.expectEqual(@as(usize, 0), entries.len);

    const contents = try tmp.dir.readFileAlloc(io, "keep.txt", a, .limited(1024));
    defer a.free(contents);
    try std.testing.expectEqualStrings("preserved", contents);
}
