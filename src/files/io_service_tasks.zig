//! Service tasks: the blocking filesystem work the coordinator must not do
//! itself (docs/plans/files-io-threading-and-ownership.md §8), run on small
//! pools of its own, one per lane (`laneOf`, docs/plans/files-io-worker-pools.md
//! §4.1): prepares and requests on the task lane, an extraction's staging work
//! on the staging lane, so neither waits behind the other on a hung mount.
//!
//! * `prepare_transfer` inspects a submit's destination and sources.
//! * `request` runs a window's metadata or small-mutation request
//!   (`io_requests.zig`) and returns its reply.
//! * `delete_tree` destroys a resource the coordinator's executors own, such
//!   as archive staging, once its ledger entry has moved to a worker.
//! * `scan_staging` lists the top level of an extraction's staging folder,
//!   which the coordinator then publishes (stage S4).
//!
//! Each task carries an immutable, independently owned payload. Workers read
//! no Manager state, keep no pointer into a Manager collection and perform no
//! lifecycle transition; only the coordinator applies a result.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const io_service = @import("io_service.zig");
const io_transfer_plan = @import("io_transfer_plan.zig");
const io_resource_ledger = @import("io_resource_ledger.zig");
const io_workers = @import("io_workers.zig");
const ops = @import("ops.zig");
const io_requests = @import("io_requests.zig");
const io_discovery = @import("io_discovery.zig");
const io_manager = @import("io_manager.zig");
const staging_submit = @import("io_staging_submit.zig");
const MountTable = @import("platform").mounts.Table;

pub const JobId = io_service.JobId;

/// Two workers: one hung mount stalling a task leaves the other free.
pub const worker_count = 2;
/// Staging sits in the extraction's destination (`.rediwm-extract-*`, so
/// publishing is a rename), on a user mount: two for the same reason.
pub const staging_worker_count = 2;
/// Prepares are bounded by live jobs; cleanups queue behind them.
pub const capacity = io_service.max_live_jobs * 2;

pub const Task = union(enum) {
    preflight: struct { routed: io_service.RoutedCommand, service: *io_service.Service },
    conflict_rename: struct { routed: io_service.RoutedCommand, service: *io_service.Service },
    prepare_transfer: struct {
        job_id: JobId,
        /// The submit's payload, moved out of the command.
        payload: *io_service.OwnedPayload,
    },
    delete_tree: struct {
        handle: io_resource_ledger.Handle,
        path: []u8,
        /// Borrowed until the cleanup result returns to the coordinator.
        root: ?@import("io_staging_fs.zig").Root = null,
    },
    request: struct {
        window_id: io_service.WindowId,
        tag: u64,
        /// The command's payload, moved out of it. Always `.request`.
        payload: *io_service.OwnedPayload,
        service: ?*io_service.Service = null,
    },
    scan_staging: struct {
        token: io_manager.WorkToken,
        /// Owned copy of the staging path.
        path: [:0]u8,
    },

    /// The job a stuck task holds up (worker-pools §4.2); 0 for work no
    /// job waits on (requests, cleanup).
    pub fn stallKey(self: Task) u64 {
        return switch (self) {
            .preflight => |pending| pending.routed.command.job_id,
            .conflict_rename => |pending| pending.routed.command.job_id,
            .prepare_transfer => |prepare| prepare.job_id,
            .scan_staging => |scan| scan.token.job_id,
            .delete_tree, .request => 0,
        };
    }
};

/// The top-level entries of a staging folder, in directory order.
pub const Scan = struct {
    allocator: Allocator,
    records: std.ArrayList(io_discovery.Record) = .empty,

    pub fn deinit(self: *Scan) void {
        for (self.records.items) |*record| record.deinit(self.allocator);
        self.records.deinit(self.allocator);
    }
};

