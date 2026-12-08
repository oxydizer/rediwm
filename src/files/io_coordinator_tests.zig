const std = @import("std");
const io_coordinator = @import("io_coordinator.zig");
const io_service = @import("io_service.zig");
const io_manager = @import("io_manager.zig");
const io_operation_executor = @import("io_operation_executor.zig");
const archive = @import("archive.zig");
const support = @import("io_coordinator_test_support.zig");
const send = support.send;
const sendOwned = support.sendOwned;
const waitReadable = support.waitReadable;
const allocZ = support.allocZ;
const join = support.join;
const makeTempDir = support.makeTempDir;
const makeDirectory = support.makeDirectory;
const writeFile = support.writeFile;
const readFile = support.readFile;
const makeSymlink = support.makeSymlink;
const readLink = support.readLink;
const pathExists = support.pathExists;
const waitBriefly = support.waitBriefly;
const waitForContents = support.waitForContents;
const waitForPath = support.waitForPath;
const waitForRemoval = support.waitForRemoval;
const cleanup = support.cleanup;
const submitTransfer = support.submitTransfer;
const resolveConflict = support.resolveConflict;
const sendDiscoveryCommand = support.sendDiscoveryCommand;

test "coordinator rejects transfer submissions without a payload" {
    var service: io_service.Service = .{};
    try service.init();
    defer service.deinit();

    var coordinator: io_coordinator.Coordinator = undefined;
    try coordinator.init(std.testing.allocator, std.testing.io, &service);

    var window = try service.registerWindow();
    var window_view = support.View.init(window, &service);
    defer window.close();
    defer coordinator.deinit();

    try send(window, .{ .kind = .submit_job, .submit_tag = 73 });

    // The failed submit is the window's own outcome, recognisable by its tag.
    const record = try window_view.waitFor(support.FailedSubmit{});
    try std.testing.expectEqual(@as(u64, 73), record.submit_tag);
    try std.testing.expectEqual(
        @backingInt(io_coordinator.RejectionCode.missing_payload),
        record.error_code,
    );
}

const c = @import("c_gfx");

test "coordinator creates and publishes a valid ZIP archive" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    defer cleanup(temp, true);

    const source = try join(allocator, temp, "payload.txt");
    defer allocator.free(source);
    defer cleanup(source, false);
    const destination_dir = try join(allocator, temp, "destination");
    defer allocator.free(destination_dir);
    defer cleanup(destination_dir, true);
    const output = try join(allocator, destination_dir, "bundle.zip");
    defer allocator.free(output);
    defer cleanup(output, false);

    try writeFile(source, "archive creation integration test");
    try makeDirectory(destination_dir);

    var service: io_service.Service = .{};
    try service.init();
    defer service.deinit();

    var coordinator: io_coordinator.Coordinator = undefined;
    try coordinator.init(allocator, std.testing.io, &service);

    var window = try service.registerWindow();
    var view = support.View.init(window, &service);
    defer window.close();
    defer coordinator.deinit();

    var command: io_service.Command = .{
        .kind = .submit_job,
        .payload = try io_service.OwnedPayload.createArchiveCreate(
            allocator,
            destination_dir,
            "bundle.zip",
            &.{source},
            .zip,
            .normal,
        ),
    };
    try sendOwned(window, &command);

    const submitted = try view.waitFor(support.PlannedJob{});
    try view.waitState(submitted.id, .completed);
    try waitForPath(output);

    var cancel: archive.Cancel = .init(false);
    var index = try archive.Index.read(allocator, output, &cancel);
    defer index.deinit();

    try std.testing.expectEqual(@as(usize, 1), index.entries.len);
    try std.testing.expectEqualStrings("payload.txt", index.entries[0].path);
    try std.testing.expect(index.entries[0].bytes > 0);
    try std.testing.expect(pathExists(source));
}

test "coordinator archive publication preserves an existing destination" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    defer cleanup(temp, true);

    const source = try join(allocator, temp, "payload.txt");
    defer allocator.free(source);
    defer cleanup(source, false);
    const destination_dir = try join(allocator, temp, "destination");
    defer allocator.free(destination_dir);
    defer cleanup(destination_dir, true);
    const output = try join(allocator, destination_dir, "bundle.zip");
    defer allocator.free(output);
    defer cleanup(output, false);

    try writeFile(source, "new archive contents");
    try makeDirectory(destination_dir);
    try writeFile(output, "keep existing destination");

    var service: io_service.Service = .{};
    try service.init();
    defer service.deinit();

    var coordinator: io_coordinator.Coordinator = undefined;
    try coordinator.init(allocator, std.testing.io, &service);

    var window = try service.registerWindow();
    var view = support.View.init(window, &service);
    defer window.close();
    defer coordinator.deinit();

    var command: io_service.Command = .{
        .kind = .submit_job,
        .payload = try io_service.OwnedPayload.createArchiveCreate(
            allocator,
            destination_dir,
            "bundle.zip",
            &.{source},
            .zip,
            .normal,
        ),
    };
    try sendOwned(window, &command);

    const submitted = try view.waitFor(support.PlannedJob{});
    _ = try view.waitFor(support.PendingConflict{ .id = submitted.id });

    try waitForContents(output, "keep existing destination");
    try resolveConflict(allocator, window, submitted.id, .skip);
    try view.waitState(submitted.id, .completed);

    try waitForContents(output, "keep existing destination");
    try std.testing.expect(pathExists(source));
}

test "coordinator archive creation cancellation publishes no partial ZIP" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    defer cleanup(temp, true);

    const source = try join(allocator, temp, "payload.txt");
    defer allocator.free(source);
    defer cleanup(source, false);
    const destination_dir = try join(allocator, temp, "destination");
    defer allocator.free(destination_dir);
    defer cleanup(destination_dir, true);
    const output = try join(allocator, destination_dir, "bundle.zip");
    defer allocator.free(output);
    defer cleanup(output, false);

    try writeFile(source, "archive cancellation integration test");
    try makeDirectory(destination_dir);

    var service: io_service.Service = .{};
    try service.init();
    defer service.deinit();

    var coordinator: io_coordinator.Coordinator = undefined;
    try coordinator.init(allocator, std.testing.io, &service);

    var window = try service.registerWindow();
    var view = support.View.init(window, &service);
    defer window.close();
    defer coordinator.deinit();

    io_operation_executor.test_gate.arm();
    defer io_operation_executor.test_gate.release();

    var command: io_service.Command = .{
        .kind = .submit_job,
        .payload = try io_service.OwnedPayload.createArchiveCreate(
            allocator,
            destination_dir,
            "bundle.zip",
            &.{source},
            .zip,
            .normal,
        ),
    };
    try sendOwned(window, &command);

    const submitted = try view.waitFor(support.AnyLiveJob{});
    for (0..1000) |_| {
        if (io_operation_executor.test_gate.parked.load(.acquire)) break;
        waitBriefly();
    } else return error.ArchiveWorkerDidNotPark;

    try send(window, .{ .kind = .cancel_job, .job_id = submitted.id });
    _ = try view.waitFor(support.CancelRequested{ .id = submitted.id });
    io_operation_executor.test_gate.release();

    try view.waitState(submitted.id, .cancelled);
    try std.testing.expect(!pathExists(output));
    try waitForContents(source, "archive cancellation integration test");
}

