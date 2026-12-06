//! Resource ownership on the coordinator: window-owned resources and borrows
//! (docs/plans/files-io-service-architecture.md §6). Methods of `Coordinator`,
//! aliased there.
const std = @import("std");
const c = @import("c_gfx");
const io_service = @import("io_service.zig");
const io_runtime = @import("io_runtime.zig");
const io_resource_ledger = @import("io_resource_ledger.zig");
const io_service_tasks = @import("io_service_tasks.zig");
const Coordinator = @import("io_coordinator.zig").Coordinator;

const JobId = io_service.JobId;

/// Component-aware lexical containment. Staging paths are private absolute
/// roots and transfer sources retain the exact paths handed to the window.
fn pathIsWithin(root_value: []const u8, candidate: []const u8) bool {
    const root = std.mem.trimEnd(u8, root_value, "/");
    if (root.len == 0) return false;
    if (!std.mem.startsWith(u8, candidate, root)) return false;
    if (candidate.len == root.len) return true;
    return root[root.len - 1] == '/' or candidate[root.len] == '/';
}

/// Reserve every archive-staging root referenced by this transfer before
/// its preparation task is dispatched. A single hold covers all source paths
/// under the same staging root.
pub fn acquireStagingHolds(
    self: *Coordinator,
    job_id: JobId,
    sources: anytype,
) !void {
    var handles: std.ArrayList(io_resource_ledger.Handle) = .empty;
    errdefer {
        for (handles.items) |handle| {
            _ = self.runtime.resource_ledger.releaseJobHold(handle, job_id) catch unreachable;
        }
        handles.deinit(self.allocator);
    }

    var iterator = self.window_held.iterator();
    while (iterator.next()) |entry| {
        const handle = io_resource_ledger.Handle{ .id = entry.key_ptr.* };
        // A receiving window may consume another window's clipboard/drag
        // staging. Ownership and admission are independent of submit origin.
        if (self.runtime.resource_ledger.holderOf(handle) == null) continue;

        var used = false;
        for (sources) |source| {
            if (pathIsWithin(entry.value_ptr.path, source.path)) {
                used = true;
                break;
            }
        }
        if (!used) continue;

        try handles.append(self.allocator, handle);
        self.runtime.resource_ledger.holdForJob(handle, job_id) catch |err| {
            _ = handles.pop();
            return err;
        };
    }

    if (handles.items.len == 0) {
        handles.deinit(self.allocator);
        return;
    }
    try self.job_staging_holds.ensureUnusedCapacity(self.allocator, 1);
    self.job_staging_holds.putAssumeCapacity(job_id, handles);
    // Ownership of the list moved into the per-job registry.
    handles = .empty;
}

/// Drop a transfer's staging holds only after the Manager reports terminal.
/// The caller then pumps pending disposals so the final hold can release a
/// window-owned tree to the cleanup worker.
pub fn releaseJobStagingHolds(self: *Coordinator, job_id: JobId) void {
    const handles = self.job_staging_holds.getPtr(job_id) orelse return;
    var index: usize = 0;
    while (index < handles.items.len) {
        const handle = handles.items[index];
        _ = self.runtime.resource_ledger.releaseJobHold(handle, job_id) catch |err| {
            std.log.err("Files job {d} could not release staging hold {d}: {s}", .{
                job_id, handle.id, @errorName(err),
            });
            index += 1;
            continue;
        };
        _ = handles.orderedRemove(index);
    }
    if (handles.items.len == 0) {
        const removed = self.job_staging_holds.fetchRemove(job_id).?;
        var released = removed.value;
        released.deinit(self.allocator);
    }
}

