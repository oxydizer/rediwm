//! Deletion jobs: Delete, Move to Trash, Empty Trash and deleting from the
//! Trash view (docs/plans/files-io-threading-and-ownership.md §8, audit U4 to
//! U6). They are service jobs, not Manager jobs: there is no tree to plan,
//! only paths handed to `rm` or `gio`, or Trash entries removed with their
//! metadata.
//!
//! Each job runs on a worker of this pool, never on the coordinator or a
//! window. The worker works through the paths in small batches, so the job
//! reports progress per batch and a cancel takes effect between batches; a
//! running child is terminated when the job is cancelled.
//!
//! Like every worker task, a job carries an immutable, independently owned
//! payload, reads no Manager state and performs no lifecycle transition. The
//! only shared state is its `Control`, written by the worker with atomics and
//! read by the coordinator.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const platform = @import("platform");
const io_service = @import("io_service.zig");
const io_workers = @import("io_workers.zig");
const trash = @import("trash.zig");

pub const JobId = io_service.JobId;

/// Two workers: one deletion stalled on a hung mount leaves the other free.
pub const worker_count = 2;
/// While workers are stuck, up to this many run (worker-pools §4.3).
pub const worker_cap = 6;
/// Deletion jobs are live jobs, so the live table bounds them.
pub const capacity = io_service.max_live_jobs;
/// Paths per `rm` or `gio` run: progress and cancellation granularity,
/// against the cost of a process per batch.
pub const batch_size = 32;
/// How often a worker checks a running child and the cancel flag.
const child_poll_ms = 20;

/// Shared between the coordinator, which owns it, and the worker running the
/// job.
pub const Control = struct {
    cancel: std.atomic.Value(bool) = .init(false),
    started: std.atomic.Value(bool) = .init(false),
    done_items: std.atomic.Value(u64) = .init(0),
};

pub const Task = struct {
    job_id: JobId,
    /// The submit's payload, moved out of the command. Always `.deletion`.
    payload: *io_service.OwnedPayload,
    control: *Control,
};

pub const Outcome = struct {
    state: io_service.JobState,
    err: ?anyerror = null,
};

pub const Result = struct {
    job_id: JobId,
    payload: *io_service.OwnedPayload,
    outcome: Outcome,
};

pub const Pool = io_workers.WorkerPool(Task, Result);

pub const Context = struct {
    allocator: Allocator,
    /// For spawning `rm` and `gio`; workers only spawn, never wait through it.
    io: std.Io,
};

pub fn create(context: *Context) !*Pool {
    return Pool.initElastic(context.allocator, worker_count, worker_cap, capacity, context, execute, discard);
}

/// How many items the job counts in its progress.
pub fn itemCount(request: *const io_service.DeletionRequest) u64 {
    return if (request.kind == .empty_trash) 1 else request.paths.len;
}

fn execute(raw_context: ?*anyopaque, task: Task) Result {
    const context: *Context = @ptrCast(@alignCast(raw_context.?));
    task.control.started.store(true, .release);
    const request = &task.payload.data.deletion;
    return .{
        .job_id = task.job_id,
        .payload = task.payload,
        .outcome = run(context, request, task.control),
    };
}

fn discard(_: ?*anyopaque, result: Result) void {
    result.payload.deinit();
}

const Tally = struct {
    done: u64 = 0,
    failed: u64 = 0,
};

fn run(context: *Context, request: *const io_service.DeletionRequest, control: *Control) Outcome {
    var tally: Tally = .{};
    if (request.expected_incarnations) |identities| {
        if ((request.kind != .delete and request.kind != .trash) or identities.len != request.paths.len)
            return .{ .state = .failed, .err = error.StaleTransferSource };
        for (request.paths, identities) |path, identity| {
            if (control.cancel.load(.acquire)) return .{ .state = .cancelled };
            checkIdentity(context.allocator, path, identity) catch |err| return .{ .state = .failed, .err = err };
        }
    }
    const err: ?anyerror = switch (request.kind) {
        .delete, .trash => runBatches(context, request, control, &tally),
        .empty_trash => emptyTrash(context, request, control, &tally),
        .delete_from_trash => deleteFromTrash(context, request, control, &tally),
    };
    const total = itemCount(request);
    if (control.cancel.load(.acquire) and tally.done < total) return .{ .state = .cancelled };
    if (err) |failure| if (tally.done == 0) return .{ .state = .failed, .err = failure };
    if (err) |failure| return .{ .state = .completed_with_errors, .err = failure };
    if (tally.failed == 0) return .{ .state = .completed };
    if (tally.failed >= total) return .{ .state = .failed, .err = err orelse error.DeletionFailed };
    return .{ .state = .completed_with_errors, .err = err orelse error.DeletionFailed };
}