test "coordinator shows conflicts to every window, and any window resolves them" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    defer cleanup(temp, true);

    const source = try join(allocator, temp, "payload.txt");
    defer allocator.free(source);
    defer cleanup(source, false);
    const destination_dir = try join(allocator, temp, "destination");
    defer allocator.free(destination_dir);
    defer cleanup(destination_dir, true);
    const destination = try join(allocator, destination_dir, "payload.txt");
    defer allocator.free(destination);
    defer cleanup(destination, false);

    try makeDirectory(destination_dir);
    try writeFile(source, "source contents");
    try writeFile(destination, "existing contents");

    var service: io_service.Service = .{};
    try service.init();
    defer service.deinit();

    var coordinator: io_coordinator.Coordinator = undefined;
    try coordinator.init(allocator, std.testing.io, &service);

    var owner_window = try service.registerWindow();
    var owner_window_view = support.View.init(owner_window, &service);
    var owner_closed = false;
    defer if (!owner_closed) owner_window.close();
    var other_window = try service.registerWindow();
    var other_window_view = support.View.init(other_window, &service);
    defer other_window.close();
    defer coordinator.deinit();

    try submitTransfer(allocator, owner_window, .copy, destination_dir, source);

    // The pending conflict is part of the job's record, so every window
    // sees it, including one that did not submit the job.
    const owner_view = try owner_window_view.waitFor(support.PendingConflict{});
    const other_view = try other_window_view.waitFor(support.PendingConflict{});
    try std.testing.expectEqual(owner_view.pending_conflict, other_view.pending_conflict);
    const id = owner_view.pending_conflict;

    // Any window may resolve it, also after the window that submitted the
    // job has closed: jobs belong to the service, not to a window.
    owner_window.close();
    owner_closed = true;
    try resolveConflict(allocator, other_window, id, .skip);
    try other_window_view.waitState(owner_view.id, .completed);
    try std.testing.expectEqual(@as(u64, 0), other_window_view.find(owner_view.id).?.pending_conflict);
}

test "coordinator ignores invalid discovery commands without disturbing anything" {
    var service: io_service.Service = .{};
    try service.init();
    defer service.deinit();

    var coordinator: io_coordinator.Coordinator = undefined;
    try coordinator.init(std.testing.allocator, std.testing.io, &service);

    var window = try service.registerWindow();
    var window_view = support.View.init(window, &service);
    defer window.close();
    defer coordinator.deinit();

    const job_id: io_service.JobId = 73;
    // Missing payload, missing root path, unknown job. There is no reply
    // channel: a command that cannot apply changes nothing and is logged.
    try send(window, .{ .kind = .start_discovery, .job_id = job_id });
    try sendDiscoveryCommand(std.testing.allocator, window, .start_discovery, job_id, 1, null);
    try sendDiscoveryCommand(std.testing.allocator, window, .start_discovery, job_id, 1, "/tmp/discovery-root");

    // A failed submit queued behind them, in the same normal queue, proves
    // they were processed; the table holds nothing but that marker.
    try send(window, .{ .kind = .submit_job, .submit_tag = 9 });
    _ = try window_view.failedSubmit();
    try std.testing.expectEqual(@as(usize, 0), window_view.len);
}

test "coordinator accepts discovery prioritization for a submitted directory job" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    defer cleanup(temp, true);

    const source_dir = try join(allocator, temp, "source");
    defer allocator.free(source_dir);
    defer cleanup(source_dir, true);
    const source_file = try join(allocator, source_dir, "payload.txt");
    defer allocator.free(source_file);
    defer cleanup(source_file, false);
    const destination_dir = try join(allocator, temp, "destination");
    defer allocator.free(destination_dir);
    defer cleanup(destination_dir, true);
    const destination_file = try join(
        allocator,
        destination_dir,
        "source/payload.txt",
    );
    defer allocator.free(destination_file);
    defer cleanup(destination_file, false);

    try makeDirectory(source_dir);
    try makeDirectory(destination_dir);
    try writeFile(source_file, "discovery priority payload");

    var service: io_service.Service = .{};
    try service.init();
    defer service.deinit();

    var coordinator: io_coordinator.Coordinator = undefined;
    try coordinator.init(allocator, std.testing.io, &service);

    var window = try service.registerWindow();
    var window_view = support.View.init(window, &service);
    defer window.close();
    defer coordinator.deinit();

    try submitTransfer(allocator, window, .copy, destination_dir, source_dir);

    const submitted_job_id = (try window_view.waitFor(support.AnyLiveJob{})).id;

    try sendDiscoveryCommand(
        allocator,
        window,
        .prioritize_discovery,
        submitted_job_id,
        1,
        null,
    );

    try waitForContents(destination_file, "discovery priority payload");
    try window_view.waitState(submitted_job_id, .completed);
}

test "coordinator copies a regular-file transfer" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    defer cleanup(temp, true);

    const source = try join(allocator, temp, "payload.bin");
    defer allocator.free(source);
    defer cleanup(source, false);
    const destination_dir = try join(allocator, temp, "destination");
    defer allocator.free(destination_dir);
    defer cleanup(destination_dir, true);
    const destination = try join(allocator, destination_dir, "payload.bin");
    defer allocator.free(destination);
    defer cleanup(destination, false);

    try writeFile(source, "coordinator regular-file copy");
    try makeDirectory(destination_dir);

    var service: io_service.Service = .{};
    try service.init();
    defer service.deinit();

    var coordinator: io_coordinator.Coordinator = undefined;
    try coordinator.init(allocator, std.testing.io, &service);

    var window = try service.registerWindow();
    defer window.close();
    defer coordinator.deinit();

    try submitTransfer(allocator, window, .copy, destination_dir, source);
    try waitForContents(destination, "coordinator regular-file copy");

    try std.testing.expect(pathExists(source));
    // Once the job is gone the coordinator reports itself idle: a process
    // with no window left may then end (S6).
    var waited: usize = 0;
    while (!service.isWorkIdle()) : (waited += 1) {
        if (waited == 200) return error.CoordinatorNeverIdle;
        waitBriefly();
    }
}