/// A disposal request may be waiting for one or more transfer jobs. Once its
/// final hold is gone, retain the cleanup path and return ownership to the
/// coordinator; the existing retryable staging worker lane does the deletion.
pub fn pumpPendingWindowDisposals(self: *Coordinator) void {
    const ledger = &self.runtime.resource_ledger;
    var index: usize = 0;
    while (index < ledger.records.items.len) {
        const record = ledger.records.items[index];
        index += 1;
        if (record.owner != .window or !ledger.isDisposalPending(record.handle)) continue;
        if (ledger.hasJobHolds(record.handle)) continue;
        if (self.staging_cleanups.contains(record.handle.id)) continue;
        if (!self.service.trySealStaging(record.handle.id)) continue;

        const held = self.window_held.get(record.handle.id) orelse {
            std.log.err("Files pending staging disposal {d} has no retained path", .{record.handle.id});
            continue;
        };
        self.retainStagingCleanup(record.handle, held.path) catch |err| {
            std.log.err("Files could not retain deferred staging disposal {d}: {s}", .{
                record.handle.id, @errorName(err),
            });
            continue;
        };
        ledger.takeFromWindow(record.handle, record.holder_window, .coordinator) catch |err| {
            _ = self.forgetStagingCleanup(record.handle);
            std.log.err("Files could not take deferred staging disposal {d}: {s}", .{
                record.handle.id, @errorName(err),
            });
            continue;
        };
        const removed = self.window_held.fetchRemove(record.handle.id).?;
        self.allocator.free(removed.value.path);
    }
}

/// Hands a resource to a window: it becomes window-owned and stops
/// counting toward its job (architecture §6). `path` is what disposal
/// needs later, kept here so the window never has to delete anything
/// itself. Used by the archive hand-offs of S4.
pub fn handResourceToWindow(
    self: *Coordinator,
    handle: io_resource_ledger.Handle,
    expected_owner: io_resource_ledger.Owner,
    window_id: io_service.WindowId,
    path: []u8,
) !void {
    try self.window_held.ensureUnusedCapacity(self.allocator, 1);
    try self.runtime.resource_ledger.handToWindow(handle, expected_owner, window_id);
    self.window_held.putAssumeCapacity(handle.id, .{ .path = path });
}

/// Disposes a window-owned resource at its holder's request or when the
/// holder closes: disposal is marked pending and the coordinator returns
/// ownership to itself once consumers finish; a worker destroys it. Only
/// the holder can ask (no origin check).
pub fn disposeWindowResource(
    self: *Coordinator,
    handle: io_resource_ledger.Handle,
    window_id: io_service.WindowId,
) !void {
    const ledger = &self.runtime.resource_ledger;
    if (ledger.holderOf(handle) != window_id) return error.ResourceHolderMismatch;
    const kind = ledger.kindOf(handle) orelse return error.UnknownResource;
    switch (kind) {
        .archive_staging => {
            if (!self.window_held.contains(handle.id)) return error.ResourceNotDisposable;
            _ = try ledger.requestDisposal(handle, window_id);
            self.service.requestStagingDisposal(handle.id);
            self.pumpPendingWindowDisposals();
        },
        else => return error.ResourceNotDisposable,
    }
}

/// A window closed: drop its borrows and dispose everything it owns.
/// Never touches executor-owned or worker-held resources, or any job.
fn sweepClosedWindow(self: *Coordinator, window_id: io_service.WindowId) void {
    @import("io_coordinator_views.zig").dropWindowViews(self, window_id);
    self.dropWindowHandoffs(window_id);
    const ledger = &self.runtime.resource_ledger;
    _ = ledger.dropBorrowsOf(window_id);
    var held: [16]io_resource_ledger.Handle = undefined;
    while (true) {
        const count = ledger.windowResources(window_id, &held);
        if (count == 0) return;
        for (held[0..count]) |handle| {
            disposeWindowResource(self, handle, window_id) catch |err| {
                std.log.err("Files could not dispose resource {d} of closed window {d}: {s}", .{
                    handle.id, window_id, @errorName(err),
                });
                // Leave it with the window: it is still accounted for.
                return;
            };
        }
    }
}