/// `rm -r` or `gio trash` over the paths, a batch at a time. Returns the
/// error that stopped the job early (a missing program), or null.
fn runBatches(context: *Context, request: *const io_service.DeletionRequest, control: *Control, tally: *Tally) ?anyerror {
    // GNU rm takes `--interactive=never`; FreeBSD's rm only has `-f`.
    const never_prompt = if (builtin.os.tag == .linux) "--interactive=never" else "-f";
    const prefix: []const []const u8 = if (request.kind == .delete)
        &.{ "rm", "-r", never_prompt, "--" }
    else
        &.{ "gio", "trash", "--" };
    var argv: [4 + batch_size][]const u8 = undefined;
    @memcpy(argv[0..prefix.len], prefix);

    var index: usize = 0;
    while (index < request.paths.len) {
        if (control.cancel.load(.acquire)) return null;
        // Protected operands retain their original identity. This is a
        // sequential fence, not atomic authorization of the child process.
        if (request.expected_incarnations) |identities|
            checkIdentity(context.allocator, request.paths[index], identities[index]) catch |err| return err;
        const limit: usize = if (request.expected_incarnations != null) 1 else batch_size;
        const batch = request.paths[index..@min(index + limit, request.paths.len)];
        for (batch, 0..) |path, i| argv[prefix.len + i] = path;
        switch (runChild(context.io, argv[0 .. prefix.len + batch.len], control)) {
            .ok => tally.done += batch.len,
            .failed => {
                tally.done += batch.len;
                tally.failed += batch.len;
            },
            .cancelled => return null,
            .missing => return if (request.kind == .trash) error.GioNotAvailable else error.DeletionFailed,
            .spawn_failed => {
                tally.done += batch.len;
                tally.failed += batch.len;
            },
        }
        control.done_items.store(tally.done, .release);
        index += batch.len;
    }
    return null;
}

extern "c" fn rediwm_trash_empty(root: [*:0]const u8, cancel: ?*const fn (?*anyopaque) callconv(.c) c_int, context: ?*anyopaque) c_int;

fn trashCancelled(raw: ?*anyopaque) callconv(.c) c_int {
    const control: *Control = @ptrCast(@alignCast(raw.?));
    return @intFromBool(control.cancel.load(.acquire));
}

pub fn emptyNative(allocator: Allocator, files_dir: []const u8, control: *Control) !void {
    if (builtin.os.tag != .linux) return error.UnsupportedPlatform;
    if (!std.fs.path.isAbsolute(files_dir) or !std.mem.eql(u8, std.fs.path.basename(files_dir), "files"))
        return error.MissingTrashDirectory;
    const root = std.fs.path.dirname(files_dir) orelse return error.MissingTrashDirectory;
    const root_z = try allocator.dupeSentinel(u8, root, 0);
    defer allocator.free(root_z);
    if (rediwm_trash_empty(root_z, trashCancelled, control) != 0) return error.TrashFailed;
}

fn emptyTrash(context: *Context, request: *const io_service.DeletionRequest, control: *Control, tally: *Tally) ?anyerror {
    if (builtin.os.tag == .linux) {
        const dir = request.trash_dir orelse return error.MissingTrashDirectory;
        emptyNative(context.allocator, dir, control) catch |err| return err;
        tally.done = 1;
        control.done_items.store(1, .release);
        return null;
    }
    switch (runChild(context.io, &.{ "gio", "trash", "--empty" }, control)) {
        .ok => {},
        .cancelled => return null,
        .missing => return error.GioNotAvailable,
        .failed, .spawn_failed => {
            tally.done = 1;
            tally.failed = 1;
            control.done_items.store(1, .release);
            return error.TrashFailed;
        },
    }
    // gio empties Trash; sweep what it leaves, so no metadata outlives its item.
    if (request.trash_dir) |dir| trash.sweepOrphans(context.allocator, dir);
    tally.done = 1;
    control.done_items.store(1, .release);
    return null;
}

/// Only top-level entries of the Trash have metadata and may go this way;
/// any other path counts as a failure.
fn deleteFromTrash(context: *Context, request: *const io_service.DeletionRequest, control: *Control, tally: *Tally) ?anyerror {
    const dir = request.trash_dir orelse return error.MissingTrashDirectory;
    for (request.paths) |path| {
        if (control.cancel.load(.acquire)) return null;
        const parent = std.fs.path.dirname(path) orelse "";
        const ok = std.mem.eql(u8, parent, dir) and
            trash.deleteMany(context.allocator, dir, &.{std.fs.path.basename(path)}).failed == 0;
        tally.done += 1;
        if (!ok) tally.failed += 1;
        control.done_items.store(tally.done, .release);
    }
    return null;
}

pub const ChildOutcome = enum { ok, failed, cancelled, missing, spawn_failed };