test "coordinator publishes a job record with planned totals and final progress" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    defer cleanup(temp, true);

    const source = try join(allocator, temp, "payload.bin");
    defer allocator.free(source);
    defer cleanup(source, false);
    const destination_dir = try join(allocator, temp, "destination");
    defer allocator.free(destination_dir);
    defer cleanup(destination_dir, true);
    try makeDirectory(destination_dir);

    const size = 16 * 1024 * 1024;
    const contents = try allocator.alloc(u8, size);
    defer allocator.free(contents);
    @memset(contents, 0x5a);
    try writeFile(source, contents);

    var service: io_service.Service = .{};
    try service.init();
    defer service.deinit();

    var coordinator: io_coordinator.Coordinator = undefined;
    try coordinator.init(allocator, std.testing.io, &service);

    var window = try service.registerWindow();
    var window_view = support.View.init(window, &service);
    defer window.close();
    defer coordinator.deinit();

    try submitTransfer(allocator, window, .copy, destination_dir, source);

    // The record exists from accept, in `planning`; once the worker's plan
    // is applied it knows the planned total, before any copying.
    const first = try window_view.waitFor(support.PlannedJob{});
    try std.testing.expectEqual(@as(u64, size), first.total_bytes);
    try std.testing.expectEqual(@as(u64, 1), first.total_items);
    try std.testing.expectEqualStrings("payload.bin", first.label());
    try std.testing.expectEqual(io_service.JobKind.copy, first.kind);
    try std.testing.expect(first.started_at_ms > 0);

    // Progress is coalesced; the terminal record carries the final values.
    try window_view.waitState(first.id, .completed);
    const final = window_view.find(first.id).?;
    try std.testing.expectEqual(@as(u64, size), final.completed_bytes);
    try std.testing.expectEqual(@as(u64, 1), final.completed_items);
    try std.testing.expect(final.finished_at_ms >= final.started_at_ms);
}

test "coordinator copies a symlink without dereferencing its target" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    defer cleanup(temp, true);

    const source = try join(allocator, temp, "relative-link");
    defer allocator.free(source);
    defer cleanup(source, false);
    const destination_dir = try join(allocator, temp, "destination");
    defer allocator.free(destination_dir);
    defer cleanup(destination_dir, true);
    const destination = try join(allocator, destination_dir, "relative-link");
    defer allocator.free(destination);
    defer cleanup(destination, false);

    try makeSymlink("../missing/target", source);
    try makeDirectory(destination_dir);

    var service: io_service.Service = .{};
    try service.init();
    defer service.deinit();

    var coordinator: io_coordinator.Coordinator = undefined;
    try coordinator.init(allocator, std.testing.io, &service);

    var window = try service.registerWindow();
    defer window.close();
    defer coordinator.deinit();

    try submitTransfer(allocator, window, .copy, destination_dir, source);
    try waitForPath(destination);

    const target = try readLink(allocator, destination);
    defer allocator.free(target);
    try std.testing.expectEqualStrings("../missing/target", target);
    try std.testing.expect(pathExists(source));
}

test "coordinator moves a same-filesystem regular file" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    defer cleanup(temp, true);

    const source = try join(allocator, temp, "move-me.bin");
    defer allocator.free(source);
    defer cleanup(source, false);
    const destination_dir = try join(allocator, temp, "destination");
    defer allocator.free(destination_dir);
    defer cleanup(destination_dir, true);
    const destination = try join(allocator, destination_dir, "move-me.bin");
    defer allocator.free(destination);
    defer cleanup(destination, false);

    try writeFile(source, "coordinator same-filesystem move");
    try makeDirectory(destination_dir);

    var service: io_service.Service = .{};
    try service.init();
    defer service.deinit();

    var coordinator: io_coordinator.Coordinator = undefined;
    try coordinator.init(allocator, std.testing.io, &service);

    var window = try service.registerWindow();
    defer window.close();
    defer coordinator.deinit();

    try submitTransfer(allocator, window, .move, destination_dir, source);
    try waitForContents(destination, "coordinator same-filesystem move");
    try waitForRemoval(source);
}

test "coordinator discovers and copies a directory tree" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    defer cleanup(temp, true);

    const source = try join(allocator, temp, "source");
    defer allocator.free(source);
    const source_nested = try join(allocator, source, "nested");
    defer allocator.free(source_nested);
    const source_file = try join(allocator, source, "root.txt");
    defer allocator.free(source_file);
    const source_nested_file = try join(allocator, source_nested, "nested.txt");
    defer allocator.free(source_nested_file);

    const destination_dir = try join(allocator, temp, "destination");
    defer allocator.free(destination_dir);
    const destination = try join(allocator, destination_dir, "source");
    defer allocator.free(destination);
    const destination_nested = try join(allocator, destination, "nested");
    defer allocator.free(destination_nested);
    const destination_file = try join(allocator, destination, "root.txt");
    defer allocator.free(destination_file);
    const destination_nested_file = try join(allocator, destination_nested, "nested.txt");
    defer allocator.free(destination_nested_file);

    defer cleanup(destination_dir, true);
    defer cleanup(destination, true);
    defer cleanup(destination_nested, true);
    defer cleanup(destination_file, false);
    defer cleanup(destination_nested_file, false);
    defer cleanup(source, true);
    defer cleanup(source_nested, true);
    defer cleanup(source_file, false);
    defer cleanup(source_nested_file, false);

    try makeDirectory(source);
    try makeDirectory(source_nested);
    try makeDirectory(destination_dir);
    try writeFile(source_file, "directory root content");
    try writeFile(source_nested_file, "directory nested content");

    var service: io_service.Service = .{};
    try service.init();
    defer service.deinit();

    var coordinator: io_coordinator.Coordinator = undefined;
    try coordinator.init(allocator, std.testing.io, &service);

    var window = try service.registerWindow();
    defer window.close();
    defer coordinator.deinit();

    try submitTransfer(allocator, window, .copy, destination_dir, source);
    try waitForContents(destination_file, "directory root content");
    try waitForContents(destination_nested_file, "directory nested content");

    try std.testing.expect(pathExists(source_file));
    try std.testing.expect(pathExists(source_nested_file));
}

fn directoryIdentity(path: []const u8) !struct {
    device: u64,
    inode: u64,
} {
    const zpath = try allocZ(std.testing.allocator, path);
    defer std.testing.allocator.free(zpath);

    var stat: c.struct_stat = undefined;
    if (c.lstat(zpath, &stat) != 0) return error.StatFailed;

    return .{
        .device = @intCast(stat.st_dev),
        .inode = @intCast(stat.st_ino),
    };
}

test "coordinator moves a same-filesystem directory tree" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    defer cleanup(temp, true);

    const source = try join(allocator, temp, "source");
    defer allocator.free(source);
    const source_nested = try join(allocator, source, "nested");
    defer allocator.free(source_nested);
    const source_file = try join(allocator, source_nested, "payload.txt");
    defer allocator.free(source_file);

    const destination_dir = try join(allocator, temp, "destination");
    defer allocator.free(destination_dir);
    const destination = try join(allocator, destination_dir, "source");
    defer allocator.free(destination);
    const destination_nested = try join(allocator, destination, "nested");
    defer allocator.free(destination_nested);
    const destination_file = try join(allocator, destination_nested, "payload.txt");
    defer allocator.free(destination_file);

    defer cleanup(destination_dir, true);
    defer cleanup(destination, true);
    defer cleanup(destination_nested, true);
    defer cleanup(destination_file, false);
    defer cleanup(source, true);
    defer cleanup(source_nested, true);
    defer cleanup(source_file, false);

    try makeDirectory(source);
    try makeDirectory(source_nested);
    try makeDirectory(destination_dir);
    try writeFile(source_file, "directory move content");
    const original_identity = try directoryIdentity(source);

    var service: io_service.Service = .{};
    try service.init();
    defer service.deinit();

    var coordinator: io_coordinator.Coordinator = undefined;
    try coordinator.init(allocator, std.testing.io, &service);

    var window = try service.registerWindow();
    defer window.close();
    defer coordinator.deinit();

    try submitTransfer(allocator, window, .move, destination_dir, source);
    try waitForContents(destination_file, "directory move content");
    try waitForRemoval(source);

    const moved_identity = try directoryIdentity(destination);
    try std.testing.expectEqual(original_identity.device, moved_identity.device);
    if (@import("platform").fs.hasAtomicRenameNoReplace()) {
        try std.testing.expectEqual(original_identity.inode, moved_identity.inode);
    }
}