pub const Result = union(enum) {
    inspected: struct { routed: io_service.RoutedCommand, plan: anyerror!staging_submit.Plan },
    checked_rename: struct { routed: io_service.RoutedCommand, checked: anyerror!void },
    prepared: struct {
        job_id: JobId,
        payload: *io_service.OwnedPayload,
        plan: anyerror!io_transfer_plan.TransferPlan,
    },
    deleted: struct {
        handle: io_resource_ledger.Handle,
        path: []u8,
        failed: ?anyerror,
    },
    replied: struct {
        window_id: io_service.WindowId,
        /// The request's tag, also when `reply` is null.
        tag: u64,
        /// Null when the reply could not be allocated.
        reply: ?*io_requests.Reply,
    },
    scanned: struct {
        token: io_manager.WorkToken,
        scan: anyerror!Scan,
    },

    /// Frees what the result owns. The caller has already applied it, or is
    /// discarding it at shutdown.
    pub fn deinit(self: *Result, allocator: Allocator) void {
        switch (self.*) {
            .inspected => |*inspected| {
                if (inspected.plan) |*plan| plan.deinit(allocator) else |_| {}
                inspected.routed.command.deinitPayload();
            },
            .checked_rename => |*checked| checked.routed.command.deinitPayload(),
            .prepared => |*prepared| {
                if (prepared.plan) |*plan| plan.deinit() else |_| {}
                prepared.payload.deinit();
            },
            .deleted => |deleted| allocator.free(deleted.path),
            // A delivered reply belongs to the Service; `discard` frees one
            // that never was.
            .replied => {},
            .scanned => |*scanned| if (scanned.scan) |*scan| scan.deinit() else |_| {},
        }
    }
};

pub const Pool = io_workers.WorkerPool(Task, Result);

pub const Lane = enum { tasks, staging };

pub fn laneOf(task: Task) Lane {
    return switch (task) {
        .prepare_transfer, .request, .preflight, .conflict_rename => .tasks,
        .delete_tree, .scan_staging => .staging,
    };
}

/// What `discard` needs at shutdown: results of tasks nobody collected.
pub const Context = struct {
    allocator: Allocator,
    io: std.Io,
    /// Called for a `deleted` result that is discarded, so its ledger entry
    /// does not outlive the resource.
    on_discard_delete: ?*const fn (
        ?*anyopaque,
        io_resource_ledger.Handle,
        []const u8,
        ?anyerror,
    ) void = null,
    owner: ?*anyopaque = null,
};

/// While workers are stuck, up to this many run (worker-pools §4.3).
pub const worker_cap = 8;
pub const staging_worker_cap = 6;

pub fn create(context: *Context, lane: Lane) !*Pool {
    return switch (lane) {
        .tasks => Pool.initElastic(context.allocator, worker_count, worker_cap, capacity, context, execute, discard),
        .staging => Pool.initElastic(context.allocator, staging_worker_count, staging_worker_cap, capacity, context, execute, discard),
    };
}

fn execute(raw_context: ?*anyopaque, task: Task) Result {
    const context: *Context = @ptrCast(@alignCast(raw_context.?));
    if (builtin.is_test and task == .prepare_transfer) test_gate.maybePark();
    if (builtin.is_test and task == .preflight) preflight_test_gate.maybePark();
    return switch (task) {
        .preflight => |pending| .{ .inspected = .{
            .routed = pending.routed,
            .plan = inspectSubmit(context.allocator, pending.service, pending.routed.command.payload),
        } },
        .conflict_rename => |pending| blk: {
            var mounts = MountTable.load(context.allocator);
            defer if (mounts) |*table| table.deinit();
            const inspector = stagingInspector(pending.service, if (mounts) |*table| table else null);
            const destination = pending.routed.command.payload.?.data.conflict_resolution.destination_path.?;
            break :blk .{ .checked_rename = .{
                .routed = pending.routed,
                .checked = inspector.forbidMutation(destination, false, true),
            } };
        },
        .prepare_transfer => |prepare| .{ .prepared = .{
            .job_id = prepare.job_id,
            .payload = prepare.payload,
            .plan = switch (prepare.payload.data) {
                .transfer => |*request| io_transfer_plan.prepare(context.allocator, request),
                else => error.UnexpectedTransferPayload,
            },
        } },
        .request => |request| blk: {
            defer request.payload.deinit();
            const input = &request.payload.data.request.request;
            var mounts: ?MountTable = null;
            defer if (mounts) |*table| table.deinit();
            const guard = if (request.service) |service| (if (service.preflight_enabled and io_requests.mutatesFilesystem(input)) guard: {
                mounts = MountTable.load(context.allocator);
                break :guard stagingInspector(service, if (mounts) |*table| table else null);
            } else null) else null;
            break :blk .{ .replied = .{
                .window_id = request.window_id,
                .tag = request.tag,
                .reply = io_requests.executeGuarded(context.allocator, context.io, request.tag, input, guard),
            } };
        },
        .delete_tree => |delete| .{ .deleted = .{
            .handle = delete.handle,
            .path = delete.path,
            .failed = blk: {
                const outcome = if (delete.root) |root|
                    root.removePath(delete.path)
                else if (builtin.is_test)
                    ops.deleteRecursive(context.allocator, delete.path)
                else
                    error.MissingStagingIdentity;
                break :blk if (outcome) |_| null else |err| err;
            },
        } },
        .scan_staging => |scan| blk: {
            defer context.allocator.free(scan.path);
            break :blk .{ .scanned = .{ .token = scan.token, .scan = scanStaging(context.allocator, scan.path) } };
        },
    };
}