/// Runs `argv` to completion, polling so a cancel can terminate it. Never
/// blocks in a wait: the child is collected with WNOHANG.
pub fn runChild(io: std.Io, argv: []const []const u8, control: *Control) ChildOutcome {
    var child = std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch |err| return if (err == error.FileNotFound) .missing else .spawn_failed;
    const pid = child.id.?;
    // Collected below; the Child must not wait or kill again.
    child.id = null;
    var terminated = false;
    while (true) {
        if (platform.child.reap(pid)) |status| {
            if (terminated) return .cancelled;
            return if (status == 0) .ok else .failed;
        }
        if (!terminated and control.cancel.load(.acquire)) {
            _ = std.posix.system.kill(pid, .TERM);
            terminated = true;
        }
        _ = std.posix.system.poll(&.{}, 0, child_poll_ms);
    }
}



fn checkIdentity(allocator: Allocator, path: []const u8, expected: @import("app_model.zig").SearchIncarnation) !void {
    const name = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(name);
    const discovery = @import("io_discovery.zig");
    const observed = discovery.inspectStatAt(@import("c_gfx").AT_FDCWD, name) orelse return error.StaleTransferSource;
    if (!discovery.matchesIncarnation(expected, observed)) return error.StaleTransferSource;
}

test "protected deletion rejects entire stale selection before dispatch" {
    const allocator = std.testing.allocator;
    const support = @import("io_coordinator_test_support.zig");
    var buffer: [128]u8 = undefined;
    const root = try support.makeTempDir(&buffer);
    defer @import("ops.zig").deleteRecursive(allocator, root) catch {};
    const source = try support.join(allocator, root, "source");
    defer allocator.free(source);
    const old = try support.join(allocator, root, "old");
    defer allocator.free(old);
    const other = try support.join(allocator, root, "other");
    defer allocator.free(other);
    try support.writeFile(source, "original");
    try support.writeFile(other, "other");
    const source_z = try support.allocZ(allocator, source);
    defer allocator.free(source_z);
    const old_z = try support.allocZ(allocator, old);
    defer allocator.free(old_z);
    const discovery = @import("io_discovery.zig");
    const observed = discovery.inspectStatAt(@import("c_gfx").AT_FDCWD, source_z) orelse return error.StatFailed;
    const expected: @import("app_model.zig").SearchIncarnation = .{
        .device = observed.device_id,
        .inode = observed.inode_id,
        .birthtime_valid = observed.birthtime_valid,
        .seconds = if (observed.birthtime_valid) observed.birthtime_sec else observed.ctime_sec,
        .nanoseconds = if (observed.birthtime_valid) observed.birthtime_nsec else observed.ctime_nsec,
    };

    const other_z = try support.allocZ(allocator, other);
    defer allocator.free(other_z);
    const other_stat = discovery.inspectStatAt(@import("c_gfx").AT_FDCWD, other_z) orelse return error.StatFailed;
    const other_identity: @import("app_model.zig").SearchIncarnation = .{
        .device = other_stat.device_id,
        .inode = other_stat.inode_id,
        .birthtime_valid = other_stat.birthtime_valid,
        .seconds = if (other_stat.birthtime_valid) other_stat.birthtime_sec else other_stat.ctime_sec,
        .nanoseconds = if (other_stat.birthtime_valid) other_stat.birthtime_nsec else other_stat.ctime_nsec,
    };
    if (@import("c_gfx").rename(source_z, old_z) != 0) return error.RenameFailed;
    try support.writeFile(source, "replacement");
    const payload = try io_service.OwnedPayload.createDeletion(allocator, .delete, &.{ other, source }, null);
    defer payload.deinit();
    payload.data.deletion.expected_incarnations = try allocator.dupe(@import("app_model.zig").SearchIncarnation, &.{ other_identity, expected });
    var context: Context = .{ .allocator = allocator, .io = std.testing.io };
    for ([_]io_service.DeletionKind{ .delete, .trash }) |kind| {
        payload.data.deletion.kind = kind;
        var control: Control = .{};
        const outcome = run(&context, &payload.data.deletion, &control);
        try std.testing.expectEqual(io_service.JobState.failed, outcome.state);
        try std.testing.expectEqual(@as(?anyerror, error.StaleTransferSource), outcome.err);
        try std.testing.expectEqual(@as(u64, 0), control.done_items.load(.acquire));
        try std.testing.expect(support.pathExists(other));
        try std.testing.expect(support.pathExists(source));
        try std.testing.expect(support.pathExists(old));
    }
    const positive = try io_service.OwnedPayload.createDeletion(allocator, .delete, &.{other}, null);
    defer positive.deinit();
    positive.data.deletion.expected_incarnations = try allocator.dupe(@import("app_model.zig").SearchIncarnation, &.{other_identity});
    var control: Control = .{};
    const outcome = run(&context, &positive.data.deletion, &control);
    try std.testing.expectEqual(io_service.JobState.completed, outcome.state);
    try std.testing.expect(!support.pathExists(other));
    try std.testing.expect(support.pathExists(source));
    try std.testing.expect(support.pathExists(old));
}