test "coordinator moves atomic and cross-filesystem directories in one job" {
    if (!@import("platform").fs.hasAtomicRenameNoReplace())
        return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const ops = @import("ops.zig");

    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    defer ops.deleteRecursive(allocator, temp) catch {};

    const atomic_source = try join(allocator, temp, "atomic");
    defer allocator.free(atomic_source);
    const atomic_file = try join(allocator, atomic_source, "atomic.txt");
    defer allocator.free(atomic_file);

    var shm_template = "/dev/shm/rediwm_mixed_move_XXXXXX".*;
    const shm_dir = c.mkdtemp(&shm_template) orelse return error.SkipZigTest;
    const shm = std.mem.span(shm_dir);
    defer ops.deleteRecursive(allocator, shm) catch {};

    const recursive_source = try join(allocator, shm, "recursive");
    defer allocator.free(recursive_source);
    const recursive_nested = try join(allocator, recursive_source, "nested");
    defer allocator.free(recursive_nested);
    const recursive_file = try join(allocator, recursive_nested, "recursive.txt");
    defer allocator.free(recursive_file);

    const destination_dir = try join(allocator, temp, "destination");
    defer allocator.free(destination_dir);
    const atomic_destination = try join(allocator, destination_dir, "atomic");
    defer allocator.free(atomic_destination);
    const atomic_destination_file = try join(
        allocator,
        atomic_destination,
        "atomic.txt",
    );
    defer allocator.free(atomic_destination_file);
    const recursive_destination = try join(allocator, destination_dir, "recursive");
    defer allocator.free(recursive_destination);
    const recursive_destination_nested = try join(
        allocator,
        recursive_destination,
        "nested",
    );
    defer allocator.free(recursive_destination_nested);
    const recursive_destination_file = try join(
        allocator,
        recursive_destination_nested,
        "recursive.txt",
    );
    defer allocator.free(recursive_destination_file);

    try makeDirectory(atomic_source);
    try writeFile(atomic_file, "atomic payload");
    try makeDirectory(recursive_source);
    try makeDirectory(recursive_nested);
    try writeFile(recursive_file, "recursive payload");
    try makeDirectory(destination_dir);

    const atomic_identity = try directoryIdentity(atomic_source);
    const recursive_identity = try directoryIdentity(recursive_source);
    if (atomic_identity.device == recursive_identity.device)
        return error.SkipZigTest;

    var service: io_service.Service = .{};
    try service.init();
    defer service.deinit();

    var coordinator: io_coordinator.Coordinator = undefined;
    try coordinator.init(allocator, std.testing.io, &service);

    var window = try service.registerWindow();
    var view = support.View.init(window, &service);
    defer window.close();
    defer coordinator.deinit();

    try support.submitSources(
        allocator,
        window,
        .move,
        destination_dir,
        &.{ atomic_source, recursive_source },
    );

    try view.waitState(1, .completed);

    try waitForContents(atomic_destination_file, "atomic payload");
    try waitForContents(recursive_destination_file, "recursive payload");
    try std.testing.expect(!pathExists(atomic_source));
    try std.testing.expect(!pathExists(recursive_source));

    const moved_atomic = try directoryIdentity(atomic_destination);
    const moved_recursive = try directoryIdentity(recursive_destination);

    try std.testing.expectEqual(atomic_identity.device, moved_atomic.device);
    try std.testing.expectEqual(atomic_identity.inode, moved_atomic.inode);
    try std.testing.expectEqual(atomic_identity.device, moved_recursive.device);
    try std.testing.expect(recursive_identity.device != moved_recursive.device);
}

test "coordinator rejects an invalid transfer source" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    defer cleanup(temp, true);

    const missing_source = try join(allocator, temp, "does-not-exist");
    defer allocator.free(missing_source);
    const destination_dir = try join(allocator, temp, "destination");
    defer allocator.free(destination_dir);
    defer cleanup(destination_dir, true);
    try makeDirectory(destination_dir);

    var service: io_service.Service = .{};
    try service.init();
    defer service.deinit();

    var coordinator: io_coordinator.Coordinator = undefined;
    try coordinator.init(allocator, std.testing.io, &service);

    var window = try service.registerWindow();
    var window_view = support.View.init(window, &service);
    defer window.close();
    defer coordinator.deinit();

    try submitTransfer(allocator, window, .copy, destination_dir, missing_source);

    try std.testing.expectEqual(
        @backingInt(io_coordinator.RejectionCode.invalid_source),
        try window_view.failedSubmit(),
    );
    try std.testing.expectEqual(@as(usize, 0), blk: {
        var count: usize = 0;
        const zpath = try allocZ(allocator, destination_dir);
        defer allocator.free(zpath);
        const dir = c.opendir(zpath) orelse return error.OpenDirectoryFailed;
        defer _ = c.closedir(dir);
        while (c.readdir(dir)) |entry| {
            const name = std.mem.span(@as([*:0]const u8, @ptrCast(&entry.*.d_name)));
            if (!std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, ".."))
                count += 1;
        }
        break :blk count;
    });
}

test "multi-mount stall protection holds requests with any suspect path" {
    const allocator = std.testing.allocator;
    const stalls = @import("io_coordinator_stalls.zig");
    const Request = @import("io_requests.zig").Request;
    var coordinator: io_coordinator.Coordinator = undefined;
    coordinator.stalls = .{};
    defer coordinator.stalls.deinit(allocator);
    coordinator.stalls.table = .{
        .allocator = allocator,
        .bytes = try allocator.dupe(u8,
            \\22 1 8:2 / / rw - ext4 /dev/sda2 rw
            \\30 22 0:40 / /mnt/nas rw - nfs4 server:/ rw
        ),
    };
    const suspect = try allocator.dupe(u8, "/mnt/nas");
    errdefer if (coordinator.stalls.suspects.items.len == 0) allocator.free(suspect);
    try coordinator.stalls.suspects.append(allocator, suspect);

    const local = "/home/user/file";
    const remote = "/mnt/nas/file";
    const cases = [_]struct { request: Request, held: bool }{
        .{ .request = .{ .properties = .{ .paths = &.{ local, remote } } }, .held = true },
        .{ .request = .{ .properties = .{ .paths = &.{ remote, local } } }, .held = true },
        .{ .request = .{ .properties = .{ .paths = &.{ local, "/mnt/nas-backup/file" } } }, .held = false },
        .{ .request = .{ .change_permissions = .{
            .targets = &.{ .{ .path = local, .identity = null }, .{ .path = remote, .identity = null } },
            .bit = 0,
            .enabled = true,
        } }, .held = true },
        .{ .request = .{ .make_directory = .{ .path = remote } }, .held = true },
        .{ .request = .{ .make_directory = .{ .path = local } }, .held = false },
    };
    for (cases) |case| {
        const payload = try io_service.OwnedPayload.createRequest(allocator, case.request);
        defer payload.deinit();
        const task = @import("io_service_tasks.zig").Task{ .request = .{ .window_id = 1, .tag = 1, .payload = payload } };
        try std.testing.expectEqual(case.held, stalls.taskHeld(&coordinator, task));
    }
}