pub fn sweepClosedWindows(self: *Coordinator) void {
    var overflowed = false;
    while (self.service.takeClosedWindow(&overflowed)) |window_id| sweepClosedWindow(self, window_id);
    if (!overflowed) return;
    // Some closures were not recorded: check every holder and borrower.
    const ledger = &self.runtime.resource_ledger;
    var i: usize = 0;
    while (i < ledger.borrows.items.len) {
        const window_id = ledger.borrows.items[i].window_id;
        if (!self.service.isWindowOpen(window_id)) {
            sweepClosedWindow(self, window_id);
            i = 0;
        } else i += 1;
    }
    for (ledger.records.items) |record| {
        if (record.owner == .window and !ledger.isDisposalPending(record.handle) and !self.service.isWindowOpen(record.holder_window)) {
            sweepClosedWindow(self, record.holder_window);
            return sweepClosedWindows(self);
        }
    }
}

test "only the holder disposes a window-owned resource, and closing a window disposes what it owns" {
    const allocator = std.testing.allocator;

    var service: io_service.Service = .{};
    try service.init();
    defer service.deinit();

    var runtime = io_runtime.Runtime.init(allocator);
    defer runtime.deinit();

    var holder = try service.registerWindow();
    var other = try service.registerWindow();
    defer other.close();

    var context: io_service_tasks.Context = .{ .allocator = allocator, .io = std.testing.io };
    var coordinator: Coordinator = .{
        .allocator = allocator,
        .service = &service,
        .runtime = &runtime,
        .tasks = try io_service_tasks.create(&context, .tasks),
        .staging_tasks = try io_service_tasks.create(&context, .staging),
    };
    defer {
        coordinator.tasks.deinit();
        coordinator.staging_tasks.deinit();
        coordinator.published.deinit(allocator);
        coordinator.task_backlog.deinit(allocator);
        coordinator.staging_backlog.deinit(allocator);
        coordinator.staging_cleanups.deinit(allocator);
        coordinator.window_held.deinit(allocator);
    }

    // A job's staging handed to a window: the window owns it and the job
    // no longer counts it.
    var template = "/tmp/rediwm_window_held_XXXXXX".*;
    const dir = c.mkdtemp(&template) orelse return error.MkdtempFailed;
    const path = try allocator.dupe(u8, std.mem.span(dir));
    const job_id = try runtime.manager.createJob(holder.window_id);
    const handle = try runtime.resource_ledger.register(job_id, .archive_staging, .operation_executor);
    const worker_resource = try runtime.resource_ledger.register(job_id, .archive_cancellation, .operation_worker);
    try coordinator.handResourceToWindow(handle, .operation_executor, holder.window_id, path);
    try std.testing.expectEqual(@as(usize, 1), runtime.resource_ledger.jobResourceCount(job_id));

    // Another window cannot dispose it, nor anything executor- or worker-owned.
    try std.testing.expectError(error.ResourceHolderMismatch, coordinator.disposeWindowResource(handle, other.window_id));
    try std.testing.expectError(error.ResourceHolderMismatch, coordinator.disposeWindowResource(worker_resource, holder.window_id));

    // Closing the holder disposes it through a worker task; the worker-held
    // resource of the same job is untouched.
    holder.close();
    _ = service.tryReceiveCommand(); // recycles the slot
    coordinator.sweepClosedWindows();
    _ = coordinator.pumpStagingCleanups(@import("io_workers.zig").monotonicMs());
    for (0..1000) |_| {
        coordinator.pumpTasks();
        if (runtime.resource_ledger.ownerOf(handle) == null) break;
        _ = std.posix.system.poll(&.{}, 0, 1);
    } else return error.Timeout;
    var stat: c.struct_stat = undefined;
    try std.testing.expect(c.lstat(dir, &stat) != 0);
    try std.testing.expectEqual(io_resource_ledger.Owner.operation_worker, runtime.resource_ledger.ownerOf(worker_resource).?);
    try runtime.resource_ledger.release(worker_resource, .operation_worker);
}