fn inspectSubmit(allocator: Allocator, service: *io_service.Service, payload: ?*io_service.OwnedPayload) !staging_submit.Plan {
    if (service.isStopping()) return error.ServiceStopping;
    var mounts = MountTable.load(allocator);
    defer if (mounts) |*table| table.deinit();
    return staging_submit.inspect(allocator, payload orelse return error.MissingTransferPayload, stagingInspector(service, if (mounts) |*table| table else null));
}

fn stagingInspector(service: *io_service.Service, mounts: ?*const MountTable) staging_submit.Inspector {
    return .{
        .key = if (service.staging_key) |*key| key else null,
        .epoch = service.staging_epoch,
        .mounts = mounts,
        .objects = .{ .context = service, .contains = io_service.Service.isStagingObject },
        .protected_path = service.staging_parent,
        .protected_object = service.staging_parent_identity,
        .require_mount_evidence = service.preflight_enabled,
    };
}

fn scanStaging(allocator: Allocator, path: [:0]const u8) !Scan {
    var cursor = try io_discovery.Cursor.open(path);
    defer cursor.deinit();
    var scan: Scan = .{ .allocator = allocator };
    errdefer scan.deinit();
    while (true) {
        var batch = try cursor.nextBatch(allocator, 256);
        defer batch.deinit();
        try scan.records.ensureUnusedCapacity(allocator, batch.records.items.len);
        // The records move into the scan; the batch keeps nothing.
        for (batch.records.items) |record| scan.records.appendAssumeCapacity(record);
        batch.records.clearRetainingCapacity();
        if (batch.complete) return scan;
    }
}

/// Test-only stand-in for a hung mount: when armed, the next prepare parks
/// on its worker until the test releases it. Compiled out of non-test builds.
pub const test_gate = if (builtin.is_test) TestGate(.prepare_transfer) else struct {};
pub const preflight_test_gate = if (builtin.is_test) TestGate(.preflight) else struct {};

fn TestGate(comptime kind: std.meta.Tag(Task)) type {
    _ = kind;
    return struct {
        pub var armed: std.atomic.Value(bool) = .init(false);
        pub var parked: std.atomic.Value(bool) = .init(false);
        pub var released: std.atomic.Value(bool) = .init(false);

        pub fn arm() void {
            parked.store(false, .release);
            released.store(false, .release);
            armed.store(true, .release);
        }

        pub fn release() void {
            armed.store(false, .release);
            released.store(true, .release);
        }

        fn maybePark() void {
            if (armed.cmpxchgStrong(true, false, .acq_rel, .monotonic) != null) return;
            parked.store(true, .release);
            while (!released.load(.acquire)) _ = std.posix.system.poll(&.{}, 0, 1);
        }
    };
}

fn discard(raw_context: ?*anyopaque, result_value: Result) void {
    const context: *Context = @ptrCast(@alignCast(raw_context.?));
    var result = result_value;
    if (result == .deleted) {
        if (context.on_discard_delete) |callback| {
            callback(
                context.owner,
                result.deleted.handle,
                result.deleted.path,
                result.deleted.failed,
            );
        }
    }
    if (result == .replied) if (result.replied.reply) |reply| reply.destroy();
    result.deinit(context.allocator);
}