test "a hung worker does not stall the coordinator, other jobs or window calls" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    defer cleanup(temp, true);

    const hung_source = try join(allocator, temp, "hung.bin");
    defer allocator.free(hung_source);
    defer cleanup(hung_source, false);
    const other_source = try join(allocator, temp, "other.bin");
    defer allocator.free(other_source);
    defer cleanup(other_source, false);
    const hung_dir = try join(allocator, temp, "hung-destination");
    defer allocator.free(hung_dir);
    defer cleanup(hung_dir, true);
    const hung_destination = try join(allocator, hung_dir, "hung.bin");
    defer allocator.free(hung_destination);
    defer cleanup(hung_destination, false);
    const other_dir = try join(allocator, temp, "other-destination");
    defer allocator.free(other_dir);
    defer cleanup(other_dir, true);
    const other_destination = try join(allocator, other_dir, "other.bin");
    defer allocator.free(other_destination);
    defer cleanup(other_destination, false);

    try writeFile(hung_source, "parked like a hung mount");
    try writeFile(other_source, "copied while the other worker is parked");
    try makeDirectory(hung_dir);
    try makeDirectory(other_dir);

    var service: io_service.Service = .{};
    try service.init();
    defer service.deinit();

    var coordinator: io_coordinator.Coordinator = undefined;
    try coordinator.init(allocator, std.testing.io, &service);

    var window = try service.registerWindow();
    var window_view = support.View.init(window, &service);
    defer window.close();
    defer coordinator.deinit();
    // Runs before coordinator.deinit joins the workers, even on failure.
    const gate = io_operation_executor.test_gate;
    defer gate.release();
    // Job 1's copy unit parks on its worker, as on a hung mount.
    gate.arm();
    try submitTransfer(allocator, window, .copy, hung_dir, hung_source);
    for (0..1000) |_| {
        if (gate.parked.load(.acquire)) break;
        waitBriefly();
    } else return error.Timeout;

    // The coordinator keeps dispatching and reconciling: job 2 completes on
    // the other operation worker while job 1 is still parked.
    try submitTransfer(allocator, window, .copy, other_dir, other_source);
    try waitForContents(other_destination, "copied while the other worker is parked");
    try window_view.waitState(2, .completed);

    // Window-side calls do not wait on the parked work.
    var second = try service.registerWindow();
    second.close();
    try window_view.sync();

    // Cancellation is applied while the unit is still parked: the record
    // shows cancel_requested before the job can reach `cancelled`.
    try send(window, .{ .kind = .cancel_job, .job_id = 1 });
    _ = try window_view.waitFor(support.CancelRequested{ .id = 1 });
    try std.testing.expect(gate.parked.load(.acquire));

    // The job reaches `cancelled` only once the parked unit has returned.
    gate.release();
    try window_view.waitState(1, .cancelled);
}

test "group move refuses existing destination and moves a mixed selection into a fresh one" {
    if (!@import("platform").fs.hasAtomicRenameNoReplace()) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    defer cleanup(temp, true);
    const file = try join(allocator, temp, "Trip 1.jpg");
    defer allocator.free(file);
    defer cleanup(file, false);
    const dir = try join(allocator, temp, "Trip 2");
    defer allocator.free(dir);
    defer cleanup(dir, true);
    const child = try join(allocator, dir, "readme");
    defer allocator.free(child);
    defer cleanup(child, false);
    const destination = try join(allocator, temp, "Trip");
    defer allocator.free(destination);
    defer cleanup(destination, true);
    const moved_file = try join(allocator, destination, "Trip 1.jpg");
    defer allocator.free(moved_file);
    defer cleanup(moved_file, false);
    const moved_dir = try join(allocator, destination, "Trip 2");
    defer allocator.free(moved_dir);
    defer cleanup(moved_dir, true);
    const moved_child = try join(allocator, moved_dir, "readme");
    defer allocator.free(moved_child);
    defer cleanup(moved_child, false);

    try writeFile(file, "photo");
    try makeDirectory(dir);
    try writeFile(child, "notes");

    var service: io_service.Service = .{};
    try service.init();
    defer service.deinit();
    var coordinator: io_coordinator.Coordinator = undefined;
    try coordinator.init(allocator, std.testing.io, &service);
    var window = try service.registerWindow();
    defer window.close();
    defer coordinator.deinit();
    var view = support.View.init(window, &service);

    const Terminal = struct {
        tag: u64,
        pub fn matches(self: @This(), record: io_service.JobRecord) bool {
            return record.submit_tag == self.tag and record.state.isTerminal();
        }
    };
    try makeDirectory(destination);
    for ([_]u64{ 1, 2 }) |tag| {
        var command: io_service.Command = .{
            .kind = .submit_job,
            .submit_tag = tag,
            .payload = try io_service.OwnedPayload.createTransfer(allocator, .move, destination, &.{ file, dir }),
        };
        defer command.deinitPayload();
        command.payload.?.data.transfer.create_destination = true;
        try sendOwned(window, &command);
        const record = try view.waitFor(Terminal{ .tag = tag });
        if (tag == 1) {
            try std.testing.expectEqual(io_service.JobState.failed, record.state);
            try std.testing.expectEqual(@backingInt(io_coordinator.RejectionCode.folder_exists), record.error_code);
            try std.testing.expect(pathExists(file) and pathExists(child));
            cleanup(destination, true);
        } else {
            try std.testing.expectEqual(io_service.JobState.completed, record.state);
            try std.testing.expect(!pathExists(file) and !pathExists(dir));
            try waitForContents(moved_file, "photo");
            try waitForContents(moved_child, "notes");
        }
    }
}