test "transfer holds defer window staging disposal until the cleanup worker runs" {
    const allocator = std.testing.allocator;
    var service: io_service.Service = .{};
    try service.init();
    defer service.deinit();

    var runtime = io_runtime.Runtime.init(allocator);
    defer runtime.deinit();

    var window = try service.registerWindow();
    var window_open = true;
    defer {
        if (window_open) window.close();
    }
    var submitter = try service.registerWindow();
    defer submitter.close();

    var context: io_service_tasks.Context = .{ .allocator = allocator, .io = std.testing.io };
    var coordinator: Coordinator = .{
        .allocator = allocator,
        .service = &service,
        .runtime = &runtime,
        .tasks = try io_service_tasks.create(&context, .tasks),
        .staging_tasks = try io_service_tasks.create(&context, .staging),
    };
    defer {
        coordinator.tasks.deinit();
        coordinator.staging_tasks.deinit();
        coordinator.task_backlog.deinit(allocator);
        coordinator.prepare_backlog.deinit(allocator);
        coordinator.staging_backlog.deinit(allocator);
        var cleanups = coordinator.staging_cleanups.valueIterator();
        while (cleanups.next()) |entry| allocator.free(entry.path);
        coordinator.staging_cleanups.deinit(allocator);
        var held_paths = coordinator.window_held.valueIterator();
        while (held_paths.next()) |entry| allocator.free(entry.path);
        coordinator.window_held.deinit(allocator);
        var holds = coordinator.job_staging_holds.valueIterator();
        while (holds.next()) |items| items.deinit(allocator);
        coordinator.job_staging_holds.deinit(allocator);
    }

    var template = "/tmp/rediwm_staging_hold_XXXXXX".*;
    const raw = c.mkdtemp(&template) orelse return error.MkdtempFailed;
    const root = try allocator.dupe(u8, std.mem.span(raw));
    const child = try std.fs.path.join(allocator, &.{ root, "member.txt" });
    defer allocator.free(child);
    defer allocator.free(root);
    const held_path = try allocator.dupe(u8, root);

    const handle = try runtime.resource_ledger.register(1, .archive_staging, .operation_executor);
    try coordinator.handResourceToWindow(handle, .operation_executor, window.window_id, held_path);

    const sources = [_]struct { path: []const u8 }{
        .{ .path = child },
        .{ .path = try std.fmt.allocPrint(allocator, "{s}-sibling/file", .{root}) },
    };
    defer allocator.free(sources[1].path);

    // The second window is the submitter; it may consume staging held by
    // the first window. Two jobs independently pin the same source tree.
    try coordinator.acquireStagingHolds(100, sources[0..1]);
    try coordinator.acquireStagingHolds(101, sources[0..1]);
    try coordinator.acquireStagingHolds(102, sources[1..]); // sibling prefix is not containment
    try std.testing.expectEqual(@as(usize, 0), runtime.resource_ledger.jobResourceCount(102));
    try std.testing.expectEqual(@as(usize, 1), runtime.resource_ledger.jobResourceCount(100));
    try std.testing.expectEqual(@as(usize, 1), runtime.resource_ledger.jobResourceCount(101));

    // Closing the owner requests disposal, but both receiving jobs still pin it.
    window.close();
    window_open = false;
    _ = service.tryReceiveCommand();
    coordinator.sweepClosedWindows();
    try std.testing.expect(runtime.resource_ledger.isDisposalPending(handle));
    try std.testing.expectEqual(io_resource_ledger.Owner.window, runtime.resource_ledger.ownerOf(handle).?);
    var stat: c.struct_stat = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.lstat(raw, &stat));

    coordinator.releaseJobStagingHolds(100);
    coordinator.pumpPendingWindowDisposals();
    try std.testing.expectEqual(io_resource_ledger.Owner.window, runtime.resource_ledger.ownerOf(handle).?);
    coordinator.releaseJobStagingHolds(101);
    coordinator.pumpPendingWindowDisposals();
    try std.testing.expectEqual(io_resource_ledger.Owner.coordinator, runtime.resource_ledger.ownerOf(handle).?);
    _ = coordinator.pumpStagingCleanups(@import("io_workers.zig").monotonicMs());

    for (0..1000) |_| {
        coordinator.pumpTasks();
        if (runtime.resource_ledger.ownerOf(handle) == null) break;
        _ = std.posix.system.poll(&.{}, 0, 1);
    } else return error.Timeout;
    try std.testing.expect(c.lstat(raw, &stat) != 0);
}