test "group move collision preserves both entries and any already moved sibling" {
    if (!@import("platform").fs.hasAtomicRenameNoReplace()) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    defer cleanup(temp, true);
    const destination = try join(allocator, temp, "group");
    defer allocator.free(destination);
    try makeDirectory(destination);
    defer cleanup(destination, true);
    const first_target = try join(allocator, destination, "first");
    defer allocator.free(first_target);
    defer cleanup(first_target, false);
    const move = @import("io_move.zig");
    for ([_][]const u8{ "first", "second" }, 0..) |name, index| {
        const source = try join(allocator, temp, name);
        defer allocator.free(source);
        defer cleanup(source, false);
        const target = try join(allocator, destination, name);
        defer allocator.free(target);
        defer if (index == 1) cleanup(target, false);
        try writeFile(source, "original");
        if (index == 1) try writeFile(target, "arrived first");

        var completion = move.execute(allocator, .{
            .token = .{ .job_id = 1, .operation_id = @intCast(index + 1), .generation = 1 },
            .operation_kind = .move_entry,
            .input = try move.makeInputWithPolicy(allocator, source, target, true),
        });
        defer completion.deinit();
        if (index == 0) {
            try std.testing.expectEqual(io_manager.WorkResult.completed, completion.outcome);
            try std.testing.expect(!pathExists(source));
            try waitForContents(target, "original");
        } else {
            try std.testing.expectEqual(io_manager.WorkResult.failed, completion.outcome);
            try waitForContents(source, "original");
            try waitForContents(target, "arrived first");
            try waitForContents(first_target, "original");
        }
    }
}

test "group cancellation during preparation or before mkdir leaves the source alone" {
    if (!@import("platform").fs.hasAtomicRenameNoReplace()) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    defer cleanup(temp, true);
    const source = try join(allocator, temp, "photo.jpg");
    defer allocator.free(source);
    defer cleanup(source, false);
    const destination = try join(allocator, temp, "group");
    defer allocator.free(destination);
    defer cleanup(destination, true);
    try writeFile(source, "original");

    var service: io_service.Service = .{};
    try service.init();
    defer service.deinit();
    var coordinator: io_coordinator.Coordinator = undefined;
    try coordinator.init(allocator, std.testing.io, &service);
    var window = try service.registerWindow();
    defer window.close();
    defer coordinator.deinit();
    var view = support.View.init(window, &service);

    inline for (.{ @import("io_service_tasks.zig").test_gate, io_operation_executor.test_gate }, 1..) |gate, id| {
        gate.arm();
        defer gate.release();
        var command: io_service.Command = .{
            .kind = .submit_job,
            .payload = try io_service.OwnedPayload.createTransfer(allocator, .move, destination, &.{source}),
        };
        defer command.deinitPayload();
        command.payload.?.data.transfer.create_destination = true;
        try sendOwned(window, &command);
        for (0..1000) |_| {
            if (gate.parked.load(.acquire)) break;
            waitBriefly();
        } else return error.Timeout;
        try std.testing.expect(!pathExists(destination));

        try send(window, .{ .kind = .cancel_job, .job_id = id });
        _ = try view.waitFor(support.CancelRequested{ .id = id });
        gate.release();
        try view.waitState(id, .cancelled);
        try std.testing.expect(!pathExists(destination));
        try waitForContents(source, "original");
    }
}

test "group preparation and plan application failure leave no destination" {
    if (!@import("platform").fs.hasAtomicRenameNoReplace()) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    defer cleanup(temp, true);
    const source = try join(allocator, temp, "photo.jpg");
    defer allocator.free(source);
    defer cleanup(source, false);
    const destination = try join(allocator, temp, "group");
    defer allocator.free(destination);
    defer cleanup(destination, true);
    try writeFile(source, "original");

    const payload = try io_service.OwnedPayload.createTransfer(allocator, .move, destination, &.{source});
    defer payload.deinit();
    payload.data.transfer.create_destination = true;
    var plan = try @import("io_transfer_plan.zig").prepare(allocator, &payload.data.transfer);
    defer plan.deinit();
    try std.testing.expect(!pathExists(destination));
    plan.sources.items[0].destination_name = ""; // Force Manager rejection after adding the mkdir operation.

    var runtime = @import("io_runtime.zig").Runtime.init(allocator);
    defer runtime.deinit();
    var coordinator: io_coordinator.Coordinator = undefined;
    coordinator.allocator = allocator;
    coordinator.runtime = &runtime;
    const job = try runtime.manager.createJob(1);
    try std.testing.expectError(error.InvalidName, coordinator.applyTransferPlan(job, .move, &plan));
    try std.testing.expect(runtime.manager.discardPlanningJob(job));
    try std.testing.expect(!pathExists(destination));
    try waitForContents(source, "original");
}

test "retired conflict responses cannot authorize a subsequent file conflict" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    defer cleanup(temp, true);

    const destination_dir = try join(allocator, temp, "destination");
    defer allocator.free(destination_dir);
    try makeDirectory(destination_dir);
    defer cleanup(destination_dir, true);

    const source = try join(allocator, temp, "payload.txt");
    defer allocator.free(source);
    try writeFile(source, "source contents");
    defer cleanup(source, false);
    const destination = try join(allocator, destination_dir, "payload.txt");
    defer allocator.free(destination);
    try writeFile(destination, "existing");
    defer cleanup(destination, false);
    const renamed = try join(allocator, destination_dir, "delayed.txt");
    defer allocator.free(renamed);
    defer cleanup(renamed, false);

    const marker = try join(allocator, temp, "marker.txt");
    defer allocator.free(marker);
    try writeFile(marker, "barrier");
    defer cleanup(marker, false);
    const marker_copy = try join(allocator, destination_dir, "marker.txt");
    defer allocator.free(marker_copy);
    defer cleanup(marker_copy, false);

    var service: io_service.Service = .{};
    try service.init();
    defer service.deinit();
    var coordinator: io_coordinator.Coordinator = undefined;
    try coordinator.init(allocator, std.testing.io, &service);
    defer coordinator.deinit();
    var window = try service.registerWindow();
    defer window.close();
    var view = support.View.init(window, &service);

    try submitTransfer(allocator, window, .copy, destination_dir, source);
    const first = try view.waitFor(support.PendingConflict{});
    try resolveConflict(allocator, window, first.pending_conflict, .skip);
    try view.waitState(first.id, .completed);

    try submitTransfer(allocator, window, .copy, destination_dir, source);
    const second = try view.waitFor(support.PendingConflict{});
    try std.testing.expect(first.id != second.id);
    try std.testing.expect(first.pending_conflict != second.pending_conflict);

    // Simulate duplicate and delayed answers, including the final command
    // produced by a completed asynchronous free-name lookup.
    for ([_]io_service.ConflictAction{ .replace, .skip, .cancel, .retry, .merge }) |action| {
        var command: io_service.Command = .{
            .kind = .resolve_conflict,
            .payload = try io_service.OwnedPayload.createConflictResolution(
                allocator,
                first.pending_conflict,
                action,
                null,
            ),
        };
        defer command.deinitPayload();
        try sendConflictWithBackpressure(window, &command);
    }
    var rename: io_service.Command = .{
        .kind = .resolve_conflict,
        .payload = try io_service.OwnedPayload.createConflictResolution(
            allocator,
            first.pending_conflict,
            .rename,
            renamed,
        ),
    };
    defer rename.deinitPayload();
    try sendConflictWithBackpressure(window, &rename);

    // A later command on the same window must reach the coordinator.
    // Its successful copy is a processing barrier, not a timing sleep.
    try submitTransfer(allocator, window, .copy, destination_dir, marker);
    try waitForContents(marker_copy, "barrier");
    try view.sync();
    const still_pending = view.find(second.id) orelse return error.MissingConflictJob;
    try std.testing.expectEqual(second.pending_conflict, still_pending.pending_conflict);
    const kept = try readFile(allocator, destination);
    defer allocator.free(kept);
    try std.testing.expectEqualStrings("existing", kept);
    try std.testing.expect(!pathExists(renamed));

    // Positive control: the current conflict remains answerable.
    try resolveConflict(allocator, window, second.pending_conflict, .replace);
    try view.waitState(second.id, .completed);
    try waitForContents(destination, "source contents");
    try std.testing.expect(pathExists(source));
    try std.testing.expect(!pathExists(renamed));
}


test "orphaned directory conflict rejects another window's retired merge answer" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    defer cleanup(temp, true);

    const source = try join(allocator, temp, "folder");
    defer allocator.free(source);
    try makeDirectory(source);
    defer cleanup(source, true);
    const child = try join(allocator, source, "child.txt");
    defer allocator.free(child);
    try writeFile(child, "child contents");
    defer cleanup(child, false);

    const destination_dir = try join(allocator, temp, "destination");
    defer allocator.free(destination_dir);
    try makeDirectory(destination_dir);
    defer cleanup(destination_dir, true);
    const destination = try join(allocator, destination_dir, "folder");
    defer allocator.free(destination);
    try makeDirectory(destination);
    defer cleanup(destination, true);
    const sentinel = try join(allocator, destination, "sentinel.txt");
    defer allocator.free(sentinel);
    try writeFile(sentinel, "preserve");
    defer cleanup(sentinel, false);
    const copied = try join(allocator, destination, "child.txt");
    defer allocator.free(copied);
    defer cleanup(copied, false);

    const marker = try join(allocator, temp, "marker.txt");
    defer allocator.free(marker);
    try writeFile(marker, "barrier");
    defer cleanup(marker, false);
    const marker_copy = try join(allocator, destination_dir, "marker.txt");
    defer allocator.free(marker_copy);
    defer cleanup(marker_copy, false);

    var service: io_service.Service = .{};
    try service.init();
    defer service.deinit();
    var coordinator: io_coordinator.Coordinator = undefined;
    try coordinator.init(allocator, std.testing.io, &service);
    var owner = try service.registerWindow();
    var owner_closed = false;
    defer if (!owner_closed) owner.close();
    var observer = try service.registerWindow();
    defer observer.close();
    defer coordinator.deinit();
    var view = support.View.init(observer, &service);

    try submitTransfer(allocator, owner, .copy, destination_dir, source);
    const first = try view.waitFor(support.PendingConflict{});
    try resolveConflict(allocator, observer, first.pending_conflict, .skip);
    try view.waitState(first.id, .completed);

    try submitTransfer(allocator, owner, .copy, destination_dir, source);
    const second = try view.waitFor(support.PendingConflict{});
    try std.testing.expect(first.id != second.id);
    try std.testing.expect(first.pending_conflict != second.pending_conflict);
    owner.close();
    owner_closed = true;

    try resolveConflict(allocator, observer, first.pending_conflict, .merge);
    try submitTransfer(allocator, observer, .copy, destination_dir, marker);
    try waitForContents(marker_copy, "barrier");
    try view.sync();
    const pending = view.find(second.id) orelse return error.MissingConflictJob;
    try std.testing.expectEqual(second.pending_conflict, pending.pending_conflict);
    try std.testing.expect(pending.conflict_orphaned);
    try std.testing.expect(!pathExists(copied));
    try waitForContents(sentinel, "preserve");

    // The surviving window can still explicitly approve the current conflict.
    try resolveConflict(allocator, observer, second.pending_conflict, .merge);
    try view.waitState(second.id, .completed);
    try waitForContents(copied, "child contents");
    try waitForContents(sentinel, "preserve");
    try waitForContents(child, "child contents");
}

// The service deliberately bounds control admission. Retain the owned payload
// across transient admission failures, and never treat rejection as delivery.
fn sendConflictWithBackpressure(window: io_service.Handle, command: *io_service.Command) !void {
    for (0..1000) |_| {
        window.trySendOwned(command) catch |err| switch (err) {
            error.ServiceBusy, error.ControlQueueFull => {
                waitBriefly();
                continue;
            },
            else => return err,
        };
        return;
    }
    return error.Timeout;
}


test "occupied rename suggestion preserves both destinations and asks again" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    defer cleanup(temp, true);

    const destination_dir = try join(allocator, temp, "destination");
    defer allocator.free(destination_dir);
    try makeDirectory(destination_dir);
    defer cleanup(destination_dir, true);
    const source = try join(allocator, temp, "payload.txt");
    defer allocator.free(source);
    try writeFile(source, "source contents");
    defer cleanup(source, false);
    const original = try join(allocator, destination_dir, "payload.txt");
    defer allocator.free(original);
    try writeFile(original, "original destination");
    defer cleanup(original, false);
    const suggestion = try join(allocator, destination_dir, "payload (1).txt");
    defer allocator.free(suggestion);
    defer cleanup(suggestion, false);
    const available = try join(allocator, destination_dir, "payload (2).txt");
    defer allocator.free(available);
    defer cleanup(available, false);

    var service: io_service.Service = .{};
    try service.init();
    defer service.deinit();
    var coordinator: io_coordinator.Coordinator = undefined;
    try coordinator.init(allocator, std.testing.io, &service);
    defer coordinator.deinit();
    var window = try service.registerWindow();
    defer window.close();
    var view = support.View.init(window, &service);

    try submitTransfer(allocator, window, .copy, destination_dir, source);
    const first = try view.waitFor(support.PendingConflict{});

    // Model the interval between a successful free-name lookup and its
    // delayed resolution command: the suggestion is no longer available.
    try std.testing.expect(!pathExists(suggestion));
    try writeFile(suggestion, "independent occupant");
    var rename: io_service.Command = .{
        .kind = .resolve_conflict,
        .payload = try io_service.OwnedPayload.createConflictResolution(
            allocator,
            first.pending_conflict,
            .rename,
            suggestion,
        ),
    };
    defer rename.deinitPayload();
    try sendConflictWithBackpressure(window, &rename);

    const NextConflict = struct {
        job_id: io_service.JobId,
        retired_id: io_manager.ConflictId,

        pub fn matches(self: @This(), record: io_service.JobRecord) bool {
            return record.id == self.job_id and
                record.pending_conflict != 0 and
                record.pending_conflict != self.retired_id;
        }
    };
    const second = try view.waitFor(NextConflict{
        .job_id = first.id,
        .retired_id = first.pending_conflict,
    });
    try waitForContents(original, "original destination");
    try waitForContents(suggestion, "independent occupant");
    try waitForContents(source, "source contents");
    try std.testing.expect(!pathExists(available));

    // Positive control: explicit approval of a genuinely free name.
    var retry: io_service.Command = .{
        .kind = .resolve_conflict,
        .payload = try io_service.OwnedPayload.createConflictResolution(
            allocator,
            second.pending_conflict,
            .rename,
            available,
        ),
    };
    defer retry.deinitPayload();
    try sendConflictWithBackpressure(window, &retry);
    try view.waitState(first.id, .completed);
    try waitForContents(available, "source contents");
    try waitForContents(original, "original destination");
    try waitForContents(suggestion, "independent occupant");
    try waitForContents(source, "source contents");
}