// Drive disposal before dispatch to exercise both admission paths without
// relying on command fairness or worker timing.
fn exerciseQueuedStagingDisposal(external: bool, prepared: bool) !void {
    const allocator = std.testing.allocator;
    var service: io_service.Service = .{};
    try service.init();
    defer service.deinit();

    var runtime = io_runtime.Runtime.init(allocator);
    defer runtime.deinit();

    var window = try service.registerWindow();
    var window_open = true;
    defer {
        if (window_open) window.close();
    }
    var submitter = try service.registerWindow();
    defer submitter.close();
    var endpoint = try service.registerExternal();
    var endpoint_open = true;
    defer if (endpoint_open) endpoint.close();
    const origin = if (external) endpoint.id else submitter.window_id;

    var context: io_service_tasks.Context = .{ .allocator = allocator, .io = std.testing.io };
    var coordinator: Coordinator = .{
        .allocator = allocator,
        .service = &service,
        .runtime = &runtime,
        .tasks = try io_service_tasks.create(&context, .tasks),
        .staging_tasks = try io_service_tasks.create(&context, .staging),
    };
    defer {
        coordinator.tasks.deinit();
        coordinator.staging_tasks.deinit();
        coordinator.task_backlog.deinit(allocator);
        coordinator.prepare_backlog.deinit(allocator);
        coordinator.staging_backlog.deinit(allocator);
        var cleanups = coordinator.staging_cleanups.valueIterator();
        while (cleanups.next()) |entry| allocator.free(entry.path);
        coordinator.staging_cleanups.deinit(allocator);
        var held_paths = coordinator.window_held.valueIterator();
        while (held_paths.next()) |entry| allocator.free(entry.path);
        coordinator.window_held.deinit(allocator);
        var holds = coordinator.job_staging_holds.valueIterator();
        while (holds.next()) |items| items.deinit(allocator);
        coordinator.job_staging_holds.deinit(allocator);
    }

    var template = "/tmp/rediwm_staging_admission_XXXXXX".*;
    const raw = c.mkdtemp(&template) orelse return error.MkdtempFailed;
    const root = try allocator.dupe(u8, std.mem.span(raw));
    const child = try std.fs.path.join(allocator, &.{ root, "member.txt" });
    defer allocator.free(child);
    defer allocator.free(root);
    defer @import("ops.zig").deleteRecursive(allocator, root) catch {};
    const held_path = try allocator.dupe(u8, root);

    const handle = try runtime.resource_ledger.register(1, .archive_staging, .operation_executor);
    try coordinator.handResourceToWindow(handle, .operation_executor, window.window_id, held_path);

    const child_z = try allocator.dupeSentinel(u8, child, 0);
    defer allocator.free(child_z);
    const fd = c.open(child_z.ptr, c.O_WRONLY | c.O_CREAT | c.O_EXCL, @as(c.mode_t, 0o600));
    if (fd < 0) return error.FixtureOpenFailed;
    const bytes = "staging admission sentinel";
    const written = c.write(fd, bytes.ptr, bytes.len);
    _ = c.close(fd);
    try std.testing.expectEqual(@as(isize, bytes.len), written);

    // Destination is a sibling path; no transfer worker is dispatched in
    // this characterization, so it must never be created.
    const destination = try std.fmt.allocPrint(allocator, "{s}-destination", .{root});
    defer allocator.free(destination);
    const sources = [_][]const u8{child};
    var command: io_service.Command = .{
        .kind = .submit_job,
        .payload = try io_service.OwnedPayload.createTransfer(allocator, .copy, destination, &sources),
    };
    defer command.deinitPayload();
    if (prepared) {
        const object = @import("platform").dirwalk.statAt(c.AT_FDCWD, @ptrCast(raw)) orelse return error.FixtureStatFailed;
        const identity: @import("io_staging_admission.zig").ObjectIdentity = .{ .device = object.dev, .inode = object.ino };
        try service.staging.register(handle.id, root);
        try service.staging.publish(handle.id, identity);
        var plan: @import("io_staging_submit.zig").Plan = .{};
        defer plan.deinit(allocator);
        try plan.claims.put(allocator, handle.id, .{ .root = root, .identity = identity });
        if (external) {
            _ = try endpoint.submitPrepared(&command, &plan);
            endpoint.close();
            endpoint_open = false;
        } else try submitter.trySendPrepared(&command, &plan);
    } else if (external) {
        _ = try endpoint.submit(&command);
    } else {
        try submitter.trySendOwned(&command);
    }
    try std.testing.expect(command.payload == null);
    try std.testing.expect(service.hasQueuedCommands());

    // Closing an empty source slot records closure immediately.
    window.close();
    window_open = false;
    coordinator.sweepClosedWindows();
    if (prepared) {
        try std.testing.expectEqual(io_resource_ledger.Owner.window, runtime.resource_ledger.ownerOf(handle).?);
        try std.testing.expect(@import("platform").dirwalk.statAt(c.AT_FDCWD, child_z.ptr) != null);
        var routed = service.tryReceiveCommand().?;
        defer routed.command.deinitPayload();
        try std.testing.expectEqual(origin, routed.window_id);
        try std.testing.expect(routed.command.staging_prepared);
        try std.testing.expect(!service.adoptStagingJob(routed.command.job_id));
        try service.createJobRecord(.{ .id = routed.command.job_id, .origin_window_id = origin, .state = .completed }, true);
        coordinator.pumpPendingWindowDisposals();
        try std.testing.expectEqual(io_resource_ledger.Owner.window, runtime.resource_ledger.ownerOf(handle).?);
        try std.testing.expect(@import("platform").dirwalk.statAt(c.AT_FDCWD, child_z.ptr) != null);
        try service.retireJobRecord(routed.command.job_id);
        coordinator.pumpPendingWindowDisposals();
    }
    try std.testing.expectEqual(io_resource_ledger.Owner.coordinator, runtime.resource_ledger.ownerOf(handle).?);
    _ = coordinator.pumpStagingCleanups(@import("io_workers.zig").monotonicMs());
    try std.testing.expect(@import("io_coordinator_test_support.zig").waitReadable(coordinator.staging_tasks.wakeFd(), 2000));
    coordinator.pumpTasks();
    try std.testing.expect(runtime.resource_ledger.ownerOf(handle) == null);

    var stat: c.struct_stat = undefined;
    try std.testing.expect(c.lstat(child_z.ptr, &stat) != 0);
    try std.testing.expect(c.lstat(raw, &stat) != 0);
    if (prepared) {
        try std.testing.expect(service.staging.state(handle.id) == null);
        try std.testing.expect(!service.hasQueuedCommands());
        return;
    }
    // Prove that the accepted transfer was still waiting when its source
    // disappeared. Consume its payload without dispatching a worker.
    var routed = service.tryReceiveCommand().?;
    defer routed.command.deinitPayload();
    try std.testing.expectEqual(io_service.CommandKind.submit_job, routed.command.kind);
    try std.testing.expect(routed.command.job_id != 0);
    try std.testing.expectEqual(origin, routed.window_id);
    try std.testing.expect(!service.hasQueuedCommands());
}

test "characterize queued window transfer losing staging on source closure" {
    try exerciseQueuedStagingDisposal(false, false);
}

test "characterize queued endpoint transfer losing staging on source closure" {
    try exerciseQueuedStagingDisposal(true, false);
}

test "prepared window submit keeps staging through disposal and terminal publication" {
    try exerciseQueuedStagingDisposal(false, true);
}

test "prepared endpoint submit holds staging after the endpoint disconnects" {
    try exerciseQueuedStagingDisposal(true, true);
}