test "occupied directory rename suggestion does not implicitly merge descendants" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    defer cleanup(temp, true);
    const source = try join(allocator, temp, "folder");
    defer allocator.free(source);
    try makeDirectory(source);
    defer cleanup(source, true);
    const child = try join(allocator, source, "child.txt");
    defer allocator.free(child);
    try writeFile(child, "source child");
    defer cleanup(child, false);
    const destination_dir = try join(allocator, temp, "destination");
    defer allocator.free(destination_dir);
    try makeDirectory(destination_dir);
    defer cleanup(destination_dir, true);
    const original = try join(allocator, destination_dir, "folder");
    defer allocator.free(original);
    try makeDirectory(original);
    defer cleanup(original, true);
    const original_child = try join(allocator, original, "child.txt");
    defer allocator.free(original_child);
    try writeFile(original_child, "original child");
    defer cleanup(original_child, false);
    const suggestion = try join(allocator, destination_dir, "folder (1)");
    defer allocator.free(suggestion);
    defer cleanup(suggestion, true);
    const sentinel = try join(allocator, suggestion, "sentinel.txt");
    defer allocator.free(sentinel);
    defer cleanup(sentinel, false);
    const forbidden_child = try join(allocator, suggestion, "child.txt");
    defer allocator.free(forbidden_child);
    defer cleanup(forbidden_child, false);
    const available = try join(allocator, destination_dir, "folder (2)");
    defer allocator.free(available);
    defer cleanup(available, true);
    const copied = try join(allocator, available, "child.txt");
    defer allocator.free(copied);
    defer cleanup(copied, false);

    var service: io_service.Service = .{};
    try service.init();
    defer service.deinit();
    var coordinator: io_coordinator.Coordinator = undefined;
    try coordinator.init(allocator, std.testing.io, &service);
    defer coordinator.deinit();
    var window = try service.registerWindow();
    defer window.close();
    var view = support.View.init(window, &service);
    try submitTransfer(allocator, window, .copy, destination_dir, source);
    const first = try view.waitFor(support.PendingConflict{});

    try std.testing.expect(!pathExists(suggestion));
    try makeDirectory(suggestion);
    try writeFile(sentinel, "independent directory");
    var rename: io_service.Command = .{
        .kind = .resolve_conflict,
        .payload = try io_service.OwnedPayload.createConflictResolution(
            allocator, first.pending_conflict, .rename, suggestion,
        ),
    };
    defer rename.deinitPayload();
    try sendConflictWithBackpressure(window, &rename);
    const NextConflict = struct {
        job_id: io_service.JobId,
        retired_id: io_manager.ConflictId,

        pub fn matches(self: @This(), record: io_service.JobRecord) bool {
            return record.id == self.job_id and record.pending_conflict != 0 and
                record.pending_conflict != self.retired_id;
        }
    };
    const second = try view.waitFor(NextConflict{
        .job_id = first.id,
        .retired_id = first.pending_conflict,
    });
    try waitForContents(original_child, "original child");
    try waitForContents(sentinel, "independent directory");
    try std.testing.expect(!pathExists(forbidden_child));

    var retry: io_service.Command = .{
        .kind = .resolve_conflict,
        .payload = try io_service.OwnedPayload.createConflictResolution(
            allocator, second.pending_conflict, .rename, available,
        ),
    };
    defer retry.deinitPayload();
    try sendConflictWithBackpressure(window, &retry);
    try view.waitState(first.id, .completed);
    try waitForContents(copied, "source child");
    try waitForContents(child, "source child");
    try waitForContents(original_child, "original child");
    try waitForContents(sentinel, "independent directory");
    try std.testing.expect(!pathExists(forbidden_child));
}


test "service conflict Rename rejects relocation and preserves sibling approval" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    defer cleanup(temp, true);
    const destination = try join(allocator, temp, "destination");
    defer allocator.free(destination);
    try makeDirectory(destination);
    const source = try join(allocator, temp, "payload.txt");
    defer allocator.free(source);
    try writeFile(source, "source contents");
    const original = try join(allocator, destination, "payload.txt");
    defer allocator.free(original);
    try writeFile(original, "original");
    const outside = try join(allocator, temp, "outside.txt");
    defer allocator.free(outside);
    const sibling = try join(allocator, destination, "renamed.txt");
    defer allocator.free(sibling);
    const marker = try join(allocator, temp, "marker.txt");
    defer allocator.free(marker);
    try writeFile(marker, "barrier");
    const marker_copy = try join(allocator, destination, "marker.txt");
    defer allocator.free(marker_copy);
    const traversal = try join(allocator, destination, "../outside.txt");
    defer allocator.free(traversal);

    var service: io_service.Service = .{};
    try service.init();
    defer service.deinit();
    var coordinator: io_coordinator.Coordinator = undefined;
    try coordinator.init(allocator, std.testing.io, &service);
    defer coordinator.deinit();
    var window = try service.registerWindow();
    defer window.close();
    var view = support.View.init(window, &service);

    try submitTransfer(allocator, window, .copy, destination, source);
    const first = try view.waitFor(support.PendingConflict{});
    for ([_][]const u8{ outside, traversal, original }) |candidate| {
        var command: io_service.Command = .{
            .kind = .resolve_conflict,
            .payload = try io_service.OwnedPayload.createConflictResolution(
                allocator, first.pending_conflict, .rename, candidate,
            ),
        };
        defer command.deinitPayload();
        try sendConflictWithBackpressure(window, &command);
    }
    try submitTransfer(allocator, window, .copy, destination, marker);
    try waitForContents(marker_copy, "barrier");
    try view.sync();
    const pending = view.find(first.id) orelse return error.MissingConflictJob;
    try std.testing.expectEqual(first.pending_conflict, pending.pending_conflict);
    try std.testing.expect(!pathExists(outside));
    try std.testing.expect(!pathExists(sibling));
    try waitForContents(original, "original");
    try waitForContents(source, "source contents");

    var valid: io_service.Command = .{
        .kind = .resolve_conflict,
        .payload = try io_service.OwnedPayload.createConflictResolution(
            allocator, first.pending_conflict, .rename, sibling,
        ),
    };
    defer valid.deinitPayload();
    try sendConflictWithBackpressure(window, &valid);
    try view.waitState(first.id, .completed);
    try waitForContents(sibling, "source contents");
    try waitForContents(original, "original");
    try waitForContents(source, "source contents");
    try std.testing.expect(!pathExists(outside));
}
