const std = @import("std");
const builtin = @import("builtin");
const c = @import("c_gfx");
const io_manager = @import("io_manager.zig");
const io_tree = @import("io_tree.zig");
const io_discovery = @import("io_discovery.zig");
const io_discovery_executor = @import("io_discovery_executor.zig");
const operation_executor = @import("io_operation_executor.zig");
const archive = @import("archive.zig");
const archive_create = @import("archive_create.zig");
const ops = @import("ops.zig");
const io_resource_ledger = @import("io_resource_ledger.zig");
const io_thread_guard = @import("io_thread_guard.zig");
const platform_fs = @import("platform").fs;

fn allocZ(allocator: std.mem.Allocator, value: []const u8) ![:0]u8 {
    const result = try allocator.allocSentinel(u8, value.len, 0);
    @memcpy(result, value);
    return result;
}

fn makeTempDir(buffer: []u8) ![]const u8 {
    return makeTempDirAt(buffer, "/tmp");
}

fn makeTempDirAt(buffer: []u8, parent: []const u8) ![]const u8 {
    _ = try std.fmt.bufPrint(
        buffer,
        "{s}/rediwm_io_runtime_XXXXXX\x00",
        .{parent},
    );
    const result = c.mkdtemp(@ptrCast(buffer.ptr)) orelse return error.MkdtempFailed;
    return std.mem.span(@as([*:0]const u8, @ptrCast(result)));
}

fn join(
    allocator: std.mem.Allocator,
    parent: []const u8,
    name: []const u8,
) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ parent, name });
}

fn makeDirectory(path: []const u8) !void {
    const zpath = try allocZ(std.testing.allocator, path);
    defer std.testing.allocator.free(zpath);
    if (c.mkdir(zpath, 0o755) != 0) return error.MkdirFailed;
}

fn makeSymlink(target: []const u8, path: []const u8) !void {
    const allocator = std.testing.allocator;
    const ztarget = try allocZ(allocator, target);
    defer allocator.free(ztarget);
    const zpath = try allocZ(allocator, path);
    defer allocator.free(zpath);
    if (c.symlink(ztarget, zpath) != 0) return error.SymlinkFailed;
}

fn readLink(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const zpath = try allocZ(allocator, path);
    defer allocator.free(zpath);
    var buffer: [4096]u8 = undefined;
    const count = c.readlink(zpath, &buffer, buffer.len);
    if (count < 0) return error.ReadlinkFailed;
    return allocator.dupe(u8, buffer[0..@intCast(count)]);
}

fn writeFile(path: []const u8, contents: []const u8) !void {
    const zpath = try allocZ(std.testing.allocator, path);
    defer std.testing.allocator.free(zpath);
    const fd = c.open(
        zpath,
        c.O_WRONLY | c.O_CREAT | c.O_EXCL | c.O_CLOEXEC,
        @as(c_uint, 0o600),
    );
    if (fd < 0) return error.OpenFailed;
    defer _ = c.close(fd);
    const count = c.write(fd, contents.ptr, contents.len);
    if (count != contents.len) return error.WriteFailed;
}

fn readFile(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const zpath = try allocZ(allocator, path);
    defer allocator.free(zpath);
    const fd = c.open(zpath, c.O_RDONLY | c.O_CLOEXEC, @as(c_uint, 0));
    if (fd < 0) return error.OpenFailed;
    defer _ = c.close(fd);
    var buffer: [4096]u8 = undefined;
    const count = c.read(fd, &buffer, buffer.len);
    if (count < 0) return error.ReadFailed;
    return allocator.dupe(u8, buffer[0..@intCast(count)]);
}

fn singleStagedFile(
    allocator: std.mem.Allocator,
    directory_path: []const u8,
) ![]u8 {
    const zpath = try allocZ(allocator, directory_path);
    defer allocator.free(zpath);
    const directory = c.opendir(zpath) orelse return error.OpenDirectoryFailed;
    defer _ = c.closedir(directory);

    var filename: ?[]u8 = null;
    defer if (filename) |value| allocator.free(value);

    while (true) {
        const entry = c.readdir(directory) orelse break;
        const name = std.mem.span(
            @as([*:0]const u8, @ptrCast(&entry.*.d_name)),
        );
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, ".."))
            continue;
        if (filename != null) return error.MultipleStagedFiles;
        if (!std.mem.startsWith(u8, name, ".rediwm-create-"))
            return error.UnexpectedStagedFile;
        filename = try allocator.dupe(u8, name);
    }

    return std.fs.path.join(
        allocator,
        &.{ directory_path, filename orelse return error.MissingStagedFile },
    );
}

fn metadataForPath(path: []const u8) !io_tree.Metadata {
    const allocator = std.testing.allocator;
    const zpath = try allocZ(allocator, path);
    defer allocator.free(zpath);
    var stat: c.struct_stat = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.lstat(zpath, &stat));
    return .{
        .size = @intCast(@max(stat.st_size, 0)),
        .mode = @intCast(stat.st_mode),
        .device_id = @intCast(stat.st_dev),
        .inode_id = @intCast(stat.st_ino),
        .mtime_sec = @intCast(stat.st_mtim.tv_sec),
        .mtime_nsec = @intCast(stat.st_mtim.tv_nsec),
        .ctime_sec = @intCast(stat.st_ctim.tv_sec),
        .ctime_nsec = @intCast(stat.st_ctim.tv_nsec),
    };
}

fn cleanup(path: []const u8, directory: bool) void {
    const zpath = allocZ(std.heap.page_allocator, path) catch return;
    defer std.heap.page_allocator.free(zpath);
    if (directory) {
        _ = c.rmdir(zpath);
    } else {
        _ = c.unlink(zpath);
    }
}

fn waitForOne(runtime: *operation_executor.Runtime) !void {
    var descriptors = [_]std.posix.pollfd{.{
        .fd = runtime.wakeFd(),
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    while (true) {
        const rc = std.posix.system.poll(&descriptors, 1, 5_000);
        switch (std.posix.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return error.TimedOutWaitingForExecutor;
                _ = runtime.drainWake();
                return;
            },
            .INTR => continue,
            else => return error.ExecutorPollFailed,
        }
    }
}

fn waitForDiscovery(executor: *io_discovery_executor.Executor) !void {
    var descriptors = [_]std.posix.pollfd{.{
        .fd = executor.wakeFd(),
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    while (true) {
        const rc = std.posix.system.poll(&descriptors, 1, 5_000);
        switch (std.posix.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return error.TimedOutWaitingForDiscovery;
                _ = executor.drainWake();
                return;
            },
            .INTR => continue,
            else => return error.DiscoveryPollFailed,
        }
    }
}

/// Waits up to `timeout_ms` for whichever executor finishes next. With more
/// than one worker a pass can dispatch nothing while earlier work is still
/// running; looping again without waiting spins, and a fast build spends its
/// pass budget before that work completes.
fn waitForEither(runtime: *operation_executor.Runtime, discovery: *io_discovery_executor.Executor, timeout_ms: i32) !void {
    var descriptors = [_]std.posix.pollfd{
        .{ .fd = runtime.wakeFd(), .events = std.posix.POLL.IN, .revents = 0 },
        .{ .fd = discovery.wakeFd(), .events = std.posix.POLL.IN, .revents = 0 },
    };
    while (true) {
        const rc = std.posix.system.poll(&descriptors, descriptors.len, timeout_ms);
        switch (std.posix.errno(rc)) {
            .SUCCESS => {
                if (descriptors[0].revents != 0) _ = runtime.drainWake();
                if (descriptors[1].revents != 0) _ = discovery.drainWake();
                return;
            },
            .INTR => continue,
            else => return error.ExecutorPollFailed,
        }
    }
}

fn writeArchiveFixture(path: []const u8) !void {
    const api = @import("c_archive");
    const writer = api.archive_write_new() orelse return error.OutOfMemory;
    defer _ = api.archive_write_free(writer);

    try std.testing.expectEqual(@as(c_int, 0), api.archive_write_set_format_zip(writer));
    const zpath = try allocZ(std.testing.allocator, path);
    defer std.testing.allocator.free(zpath);
    try std.testing.expectEqual(
        @as(c_int, 0),
        api.archive_write_open_filename(writer, zpath),
    );

    const entry = api.archive_entry_new() orelse return error.OutOfMemory;
    defer api.archive_entry_free(entry);
    api.archive_entry_set_pathname(entry, "nested/payload.txt");
    api.archive_entry_set_filetype(entry, c.S_IFREG);
    api.archive_entry_set_perm(entry, 0o644);
    api.archive_entry_set_size(entry, 7);
    try std.testing.expectEqual(@as(c_int, 0), api.archive_write_header(writer, entry));
    try std.testing.expectEqual(
        @as(isize, 7),
        api.archive_write_data(writer, "payload", 7),
    );
    const second_entry = api.archive_entry_new() orelse return error.OutOfMemory;
    defer api.archive_entry_free(second_entry);
    api.archive_entry_set_pathname(second_entry, "other.txt");
    api.archive_entry_set_filetype(second_entry, c.S_IFREG);
    api.archive_entry_set_perm(second_entry, 0o644);
    api.archive_entry_set_size(second_entry, 6);
    try std.testing.expectEqual(@as(c_int, 0), api.archive_write_header(writer, second_entry));
    try std.testing.expectEqual(@as(isize, 6), api.archive_write_data(writer, "second", 6));
    const omitted_entry = api.archive_entry_new() orelse return error.OutOfMemory;
    defer api.archive_entry_free(omitted_entry);
    api.archive_entry_set_pathname(omitted_entry, "unselected.txt");
    api.archive_entry_set_filetype(omitted_entry, c.S_IFREG);
    api.archive_entry_set_perm(omitted_entry, 0o644);
    api.archive_entry_set_size(omitted_entry, 4);
    try std.testing.expectEqual(@as(c_int, 0), api.archive_write_header(writer, omitted_entry));
    try std.testing.expectEqual(@as(isize, 4), api.archive_write_data(writer, "omit", 4));
    try std.testing.expectEqual(@as(c_int, 0), api.archive_write_close(writer));
}

fn expectDirectoryEmpty(path: []const u8) !void {
    const zpath = try allocZ(std.testing.allocator, path);
    defer std.testing.allocator.free(zpath);
    const directory = c.opendir(zpath) orelse return error.OpenDirectoryFailed;
    defer _ = c.closedir(directory);

    while (true) {
        const entry = c.readdir(directory) orelse break;
        const name = std.mem.span(@as([*:0]const u8, @ptrCast(&entry.*.d_name)));
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        return error.DirectoryNotEmpty;
    }
}

test "operation Runtime uses the supplied shared resource ledger" {
    var manager = io_manager.Manager.init(std.testing.allocator);
    defer manager.deinit();

    var ledger = io_resource_ledger.Ledger.init(std.testing.allocator);
    defer ledger.deinit();

    var runtime = try operation_executor.Runtime.initWithLedger(
        std.testing.allocator,
        &manager,
        &ledger,
        1,
        1,
    );
    defer runtime.deinit();

    try std.testing.expect(runtime.executor.ledger == &ledger);
    try std.testing.expect(runtime.executor.owned_ledger == null);
    try std.testing.expect(ledger.isEmpty());
}

test "Manager operations execute directory creation before dependent symlink and file work" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    defer cleanup(temp, true);

    const source = try join(allocator, temp, "source");
    defer allocator.free(source);
    defer cleanup(source, true);
    const destination_base = try join(allocator, temp, "destination");
    defer allocator.free(destination_base);
    defer cleanup(destination_base, true);
    try makeDirectory(source);
    try makeDirectory(destination_base);

    const source_link = try join(allocator, source, "relative-link");
    defer allocator.free(source_link);
    defer cleanup(source_link, false);
    try makeSymlink("../missing/target", source_link);

    const source_file = try join(allocator, source, "payload.txt");
    defer allocator.free(source_file);
    defer cleanup(source_file, false);
    try writeFile(source_file, "executor integration");

    const destination_root = try join(allocator, destination_base, "source");
    defer allocator.free(destination_root);
    defer cleanup(destination_root, true);
    const destination_link = try join(allocator, destination_root, "relative-link");
    defer allocator.free(destination_link);
    defer cleanup(destination_link, false);
    const destination_file = try join(allocator, destination_root, "payload.txt");
    defer allocator.free(destination_file);
    defer cleanup(destination_file, false);

    var manager = io_manager.Manager.init(allocator);
    defer manager.deinit();
    const job = try manager.createJob(null);
    const root_id = try manager.addTreeRoot(
        job,
        "source",
        .directory,
        .{ .mode = 0o755 },
        null,
    );
    const link_id = try manager.addTreeEntry(
        job,
        root_id,
        "relative-link",
        .symlink,
        .{},
        "../missing/target",
    );
    const file_id = try manager.addTreeEntry(
        job,
        root_id,
        "payload.txt",
        .regular_file,
        .{},
        null,
    );
    try manager.startDiscovery(job, source);
    try manager.setDestinationDirectory(job, destination_base);

    const directory_operation = try manager.addEntryOperation(job, root_id, .create_directory);
    const symlink_operation = try manager.addEntryOperation(job, link_id, .copy_symlink);
    const file_operation = try manager.addEntryOperation(job, file_id, .copy_file);
    try manager.queueJob(job);

    var runtime = try operation_executor.Runtime.init(allocator, &manager, 1, 1);
    defer runtime.deinit();

    try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
    try waitForOne(&runtime);
    try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());
    try std.testing.expectEqual(
        io_manager.OperationState.completed,
        manager.operationState(job, directory_operation).?,
    );

    // The parent directory completion unlocks its children. Symlink work
    // has higher scheduler priority than regular-file copying.
    try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
    try waitForOne(&runtime);
    try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());
    try std.testing.expectEqual(
        io_manager.OperationState.completed,
        manager.operationState(job, symlink_operation).?,
    );

    try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
    try waitForOne(&runtime);
    try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());
    // The data-transfer unit yields for the durability flush.
    try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
    try waitForOne(&runtime);
    try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());
    try std.testing.expectEqual(
        io_manager.OperationState.completed,
        manager.operationState(job, file_operation).?,
    );

    const stored_target = try readLink(allocator, destination_link);
    defer allocator.free(stored_target);
    try std.testing.expectEqualStrings("../missing/target", stored_target);

    const copied_contents = try readFile(allocator, destination_file);
    defer allocator.free(copied_contents);
    try std.testing.expectEqualStrings("executor integration", copied_contents);
}

test "Manager Runtime copies a standalone regular-file root" {
    const allocator = std.testing.allocator;
    const contents = "standalone Manager copy";
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);

    const source = try join(allocator, temp, "payload.bin");
    defer allocator.free(source);
    const destination_dir = try join(allocator, temp, "destination");
    defer allocator.free(destination_dir);
    const destination = try join(allocator, destination_dir, "payload.bin");
    defer allocator.free(destination);
    defer {
        cleanup(destination, false);
        cleanup(source, false);
        cleanup(destination_dir, true);
        cleanup(temp, true);
    }

    try makeDirectory(destination_dir);
    try writeFile(source, contents);

    var manager = io_manager.Manager.init(allocator);
    defer manager.deinit();
    const job = try manager.createJob(null);
    const root = try manager.addTreeRoot(
        job,
        "payload.bin",
        .regular_file,
        .{},
        null,
    );
    try manager.setRootSourcePath(job, root, source);
    try manager.setDestinationDirectory(job, destination_dir);
    const operation_id = try manager.addEntryOperation(job, root, .copy_file);
    try manager.queueJob(job);

    var runtime = try operation_executor.Runtime.init(allocator, &manager, 1, 4);
    defer runtime.deinit();
    runtime.setProfilingEnabled(true);

    while (!manager.jobState(job).?.isTerminal()) {
        try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
        try waitForOne(&runtime);
        try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());
    }

    try std.testing.expectEqual(io_manager.JobState.completed, manager.jobState(job).?);
    const progress = manager.entryOperationView(job, root).?;
    const expected_bytes: u64 = contents.len;
    try std.testing.expectEqual(expected_bytes, progress.progress_bytes);
    try std.testing.expectEqual(expected_bytes, progress.progress_total_bytes);

    const metrics = manager.operationCopyMetrics(job, operation_id).?;
    const transferred_bytes =
        metrics.reflink_bytes +
        metrics.copy_file_range_bytes +
        metrics.buffered_write_bytes;
    try std.testing.expectEqual(expected_bytes, transferred_bytes);
    try std.testing.expect(metrics.elapsed_ns > 0);

    const copied_contents = try readFile(allocator, destination);
    defer allocator.free(copied_contents);
    try std.testing.expectEqualStrings(contents, copied_contents);
}

test "Manager Runtime extracts archives into owned staging leases" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    const source = try join(allocator, temp, "sample.zip");
    defer allocator.free(source);
    const destination = try join(allocator, temp, "destination");
    defer allocator.free(destination);
    defer {
        cleanup(source, false);
        cleanup(destination, true);
        cleanup(temp, true);
    }

    try writeArchiveFixture(source);
    try makeDirectory(destination);

    var manager = io_manager.Manager.init(allocator);
    defer manager.deinit();
    const job = try manager.createJob(null);
    const operation = try manager.addArchiveOperation(
        job,
        .archive_extract,
        .{
            .source_path = source,
            .staging_parent = destination,
        },
    );
    try manager.setDestinationDirectory(job, destination);
    try manager.queueJob(job);

    var runtime = try operation_executor.Runtime.init(allocator, &manager, 1, 2);
    defer runtime.deinit();
    try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
    try waitForOne(&runtime);
    try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());

    try std.testing.expectEqual(
        io_manager.OperationState.waiting,
        manager.operationState(job, operation).?,
    );
    const staging_token = runtime.archiveStagingToken(job, operation) orelse
        return error.MissingArchiveStagingToken;
    try std.testing.expectEqual(job, staging_token.job_id);
    try std.testing.expectEqual(operation, staging_token.operation_id);
    try std.testing.expectEqual(@as(u64, 1), staging_token.generation);
    const staging_path = try allocator.dupe(
        u8,
        runtime.archiveStagingPath(staging_token) orelse return error.MissingArchiveStaging,
    );
    defer allocator.free(staging_path);

    const extracted = try join(allocator, staging_path, "nested/payload.txt");
    defer allocator.free(extracted);
    const contents = try readFile(allocator, extracted);
    defer allocator.free(contents);
    try std.testing.expectEqualStrings("payload", contents);

    // Staging stays with the executor until publication has drained.
    try std.testing.expect(runtime.detachArchiveStaging(job, operation) == null);
    try manager.closeArchivePublication(staging_token);
    try std.testing.expectEqual(@as(?bool, true), manager.archivePublicationReady(staging_token));
    const detached = runtime.detachArchiveStaging(job, operation) orelse return error.MissingArchiveStaging;
    // The caller destroys it (the coordinator hands it to a worker).
    try ops.deleteRecursive(allocator, detached.path);
    allocator.free(detached.path);
    try runtime.context.ledger.release(detached.handle, .operation_executor);

    const staging_z = try allocZ(allocator, staging_path);
    defer allocator.free(staging_z);
    var staging_stat: c.struct_stat = undefined;
    try std.testing.expect(c.lstat(staging_z, &staging_stat) != 0);
    try std.testing.expect(manager.completeArchivePublication(staging_token));
    try std.testing.expectEqual(io_manager.JobState.completed, manager.jobState(job).?);
}

test "Manager Runtime creates ZIP archives into owned staging leases" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    defer ops.deleteRecursive(allocator, temp) catch {};

    const source = try join(allocator, temp, "payload.txt");
    defer allocator.free(source);
    try writeFile(source, "archive creation worker payload");

    const destination = try join(allocator, temp, "destination");
    defer allocator.free(destination);
    try makeDirectory(destination);

    var manager = io_manager.Manager.init(allocator);
    defer manager.deinit();
    const job = try manager.createJob(null);
    const operation = try manager.addArchiveCreateOperation(job, .{
        .destination = destination,
        .final_name = "Created.zip",
        .sources = &.{source},
        .compression = .normal,
    });
    try manager.setDestinationDirectory(job, destination);
    try manager.queueJob(job);

    var runtime = try operation_executor.Runtime.init(
        allocator,
        &manager,
        1,
        2,
    );
    defer runtime.deinit();

    try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
    try waitForOne(&runtime);
    try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());

    try std.testing.expectEqual(
        io_manager.OperationState.waiting,
        manager.operationState(job, operation).?,
    );
    try std.testing.expectEqual(
        io_manager.JobState.waiting,
        manager.jobState(job).?,
    );

    const token = runtime.archiveStagingToken(job, operation) orelse
        return error.MissingArchiveStagingToken;
    try std.testing.expectEqual(job, token.job_id);
    try std.testing.expectEqual(operation, token.operation_id);
    try std.testing.expectEqual(@as(u64, 1), token.generation);

    const staging_path = try allocator.dupe(
        u8,
        runtime.archiveStagingPath(token) orelse return error.MissingArchiveStaging,
    );
    defer allocator.free(staging_path);

    const staged_archive = try singleStagedFile(allocator, staging_path);
    defer allocator.free(staged_archive);
    var verify_cancel: archive.Cancel = .init(false);
    const verify_dir = try join(allocator, temp, "verify");
    defer allocator.free(verify_dir);
    try makeDirectory(verify_dir);

    try archive.extract(
        allocator,
        staged_archive,
        verify_dir,
        null,
        &verify_cancel,
    );

    const verified_file = try join(allocator, verify_dir, "payload.txt");
    defer allocator.free(verified_file);
    const verified_contents = try readFile(allocator, verified_file);
    defer allocator.free(verified_contents);

    try std.testing.expectEqualStrings(
        "archive creation worker payload",
        verified_contents,
    );

    // The worker has released its cancellation lease. Only the retained
    // staging directory remains owned by the executor.
    try std.testing.expectEqual(@as(usize, 0), runtime.context.archive_cancellations.count());
    try std.testing.expectEqual(@as(usize, 1), runtime.context.ledger.jobResourceCount(job));
    try std.testing.expect(runtime.archiveStagingPath(token) != null);
    try std.testing.expect(!runtime.isJobQuiescent(job));

    // The staging directory cannot be detached before publication closes.
    try std.testing.expect(runtime.detachArchiveStaging(job, operation) == null);
    try manager.closeArchivePublication(token);
    try std.testing.expectEqual(
        @as(?bool, true),
        manager.archivePublicationReady(token),
    );

    const detached = runtime.detachArchiveStaging(job, operation) orelse
        return error.MissingArchiveStaging;
    try ops.deleteRecursive(allocator, detached.path);
    allocator.free(detached.path);
    try runtime.context.ledger.release(
        detached.handle,
        .operation_executor,
    );

    try std.testing.expect(runtime.isJobQuiescent(job));
    try std.testing.expectEqual(@as(usize, 0), runtime.context.ledger.jobResourceCount(job));
    try std.testing.expect(manager.completeArchivePublication(token));
    try std.testing.expectEqual(
        io_manager.JobState.completed,
        manager.jobState(job).?,
    );
}

test "Manager Runtime extracts only selected archive members into staging" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    const source = try join(allocator, temp, "selected.zip");
    defer allocator.free(source);
    const destination = try join(allocator, temp, "destination");
    defer allocator.free(destination);
    defer {
        cleanup(source, false);
        cleanup(destination, true);
        cleanup(temp, true);
    }

    try writeArchiveFixture(source);
    try makeDirectory(destination);

    var manager = io_manager.Manager.init(allocator);
    defer manager.deinit();
    const job = try manager.createJob(null);
    const selected = [_][]const u8{ "nested/payload.txt", "other.txt" };
    const operation = try manager.addArchiveOperation(
        job,
        .archive_extract,
        .{
            .source_path = source,
            .staging_parent = destination,
            .member_paths = &selected,
        },
    );
    try manager.setDestinationDirectory(job, destination);
    try manager.queueJob(job);

    var runtime = try operation_executor.Runtime.init(allocator, &manager, 1, 2);
    defer runtime.deinit();
    try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
    try waitForOne(&runtime);
    try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());

    try std.testing.expectEqual(
        io_manager.OperationState.waiting,
        manager.operationState(job, operation).?,
    );
    const token = runtime.archiveStagingToken(job, operation) orelse
        return error.MissingArchiveStagingToken;
    const staging = runtime.archiveStagingPath(token) orelse
        return error.MissingArchiveStaging;
    const first_path = try join(allocator, staging, "nested/payload.txt");
    defer allocator.free(first_path);
    const second_path = try join(allocator, staging, "other.txt");
    defer allocator.free(second_path);
    const omitted_path = try join(allocator, staging, "unselected.txt");
    defer allocator.free(omitted_path);

    const first_contents = try readFile(allocator, first_path);
    defer allocator.free(first_contents);
    try std.testing.expectEqualStrings("payload", first_contents);
    const second_contents = try readFile(allocator, second_path);
    defer allocator.free(second_contents);
    try std.testing.expectEqualStrings("second", second_contents);
    const omitted_z = try allocZ(allocator, omitted_path);
    defer allocator.free(omitted_z);
    var omitted_stat: c.struct_stat = undefined;
    try std.testing.expect(c.lstat(omitted_z, &omitted_stat) != 0);
}

test "Manager Runtime transfers archive staging ownership after publication barrier" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    const source = try join(allocator, temp, "clipboard.zip");
    defer allocator.free(source);
    const destination = try join(allocator, temp, "destination");
    defer allocator.free(destination);
    defer {
        cleanup(source, false);
        cleanup(destination, true);
        cleanup(temp, true);
    }

    try writeArchiveFixture(source);
    try makeDirectory(destination);

    var manager = io_manager.Manager.init(allocator);
    defer manager.deinit();
    const job = try manager.createJob(null);
    const selected = [_][]const u8{"nested/payload.txt"};
    const operation = try manager.addArchiveOperation(
        job,
        .archive_extract,
        .{
            .source_path = source,
            .staging_parent = destination,
            .member_paths = &selected,
        },
    );
    try manager.setDestinationDirectory(job, destination);
    try manager.queueJob(job);

    var runtime = try operation_executor.Runtime.init(allocator, &manager, 1, 2);
    defer runtime.deinit();
    try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
    try waitForOne(&runtime);
    try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());

    const token = runtime.archiveStagingToken(job, operation) orelse
        return error.MissingArchiveStagingToken;
    try std.testing.expect(runtime.detachArchiveStaging(job, operation) == null);

    try manager.closeArchivePublication(token);
    try std.testing.expectEqual(@as(?bool, true), manager.archivePublicationReady(token));

    const lease = runtime.detachArchiveStaging(job, operation) orelse
        return error.MissingTransferredArchiveStaging;
    const staging_path = lease.path;
    defer allocator.free(staging_path);
    try std.testing.expect(runtime.archiveStagingPath(token) == null);

    const extracted = try join(allocator, staging_path, "nested/payload.txt");
    defer allocator.free(extracted);
    const contents = try readFile(allocator, extracted);
    defer allocator.free(contents);
    try std.testing.expectEqualStrings("payload", contents);

    // Whoever takes it out deletes it and releases its entry.
    try ops.deleteRecursive(allocator, staging_path);
    try runtime.context.ledger.release(lease.handle, .operation_executor);
    const staging_z = try allocZ(allocator, staging_path);
    defer allocator.free(staging_z);
    var staging_stat: c.struct_stat = undefined;
    try std.testing.expect(c.lstat(staging_z, &staging_stat) != 0);
    try std.testing.expect(manager.completeArchivePublication(token));
    try std.testing.expectEqual(io_manager.JobState.completed, manager.jobState(job).?);
}

test "Manager Runtime removes failed archive extraction staging" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    const source = try join(allocator, temp, "broken.zip");
    defer allocator.free(source);
    const destination = try join(allocator, temp, "destination");
    defer allocator.free(destination);
    defer {
        cleanup(source, false);
        cleanup(destination, true);
        cleanup(temp, true);
    }

    try writeFile(source, "not an archive");
    try makeDirectory(destination);

    var manager = io_manager.Manager.init(allocator);
    defer manager.deinit();
    const job = try manager.createJob(null);
    const operation = try manager.addArchiveOperation(
        job,
        .archive_extract,
        .{
            .source_path = source,
            .staging_parent = destination,
        },
    );
    try manager.setDestinationDirectory(job, destination);
    try manager.queueJob(job);

    var runtime = try operation_executor.Runtime.init(allocator, &manager, 1, 2);
    try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
    try waitForOne(&runtime);
    try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());

    try std.testing.expectEqual(
        io_manager.OperationState.failed,
        manager.operationState(job, operation).?,
    );
    // A failed result now transfers its private staging lease to the
    // coordinator. A standalone Runtime reclaims that lease on shutdown.
    runtime.deinit();
    try expectDirectoryEmpty(destination);
}

test "Manager Runtime cancels outstanding archive extraction and cleans staging" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    const source = try join(allocator, temp, "sample.zip");
    defer allocator.free(source);
    const destination = try join(allocator, temp, "destination");
    defer allocator.free(destination);
    defer {
        cleanup(source, false);
        cleanup(destination, true);
        cleanup(temp, true);
    }

    try writeArchiveFixture(source);
    try makeDirectory(destination);

    var manager = io_manager.Manager.init(allocator);
    defer manager.deinit();
    const job = try manager.createJob(null);
    const operation = try manager.addArchiveOperation(
        job,
        .archive_extract,
        .{
            .source_path = source,
            .staging_parent = destination,
        },
    );
    try manager.setDestinationDirectory(job, destination);
    try manager.queueJob(job);

    var runtime = try operation_executor.Runtime.init(allocator, &manager, 1, 2);
    try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());

    try runtime.cancelJob(job);
    try waitForOne(&runtime);
    try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());

    try std.testing.expectEqual(
        io_manager.OperationState.cancelled,
        manager.operationState(job, operation).?,
    );
    runtime.deinit();
    try expectDirectoryEmpty(destination);
}

test "Manager Runtime discards undrained archive results during shutdown" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    const source = try join(allocator, temp, "sample.zip");
    defer allocator.free(source);
    const destination = try join(allocator, temp, "destination");
    defer allocator.free(destination);
    defer {
        cleanup(source, false);
        cleanup(destination, true);
        cleanup(temp, true);
    }

    try writeArchiveFixture(source);
    try makeDirectory(destination);

    var manager = io_manager.Manager.init(allocator);
    defer manager.deinit();
    const job = try manager.createJob(null);
    _ = try manager.addArchiveOperation(
        job,
        .archive_extract,
        .{
            .source_path = source,
            .staging_parent = destination,
        },
    );
    try manager.setDestinationDirectory(job, destination);
    try manager.queueJob(job);

    var runtime = try operation_executor.Runtime.init(allocator, &manager, 1, 2);
    var runtime_alive = true;
    defer if (runtime_alive) runtime.deinit();

    try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
    try waitForOne(&runtime);

    // The worker has published its result, but the main thread has not
    // collected it. Pool shutdown must route it through the discard callback.
    runtime.deinit();
    runtime_alive = false;
    try expectDirectoryEmpty(destination);
}

test "stale archive completion transfers staging without coordinator filesystem I/O" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    const source = try join(allocator, temp, "sample.zip");
    defer allocator.free(source);
    const destination = try join(allocator, temp, "destination");
    defer allocator.free(destination);
    defer {
        cleanup(source, false);
        cleanup(destination, true);
        cleanup(temp, true);
    }

    try writeArchiveFixture(source);
    try makeDirectory(destination);

    var manager = io_manager.Manager.init(allocator);
    defer manager.deinit();
    const job = try manager.createJob(null);
    const operation = try manager.addArchiveOperation(
        job,
        .archive_extract,
        .{
            .source_path = source,
            .staging_parent = destination,
        },
    );
    try manager.setDestinationDirectory(job, destination);
    try manager.queueJob(job);

    var runtime = try operation_executor.Runtime.init(allocator, &manager, 1, 2);
    defer runtime.deinit();
    try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
    try waitForOne(&runtime);

    const token: io_manager.WorkToken = .{
        .job_id = job,
        .operation_id = operation,
        .generation = 1,
    };
    try runtime.cancelJob(job);
    try std.testing.expect(manager.completeWork(token, .cancelled));

    // A stale worker result is reconciled on the coordinator. It must only
    // transfer ownership; physical cleanup belongs to the staging worker.
    io_thread_guard.markCurrent(.coordinator);
    defer io_thread_guard.markCurrent(.none);
    try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());
    io_thread_guard.markCurrent(.none);

    const detached = runtime.detachArchiveStaging(job, operation) orelse
        return error.MissingStaleArchiveStaging;
    try ops.deleteRecursive(allocator, detached.path);
    allocator.free(detached.path);
    try runtime.context.ledger.release(
        detached.handle,
        .operation_executor,
    );
    try expectDirectoryEmpty(destination);
}

test "Manager Runtime copies a discovered folder incrementally" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);

    const source = try join(allocator, temp, "source");
    defer allocator.free(source);
    const source_nested = try join(allocator, source, "nested");
    defer allocator.free(source_nested);
    const source_deep = try join(allocator, source_nested, "deep");
    defer allocator.free(source_deep);
    const source_top_file = try join(allocator, source, "top.txt");
    defer allocator.free(source_top_file);
    const source_nested_file = try join(allocator, source_nested, "nested.txt");
    defer allocator.free(source_nested_file);
    const source_deep_file = try join(allocator, source_deep, "deep.txt");
    defer allocator.free(source_deep_file);
    const source_link = try join(allocator, source, "shortcut");
    defer allocator.free(source_link);

    const destination_base = try join(allocator, temp, "destination");
    defer allocator.free(destination_base);
    const destination_root = try join(allocator, destination_base, "source");
    defer allocator.free(destination_root);
    const destination_nested = try join(allocator, destination_root, "nested");
    defer allocator.free(destination_nested);
    const destination_deep = try join(allocator, destination_nested, "deep");
    defer allocator.free(destination_deep);
    const destination_top_file = try join(allocator, destination_root, "top.txt");
    defer allocator.free(destination_top_file);
    const destination_nested_file = try join(allocator, destination_nested, "nested.txt");
    defer allocator.free(destination_nested_file);
    const destination_deep_file = try join(allocator, destination_deep, "deep.txt");
    defer allocator.free(destination_deep_file);
    const destination_link = try join(allocator, destination_root, "shortcut");
    defer allocator.free(destination_link);

    defer {
        cleanup(destination_link, false);
        cleanup(destination_deep_file, false);
        cleanup(destination_nested_file, false);
        cleanup(destination_top_file, false);
        cleanup(destination_deep, true);
        cleanup(destination_nested, true);
        cleanup(destination_root, true);
        cleanup(destination_base, true);
        cleanup(source_link, false);
        cleanup(source_deep_file, false);
        cleanup(source_nested_file, false);
        cleanup(source_top_file, false);
        cleanup(source_deep, true);
        cleanup(source_nested, true);
        cleanup(source, true);
        cleanup(temp, true);
    }

    try makeDirectory(source);
    try makeDirectory(source_nested);
    try makeDirectory(source_deep);
    try makeDirectory(destination_base);
    try writeFile(source_top_file, "top-level payload");
    try writeFile(source_nested_file, "nested payload");
    try writeFile(source_deep_file, "deep payload");
    try makeSymlink("nested/deep/deep.txt", source_link);

    var manager = io_manager.Manager.init(allocator);
    defer manager.deinit();
    const job = try manager.createJob(null);
    const root = try manager.addTreeRoot(
        job,
        "source",
        .directory,
        .{ .mode = 0o755 },
        null,
    );
    try manager.setDestinationDirectory(job, destination_base);
    try manager.enableDiscoveredEntryOperations(job);
    _ = try manager.addEntryOperation(job, root, .create_directory);
    try manager.startDiscovery(job, source);
    try manager.queueJob(job);

    var discovery = try io_discovery_executor.Executor.init(
        allocator,
        1,
        1,
        1,
    );
    defer discovery.deinit();
    var runtime = try operation_executor.Runtime.init(allocator, &manager, 1, 1);
    defer runtime.deinit();

    var iterations: usize = 0;
    while (!manager.jobState(job).?.isTerminal()) : (iterations += 1) {
        if (iterations == 100) return error.FolderCopyDidNotComplete;

        const discovery_submitted = try discovery.dispatchReady(&manager);
        const operations_submitted = try runtime.dispatchReady();

        if (discovery_submitted > 0) {
            try waitForDiscovery(&discovery);
            _ = try discovery.drainCompletions(&manager);
        }

        if (operations_submitted > 0) {
            try waitForOne(&runtime);
            _ = try runtime.drainCompletions();
        }
    }

    try std.testing.expectEqual(io_manager.JobState.completed, manager.jobState(job).?);
    try std.testing.expectEqual(true, manager.discoveryComplete(job).?);

    const copied_top = try readFile(allocator, destination_top_file);
    defer allocator.free(copied_top);
    try std.testing.expectEqualStrings("top-level payload", copied_top);

    const copied_nested = try readFile(allocator, destination_nested_file);
    defer allocator.free(copied_nested);
    try std.testing.expectEqualStrings("nested payload", copied_nested);

    const copied_deep = try readFile(allocator, destination_deep_file);
    defer allocator.free(copied_deep);
    try std.testing.expectEqualStrings("deep payload", copied_deep);

    const copied_target = try readLink(allocator, destination_link);
    defer allocator.free(copied_target);
    try std.testing.expectEqualStrings("nested/deep/deep.txt", copied_target);
}

test "Manager Runtime registers directory destination collisions" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    defer cleanup(temp, true);

    const source = try join(allocator, temp, "source-dir");
    defer allocator.free(source);
    defer cleanup(source, true);
    const destination_base = try join(allocator, temp, "destination");
    defer allocator.free(destination_base);
    defer cleanup(destination_base, true);
    const destination = try join(allocator, destination_base, "source-dir");
    defer allocator.free(destination);
    defer cleanup(destination, true);

    try makeDirectory(source);
    try makeDirectory(destination_base);
    try makeDirectory(destination);

    var manager = io_manager.Manager.init(allocator);
    defer manager.deinit();
    const job = try manager.createJob(null);
    const root = try manager.addTreeRoot(
        job,
        "source-dir",
        .directory,
        .{ .mode = 0o755 },
        null,
    );
    try manager.setSourceRootPath(job, source);
    try manager.setDestinationDirectory(job, destination_base);
    const operation = try manager.addEntryOperation(job, root, .create_directory);
    try manager.queueJob(job);

    var runtime = try operation_executor.Runtime.init(allocator, &manager, 1, 4);
    defer runtime.deinit();

    try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
    try waitForOne(&runtime);
    try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());

    try std.testing.expectEqual(
        io_manager.OperationState.waiting,
        manager.operationState(job, operation).?,
    );
    const conflict = manager.nextConflict() orelse return error.MissingConflict;
    try std.testing.expectEqual(job, conflict.job_id);
    try std.testing.expectEqual(root, conflict.entry_id);
    try std.testing.expectEqual(io_tree.EntryKind.directory, conflict.source_kind);
    try std.testing.expectEqual(io_tree.EntryKind.directory, conflict.destination_kind);
    try std.testing.expectEqualStrings(source, conflict.source_path);
    try std.testing.expectEqualStrings(destination, conflict.destination_path);
}

test "Manager Runtime merges an existing directory before detaching its source" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    defer cleanup(temp, true);

    const source = try join(allocator, temp, "source-dir");
    defer allocator.free(source);
    defer cleanup(source, true);
    const source_file = try join(allocator, source, "new.txt");
    defer allocator.free(source_file);
    defer cleanup(source_file, false);
    const destination_base = try join(allocator, temp, "destination");
    defer allocator.free(destination_base);
    defer cleanup(destination_base, true);
    const destination = try join(allocator, destination_base, "source-dir");
    defer allocator.free(destination);
    defer cleanup(destination, true);
    const preserved_file = try join(allocator, destination, "keep.txt");
    defer allocator.free(preserved_file);
    defer cleanup(preserved_file, false);
    const copied_file = try join(allocator, destination, "new.txt");
    defer allocator.free(copied_file);
    defer cleanup(copied_file, false);

    try makeDirectory(source);
    try makeDirectory(destination_base);
    try makeDirectory(destination);
    try writeFile(source_file, "new source payload");
    try writeFile(preserved_file, "existing destination payload");

    var manager = io_manager.Manager.init(allocator);
    defer manager.deinit();
    const job = try manager.createJob(null);
    const root = try manager.addTreeRoot(
        job,
        "source-dir",
        .directory,
        try metadataForPath(source),
        null,
    );
    const child = try manager.addTreeEntry(
        job,
        root,
        "new.txt",
        .regular_file,
        try metadataForPath(source_file),
        null,
    );
    try manager.setRootSourcePath(job, root, source);
    try manager.setDestinationDirectory(job, destination_base);
    const root_create = try manager.addEntryOperation(job, root, .create_directory);
    const root_detach = try manager.addEntryOperation(job, root, .detach_source);
    const child_copy = try manager.addEntryOperation(job, child, .copy_file);
    const child_detach = try manager.addEntryOperation(job, child, .detach_source);
    try manager.addDependency(job, root_detach, child_detach);
    try manager.enableDiscoveredEntryMoves(job);
    try manager.startDiscovery(job, source);
    try manager.queueJob(job);

    const scan = manager.dispatchDiscovery() orelse return error.MissingRootScan;
    var batch: io_discovery.Batch = .{
        .allocator = allocator,
        .complete = true,
    };
    try std.testing.expect(try manager.completeDiscovery(scan, &batch));

    var runtime = try operation_executor.Runtime.init(allocator, &manager, 1, 4);
    defer runtime.deinit();

    try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
    try waitForOne(&runtime);
    try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());
    try std.testing.expectEqual(
        io_manager.OperationState.waiting,
        manager.operationState(job, root_create).?,
    );
    const conflict = manager.nextConflict() orelse return error.MissingConflict;
    try std.testing.expectEqual(io_tree.EntryKind.directory, conflict.source_kind);
    try std.testing.expectEqual(io_tree.EntryKind.directory, conflict.destination_kind);
    try manager.mergeConflict(conflict.id);

    var iterations: usize = 0;
    while (!manager.jobState(job).?.isTerminal()) : (iterations += 1) {
        if (iterations == 100) return error.DirectoryMergeDidNotComplete;
        try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
        try waitForOne(&runtime);
        try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());
        if (manager.operationState(job, child_copy).? != .completed)
            try std.testing.expect(manager.operationState(job, root_detach).? != .running);
    }

    try std.testing.expectEqual(io_manager.JobState.completed, manager.jobState(job).?);
    try std.testing.expectEqual(
        io_manager.OperationState.completed,
        manager.operationState(job, child_detach).?,
    );
    const permission_records = manager.directoryPermissionRecords(job).?;
    try std.testing.expectEqual(@as(usize, 1), permission_records.len);
    try std.testing.expectEqual(root, permission_records[0].entry_id);
    try std.testing.expectEqual(
        io_manager.DirectoryPermissionOrigin.merged,
        permission_records[0].origin,
    );
    const destination_z = try allocZ(allocator, destination);
    defer allocator.free(destination_z);
    var destination_stat: c.struct_stat = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.lstat(destination_z, &destination_stat));
    try std.testing.expectEqual(
        @as(u64, @intCast(destination_stat.st_dev)),
        permission_records[0].device_id,
    );
    try std.testing.expectEqual(
        @as(u64, @intCast(destination_stat.st_ino)),
        permission_records[0].inode_id,
    );
    try std.testing.expectEqual(
        io_manager.OperationState.completed,
        manager.operationState(job, root_detach).?,
    );
    const preserved = try readFile(allocator, preserved_file);
    defer allocator.free(preserved);
    try std.testing.expectEqualStrings("existing destination payload", preserved);
    const copied = try readFile(allocator, copied_file);
    defer allocator.free(copied);
    try std.testing.expectEqualStrings("new source payload", copied);

    const source_z = try allocZ(allocator, source);
    defer allocator.free(source_z);
    var source_stat: c.struct_stat = undefined;
    try std.testing.expect(c.lstat(source_z, &source_stat) != 0);
}

test "Manager Runtime registers symlink destination collisions" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    defer cleanup(temp, true);

    const source = try join(allocator, temp, "source-link");
    defer allocator.free(source);
    defer cleanup(source, false);
    const destination_base = try join(allocator, temp, "destination");
    defer allocator.free(destination_base);
    defer cleanup(destination_base, true);
    const destination = try join(allocator, destination_base, "source-link");
    defer allocator.free(destination);
    defer cleanup(destination, false);

    try makeDirectory(destination_base);
    try makeSymlink("../source-target", source);
    try makeSymlink("../existing-target", destination);

    var manager = io_manager.Manager.init(allocator);
    defer manager.deinit();
    const job = try manager.createJob(null);
    const root = try manager.addTreeRoot(
        job,
        "source-link",
        .symlink,
        .{},
        "../source-target",
    );
    try manager.setSourceRootPath(job, source);
    try manager.setDestinationDirectory(job, destination_base);
    const operation = try manager.addEntryOperation(job, root, .copy_symlink);
    try manager.queueJob(job);

    var runtime = try operation_executor.Runtime.init(allocator, &manager, 1, 4);
    defer runtime.deinit();

    try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
    try waitForOne(&runtime);
    try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());

    try std.testing.expectEqual(
        io_manager.OperationState.waiting,
        manager.operationState(job, operation).?,
    );
    const conflict = manager.nextConflict() orelse return error.MissingConflict;
    try std.testing.expectEqual(job, conflict.job_id);
    try std.testing.expectEqual(root, conflict.entry_id);
    try std.testing.expectEqual(io_tree.EntryKind.symlink, conflict.source_kind);
    try std.testing.expectEqual(io_tree.EntryKind.symlink, conflict.destination_kind);
    try std.testing.expectEqualStrings(source, conflict.source_path);
    try std.testing.expectEqualStrings(destination, conflict.destination_path);
}

test "Manager Runtime moves regular files and symlinks with native rename" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);

    const source_file = try join(allocator, temp, "payload.bin");
    defer allocator.free(source_file);
    const source_link = try join(allocator, temp, "shortcut");
    defer allocator.free(source_link);
    const destination_dir = try join(allocator, temp, "destination");
    defer allocator.free(destination_dir);
    const destination_file = try join(allocator, destination_dir, "payload.bin");
    defer allocator.free(destination_file);
    const destination_link = try join(allocator, destination_dir, "shortcut");
    defer allocator.free(destination_link);
    defer {
        cleanup(destination_link, false);
        cleanup(destination_file, false);
        cleanup(destination_dir, true);
        cleanup(source_link, false);
        cleanup(source_file, false);
        cleanup(temp, true);
    }

    try makeDirectory(destination_dir);
    try writeFile(source_file, "native rename payload");
    try makeSymlink("../literal-target", source_link);

    var manager = io_manager.Manager.init(allocator);
    defer manager.deinit();
    const job = try manager.createJob(null);
    const file_root = try manager.addTreeRoot(
        job,
        "payload.bin",
        .regular_file,
        try metadataForPath(source_file),
        null,
    );
    const link_root = try manager.addTreeRoot(
        job,
        "shortcut",
        .symlink,
        try metadataForPath(source_link),
        "../literal-target",
    );
    try manager.setRootSourcePath(job, file_root, source_file);
    try manager.setRootSourcePath(job, link_root, source_link);
    try manager.setDestinationDirectory(job, destination_dir);
    const file_operation = try manager.addEntryOperation(job, file_root, .move_entry);
    const link_operation = try manager.addEntryOperation(job, link_root, .move_entry);
    try manager.queueJob(job);

    var runtime = try operation_executor.Runtime.init(allocator, &manager, 1, 1);
    defer runtime.deinit();

    while (!manager.jobState(job).?.isTerminal()) {
        try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
        try waitForOne(&runtime);
        try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());
    }

    try std.testing.expectEqual(io_manager.JobState.completed, manager.jobState(job).?);
    try std.testing.expectEqual(
        io_manager.OperationState.completed,
        manager.operationState(job, file_operation).?,
    );
    try std.testing.expectEqual(
        io_manager.OperationState.completed,
        manager.operationState(job, link_operation).?,
    );

    const source_file_z = try allocZ(allocator, source_file);
    defer allocator.free(source_file_z);
    var source_stat: c.struct_stat = undefined;
    try std.testing.expect(c.lstat(source_file_z, &source_stat) != 0);

    const source_link_z = try allocZ(allocator, source_link);
    defer allocator.free(source_link_z);
    try std.testing.expect(c.lstat(source_link_z, &source_stat) != 0);

    const moved_contents = try readFile(allocator, destination_file);
    defer allocator.free(moved_contents);
    try std.testing.expectEqualStrings("native rename payload", moved_contents);

    const moved_target = try readLink(allocator, destination_link);
    defer allocator.free(moved_target);
    try std.testing.expectEqualStrings("../literal-target", moved_target);
}

test "Manager Runtime falls back to copy-and-detach after a real EXDEV rename" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    var source_buffer: [256]u8 = undefined;
    const source_dir = try makeTempDir(&source_buffer);
    defer cleanup(source_dir, true);

    if (platform_fs.stat("/dev/shm") == null) return error.SkipZigTest;
    var destination_buffer: [256]u8 = undefined;
    const destination_dir = try makeTempDirAt(&destination_buffer, "/dev/shm");
    defer cleanup(destination_dir, true);

    const source_dir_z = try allocZ(allocator, source_dir);
    defer allocator.free(source_dir_z);
    const destination_dir_z = try allocZ(allocator, destination_dir);
    defer allocator.free(destination_dir_z);

    const source_info = platform_fs.stat(source_dir_z.ptr) orelse
        return error.SourceDirectoryStatFailed;
    const destination_info = platform_fs.stat(destination_dir_z.ptr) orelse
        return error.DestinationDirectoryStatFailed;
    if (source_info.dev == destination_info.dev) return error.SkipZigTest;

    const source_file = try join(allocator, source_dir, "payload.bin");
    defer allocator.free(source_file);
    const source_link = try join(allocator, source_dir, "shortcut");
    defer allocator.free(source_link);
    const destination_file = try join(allocator, destination_dir, "payload.bin");
    defer allocator.free(destination_file);
    const destination_link = try join(allocator, destination_dir, "shortcut");
    defer allocator.free(destination_link);
    defer {
        cleanup(destination_link, false);
        cleanup(destination_file, false);
        cleanup(source_link, false);
        cleanup(source_file, false);
    }

    try writeFile(source_file, "real EXDEV fallback payload");
    try makeSymlink("../literal-target", source_link);

    var manager = io_manager.Manager.init(allocator);
    defer manager.deinit();
    const job = try manager.createJob(null);
    const file_root = try manager.addTreeRoot(
        job,
        "payload.bin",
        .regular_file,
        try metadataForPath(source_file),
        null,
    );
    const link_root = try manager.addTreeRoot(
        job,
        "shortcut",
        .symlink,
        try metadataForPath(source_link),
        "../literal-target",
    );
    try manager.setRootSourcePath(job, file_root, source_file);
    try manager.setRootSourcePath(job, link_root, source_link);
    try manager.setDestinationDirectory(job, destination_dir);
    const file_operation = try manager.addEntryOperation(job, file_root, .move_entry);
    const link_operation = try manager.addEntryOperation(job, link_root, .move_entry);
    try manager.queueJob(job);

    var runtime = try operation_executor.Runtime.init(allocator, &manager, 1, 1);
    defer runtime.deinit();

    while (!manager.jobState(job).?.isTerminal()) {
        try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
        try waitForOne(&runtime);
        try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());
    }

    try std.testing.expectEqual(io_manager.JobState.completed, manager.jobState(job).?);
    try std.testing.expectEqual(
        io_manager.OperationState.completed,
        manager.operationState(job, file_operation).?,
    );
    try std.testing.expectEqual(
        io_manager.OperationState.completed,
        manager.operationState(job, link_operation).?,
    );

    const source_file_z = try allocZ(allocator, source_file);
    defer allocator.free(source_file_z);
    const source_link_z = try allocZ(allocator, source_link);
    defer allocator.free(source_link_z);
    var source_stat: c.struct_stat = undefined;
    try std.testing.expect(c.lstat(source_file_z, &source_stat) != 0);
    try std.testing.expect(c.lstat(source_link_z, &source_stat) != 0);

    const copied_contents = try readFile(allocator, destination_file);
    defer allocator.free(copied_contents);
    try std.testing.expectEqualStrings("real EXDEV fallback payload", copied_contents);

    const copied_target = try readLink(allocator, destination_link);
    defer allocator.free(copied_target);
    try std.testing.expectEqualStrings("../literal-target", copied_target);
}

test "Manager Runtime waits on move destination collisions without changing either entry" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);

    const source = try join(allocator, temp, "source.bin");
    defer allocator.free(source);
    const destination_dir = try join(allocator, temp, "destination");
    defer allocator.free(destination_dir);
    const destination = try join(allocator, destination_dir, "source.bin");
    defer allocator.free(destination);
    defer {
        cleanup(destination, false);
        cleanup(destination_dir, true);
        cleanup(source, false);
        cleanup(temp, true);
    }

    try makeDirectory(destination_dir);
    try writeFile(source, "source contents");
    try writeFile(destination, "existing contents");

    var manager = io_manager.Manager.init(allocator);
    defer manager.deinit();
    const job = try manager.createJob(null);
    const root = try manager.addTreeRoot(
        job,
        "source.bin",
        .regular_file,
        .{},
        null,
    );
    try manager.setSourceRootPath(job, source);
    try manager.setDestinationDirectory(job, destination_dir);
    const operation = try manager.addEntryOperation(job, root, .move_entry);
    try manager.queueJob(job);

    var runtime = try operation_executor.Runtime.init(allocator, &manager, 1, 2);
    defer runtime.deinit();

    try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
    try waitForOne(&runtime);
    try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());

    try std.testing.expectEqual(
        io_manager.OperationState.waiting,
        manager.operationState(job, operation).?,
    );
    const conflict = manager.nextConflict() orelse return error.MissingConflict;
    try std.testing.expectEqual(job, conflict.job_id);
    try std.testing.expectEqual(root, conflict.entry_id);
    try std.testing.expectEqual(io_tree.EntryKind.regular_file, conflict.source_kind);
    try std.testing.expectEqual(io_tree.EntryKind.regular_file, conflict.destination_kind);
    try std.testing.expectEqualStrings(source, conflict.source_path);
    try std.testing.expectEqualStrings(destination, conflict.destination_path);

    const source_contents = try readFile(allocator, source);
    defer allocator.free(source_contents);
    try std.testing.expectEqualStrings("source contents", source_contents);

    const destination_contents = try readFile(allocator, destination);
    defer allocator.free(destination_contents);
    try std.testing.expectEqualStrings("existing contents", destination_contents);
}

test "Manager Runtime renames an atomic directory collision" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    defer cleanup(temp, true);

    const source = try join(allocator, temp, "source-dir");
    defer allocator.free(source);
    defer cleanup(source, true);
    const source_file = try join(allocator, source, "payload.txt");
    defer allocator.free(source_file);
    defer cleanup(source_file, false);

    const destination_base = try join(allocator, temp, "destination");
    defer allocator.free(destination_base);
    defer cleanup(destination_base, true);
    const destination = try join(allocator, destination_base, "source-dir");
    defer allocator.free(destination);
    defer cleanup(destination, true);
    const renamed = try join(allocator, destination_base, "source-dir (1)");
    defer allocator.free(renamed);
    defer cleanup(renamed, true);
    const renamed_file = try join(allocator, renamed, "payload.txt");
    defer allocator.free(renamed_file);
    defer cleanup(renamed_file, false);

    try makeDirectory(source);
    try makeDirectory(destination_base);
    try makeDirectory(destination);
    try writeFile(source_file, "source directory payload");

    var manager = io_manager.Manager.init(allocator);
    defer manager.deinit();
    const job = try manager.createJob(null);
    const root = try manager.addTreeRoot(
        job,
        "source-dir",
        .directory,
        try metadataForPath(source),
        null,
    );
    try manager.setSourceRootPath(job, source);
    try manager.setDestinationDirectory(job, destination_base);
    const destination_metadata = try metadataForPath(destination_base);
    try manager.setDestinationDeviceId(job, destination_metadata.device_id.?);
    const operation = try manager.addEntryOperation(job, root, .move_entry);
    try manager.queueJob(job);

    var runtime = try operation_executor.Runtime.init(allocator, &manager, 1, 2);
    defer runtime.deinit();

    try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
    try waitForOne(&runtime);
    try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());

    const conflict = manager.nextConflict() orelse return error.MissingConflict;
    try std.testing.expectEqual(io_tree.EntryKind.directory, conflict.source_kind);
    try std.testing.expectEqual(io_tree.EntryKind.directory, conflict.destination_kind);

    try manager.renameConflict(conflict.id, renamed);
    try std.testing.expect(manager.nextConflict() == null);

    try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
    try waitForOne(&runtime);
    try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());

    try std.testing.expectEqual(
        io_manager.OperationState.completed,
        manager.operationState(job, operation).?,
    );
    try std.testing.expectEqual(io_manager.JobState.completed, manager.jobState(job).?);

    const contents = try readFile(allocator, renamed_file);
    defer allocator.free(contents);
    try std.testing.expectEqualStrings("source directory payload", contents);

    const source_z = try allocZ(allocator, source);
    defer allocator.free(source_z);
    var source_stat: c.struct_stat = undefined;
    try std.testing.expect(c.lstat(source_z, &source_stat) != 0);

    // The original conflicting destination must remain untouched.
    const original = try metadataForPath(destination);
    try std.testing.expectEqual(
        @as(u32, 0o040000),
        original.mode & 0o170000,
    );
}

test "Manager Runtime skips an atomic directory collision without detaching source" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    defer cleanup(temp, true);

    const source = try join(allocator, temp, "source-dir");
    defer allocator.free(source);
    defer cleanup(source, true);
    const source_file = try join(allocator, source, "payload.txt");
    defer allocator.free(source_file);
    defer cleanup(source_file, false);

    const destination_base = try join(allocator, temp, "destination");
    defer allocator.free(destination_base);
    defer cleanup(destination_base, true);
    const destination = try join(allocator, destination_base, "source-dir");
    defer allocator.free(destination);
    defer cleanup(destination, true);

    try makeDirectory(source);
    try makeDirectory(destination_base);
    try makeDirectory(destination);
    try writeFile(source_file, "source must remain");

    var manager = io_manager.Manager.init(allocator);
    defer manager.deinit();
    const job = try manager.createJob(null);
    const root = try manager.addTreeRoot(
        job,
        "source-dir",
        .directory,
        try metadataForPath(source),
        null,
    );
    try manager.setSourceRootPath(job, source);
    try manager.setDestinationDirectory(job, destination_base);
    const destination_metadata = try metadataForPath(destination_base);
    try manager.setDestinationDeviceId(job, destination_metadata.device_id.?);
    const operation = try manager.addEntryOperation(job, root, .move_entry);
    try manager.queueJob(job);

    var runtime = try operation_executor.Runtime.init(allocator, &manager, 1, 2);
    defer runtime.deinit();

    try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
    try waitForOne(&runtime);
    try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());

    const conflict = manager.nextConflict() orelse return error.MissingConflict;
    try manager.skipConflict(conflict.id);

    try std.testing.expect(manager.nextConflict() == null);
    try std.testing.expectEqual(
        io_manager.OperationState.skipped,
        manager.operationState(job, operation).?,
    );
    try std.testing.expectEqual(io_manager.JobState.completed, manager.jobState(job).?);

    // Skip must not remove or modify either directory.
    const contents = try readFile(allocator, source_file);
    defer allocator.free(contents);
    try std.testing.expectEqualStrings("source must remain", contents);

    const source_metadata = try metadataForPath(source);
    const destination_metadata_after = try metadataForPath(destination);
    try std.testing.expectEqual(
        @as(u32, 0o040000),
        source_metadata.mode & 0o170000,
    );
    try std.testing.expectEqual(
        @as(u32, 0o040000),
        destination_metadata_after.mode & 0o170000,
    );
}

test "Manager Runtime merges an atomic directory collision after approval" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    defer cleanup(temp, true);

    const source = try join(allocator, temp, "source-dir");
    defer allocator.free(source);
    defer cleanup(source, true);
    const source_file = try join(allocator, source, "new.txt");
    defer allocator.free(source_file);
    defer cleanup(source_file, false);

    const destination_base = try join(allocator, temp, "destination");
    defer allocator.free(destination_base);
    defer cleanup(destination_base, true);
    const destination = try join(allocator, destination_base, "source-dir");
    defer allocator.free(destination);
    defer cleanup(destination, true);
    const preserved_file = try join(allocator, destination, "keep.txt");
    defer allocator.free(preserved_file);
    defer cleanup(preserved_file, false);
    const moved_file = try join(allocator, destination, "new.txt");
    defer allocator.free(moved_file);
    defer cleanup(moved_file, false);

    try makeDirectory(source);
    try makeDirectory(destination_base);
    try makeDirectory(destination);
    try writeFile(source_file, "new source payload");
    try writeFile(preserved_file, "preserve this file");

    var manager = io_manager.Manager.init(allocator);
    defer manager.deinit();
    const job = try manager.createJob(null);
    const root = try manager.addTreeRoot(
        job,
        "source-dir",
        .directory,
        try metadataForPath(source),
        null,
    );
    try manager.setSourceRootPath(job, source);
    try manager.setDestinationDirectory(job, destination_base);
    const destination_metadata = try metadataForPath(destination_base);
    try manager.setDestinationDeviceId(job, destination_metadata.device_id.?);
    const operation = try manager.addEntryOperation(job, root, .move_entry);
    try manager.queueJob(job);

    var discovery = try io_discovery_executor.Executor.init(
        allocator,
        1,
        2,
        1,
    );
    defer discovery.deinit();
    var runtime = try operation_executor.Runtime.init(allocator, &manager, 1, 2);
    defer runtime.deinit();

    // A name collision must leave both directories alone.
    try std.testing.expect(manager.dispatchDiscovery() == null);
    try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
    try waitForOne(&runtime);
    try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());
    try std.testing.expectEqual(
        io_manager.OperationState.waiting,
        manager.operationState(job, operation).?,
    );
    try std.testing.expect(manager.dispatchDiscovery() == null);

    const conflict = manager.nextConflict() orelse return error.MissingConflict;
    try std.testing.expectEqual(io_tree.EntryKind.directory, conflict.source_kind);
    try std.testing.expectEqual(io_tree.EntryKind.directory, conflict.destination_kind);
    try std.testing.expectEqualStrings(source, conflict.source_path);
    try std.testing.expectEqualStrings(destination, conflict.destination_path);

    const original = try readFile(allocator, source_file);
    defer allocator.free(original);
    try std.testing.expectEqualStrings("new source payload", original);

    // Merge is the explicit authorization to begin recursive discovery.
    try manager.mergeConflict(conflict.id);
    try std.testing.expect(manager.nextConflict() == null);
    try std.testing.expectEqual(
        io_manager.OperationState.pending,
        manager.operationState(job, operation).?,
    );

    var iterations: usize = 0;
    while (!manager.jobState(job).?.isTerminal()) : (iterations += 1) {
        if (iterations == 150) return error.AtomicDirectoryMergeDidNotComplete;

        const scans = try discovery.dispatchReady(&manager);
        const operations = try runtime.dispatchReady();

        if (scans > 0) {
            try waitForDiscovery(&discovery);
            _ = try discovery.drainCompletions(&manager);
        }
        if (operations > 0) {
            try waitForOne(&runtime);
            _ = try runtime.drainCompletions();
        }
        if (scans == 0 and operations == 0 and
            manager.jobState(job).? == .waiting)
        {
            return error.UnexpectedDirectoryMergeConflict;
        }
    }

    try std.testing.expectEqual(io_manager.JobState.completed, manager.jobState(job).?);
    try std.testing.expectEqual(true, manager.discoveryComplete(job).?);
    try std.testing.expectEqual(
        io_manager.OperationState.completed,
        manager.operationState(job, operation).?,
    );

    const preserved = try readFile(allocator, preserved_file);
    defer allocator.free(preserved);
    try std.testing.expectEqualStrings("preserve this file", preserved);

    const moved = try readFile(allocator, moved_file);
    defer allocator.free(moved);
    try std.testing.expectEqualStrings("new source payload", moved);

    const source_z = try allocZ(allocator, source);
    defer allocator.free(source_z);
    var source_stat: c.struct_stat = undefined;
    try std.testing.expect(c.lstat(source_z, &source_stat) != 0);

    const permissions = manager.directoryPermissionRecords(job).?;
    try std.testing.expectEqual(@as(usize, 1), permissions.len);
    try std.testing.expectEqual(
        io_manager.DirectoryPermissionOrigin.merged,
        permissions[0].origin,
    );
}

test "Manager Runtime atomically moves a directory without discovery" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    defer cleanup(temp, true);

    const source = try join(allocator, temp, "directory");
    defer allocator.free(source);
    defer cleanup(source, true);
    const source_child = try join(allocator, source, "payload.txt");
    defer allocator.free(source_child);
    defer cleanup(source_child, false);
    const destination_dir = try join(allocator, temp, "destination");
    defer allocator.free(destination_dir);
    defer cleanup(destination_dir, true);
    const moved = try join(allocator, destination_dir, "directory");
    defer allocator.free(moved);
    defer cleanup(moved, true);
    const moved_child = try join(allocator, moved, "payload.txt");
    defer allocator.free(moved_child);
    defer cleanup(moved_child, false);

    try makeDirectory(source);
    try makeDirectory(destination_dir);
    try writeFile(source_child, "atomic directory payload");

    const before = try metadataForPath(source);

    var manager = io_manager.Manager.init(allocator);
    defer manager.deinit();
    const job = try manager.createJob(null);
    const root = try manager.addTreeRoot(
        job,
        "directory",
        .directory,
        before,
        null,
    );
    try manager.setSourceRootPath(job, source);
    try manager.setDestinationDirectory(job, destination_dir);
    const operation = try manager.addEntryOperation(job, root, .move_entry);
    try manager.queueJob(job);

    var runtime = try operation_executor.Runtime.init(allocator, &manager, 1, 2);
    defer runtime.deinit();

    try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
    try waitForOne(&runtime);
    try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());

    try std.testing.expectEqual(io_manager.JobState.completed, manager.jobState(job).?);
    try std.testing.expectEqual(
        io_manager.OperationState.completed,
        manager.operationState(job, operation).?,
    );
    try std.testing.expect(manager.dispatchDiscovery() == null);
    try std.testing.expect(manager.discoveryComplete(job) == null);

    const after = try metadataForPath(moved);
    try std.testing.expectEqual(before.device_id, after.device_id);
    try std.testing.expectEqual(before.inode_id, after.inode_id);

    const source_z = try allocZ(allocator, source);
    defer allocator.free(source_z);
    var source_stat: c.struct_stat = undefined;
    try std.testing.expect(c.lstat(source_z, &source_stat) != 0);

    const contents = try readFile(allocator, moved_child);
    defer allocator.free(contents);
    try std.testing.expectEqualStrings("atomic directory payload", contents);
}

test "Manager Runtime falls back after a real cross-device directory rename" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    var source_buffer: [256]u8 = undefined;
    const source_base = try makeTempDir(&source_buffer);
    defer cleanup(source_base, true);

    if (platform_fs.stat("/dev/shm") == null) return error.SkipZigTest;
    var destination_buffer: [256]u8 = undefined;
    const destination_base = try makeTempDirAt(&destination_buffer, "/dev/shm");
    defer cleanup(destination_base, true);

    const source_base_z = try allocZ(allocator, source_base);
    defer allocator.free(source_base_z);
    const destination_base_z = try allocZ(allocator, destination_base);
    defer allocator.free(destination_base_z);
    const source_device = platform_fs.stat(source_base_z.ptr) orelse
        return error.SourceDirectoryStatFailed;
    const destination_device = platform_fs.stat(destination_base_z.ptr) orelse
        return error.DestinationDirectoryStatFailed;
    if (source_device.dev == destination_device.dev) return error.SkipZigTest;

    const source = try join(allocator, source_base, "package");
    defer allocator.free(source);
    const nested = try join(allocator, source, "nested");
    defer allocator.free(nested);
    const source_file = try join(allocator, nested, "payload.txt");
    defer allocator.free(source_file);
    const source_link = try join(allocator, source, "shortcut");
    defer allocator.free(source_link);

    const destination = try join(allocator, destination_base, "package");
    defer allocator.free(destination);
    const destination_nested = try join(allocator, destination, "nested");
    defer allocator.free(destination_nested);
    const destination_file = try join(allocator, destination_nested, "payload.txt");
    defer allocator.free(destination_file);
    const destination_link = try join(allocator, destination, "shortcut");
    defer allocator.free(destination_link);

    defer {
        cleanup(destination_link, false);
        cleanup(destination_file, false);
        cleanup(destination_nested, true);
        cleanup(destination, true);
        cleanup(source_link, false);
        cleanup(source_file, false);
        cleanup(nested, true);
        cleanup(source, true);
    }

    try makeDirectory(source);
    try makeDirectory(nested);
    try writeFile(source_file, "cross-device directory payload");
    try makeSymlink("nested/payload.txt", source_link);

    var manager = io_manager.Manager.init(allocator);
    defer manager.deinit();
    const job = try manager.createJob(null);
    const root = try manager.addTreeRoot(
        job,
        "package",
        .directory,
        try metadataForPath(source),
        null,
    );
    try manager.setSourceRootPath(job, source);
    try manager.setDestinationDirectory(job, destination_base);
    try manager.setDestinationDeviceId(job, destination_device.dev);
    const operation = try manager.addEntryOperation(job, root, .move_entry);
    try manager.queueJob(job);

    var discovery = try io_discovery_executor.Executor.init(
        allocator,
        1,
        2,
        1,
    );
    defer discovery.deinit();
    var runtime = try operation_executor.Runtime.init(allocator, &manager, 1, 2);
    defer runtime.deinit();

    // The first worker unit must encounter EXDEV, not scan the directory.
    try std.testing.expect(manager.dispatchDiscovery() == null);
    try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
    try waitForOne(&runtime);
    try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());

    try std.testing.expectEqual(
        io_manager.OperationState.pending,
        manager.operationState(job, operation).?,
    );
    try std.testing.expectEqual(false, manager.discoveryComplete(job).?);

    // A pass that dispatches nothing waits (up to 20 ms) for work still
    // running, so the pass budget no longer depends on how fast the build loops.
    var iterations: usize = 0;
    while (!manager.jobState(job).?.isTerminal()) : (iterations += 1) {
        if (iterations == 1500) return error.DirectoryMoveFallbackDidNotComplete;

        const scans = try discovery.dispatchReady(&manager);
        const operations = try runtime.dispatchReady();

        if (scans > 0) {
            try waitForDiscovery(&discovery);
            _ = try discovery.drainCompletions(&manager);
        }
        if (operations > 0) {
            try waitForOne(&runtime);
            _ = try runtime.drainCompletions();
        }
        if (scans == 0 and operations == 0) {
            if (manager.jobState(job) == .waiting) return error.UnexpectedDirectoryMoveConflict;
            if (manager.jobState(job).?.isTerminal()) break;
            // Work dispatched earlier may still be running: wait for it.
            try waitForEither(&runtime, &discovery, 20);
            _ = try discovery.drainCompletions(&manager);
            _ = try runtime.drainCompletions();
        }
    }

    try std.testing.expectEqual(io_manager.JobState.completed, manager.jobState(job).?);
    try std.testing.expectEqual(true, manager.discoveryComplete(job).?);
    try std.testing.expectEqual(
        io_manager.OperationState.completed,
        manager.operationState(job, operation).?,
    );

    const source_z = try allocZ(allocator, source);
    defer allocator.free(source_z);
    var source_stat: c.struct_stat = undefined;
    try std.testing.expect(c.lstat(source_z, &source_stat) != 0);

    const contents = try readFile(allocator, destination_file);
    defer allocator.free(contents);
    try std.testing.expectEqualStrings("cross-device directory payload", contents);
    const target = try readLink(allocator, destination_link);
    defer allocator.free(target);
    try std.testing.expectEqualStrings("nested/payload.txt", target);
}

test "Manager completes atomic directory moves without discovery" {
    var manager = io_manager.Manager.init(std.testing.allocator);
    defer manager.deinit();
    const job = try manager.createJob(null);
    const root = try manager.addTreeRoot(
        job,
        "directory",
        .directory,
        .{},
        null,
    );
    try manager.setSourceRootPath(job, "/source/directory");
    try manager.setDestinationDirectory(job, "/destination");
    const operation = try manager.addEntryOperation(job, root, .move_entry);
    try manager.queueJob(job);

    try std.testing.expect(manager.dispatchDiscovery() == null);
    const token = manager.dispatchNext() orelse return error.MissingOperation;
    try std.testing.expectEqual(operation, token.operation_id);
    try std.testing.expect(manager.completeWork(token, .completed));
    try std.testing.expectEqual(io_manager.JobState.completed, manager.jobState(job).?);
    try std.testing.expect(manager.dispatchDiscovery() == null);
    try std.testing.expect(manager.discoveryComplete(job) == null);
}

test "Manager transitions a waiting directory move into recursive discovery" {
    var manager = io_manager.Manager.init(std.testing.allocator);
    defer manager.deinit();
    const job = try manager.createJob(null);
    const root = try manager.addTreeRoot(job, "directory", .directory, .{}, null);
    try manager.setSourceRootPath(job, "/source/directory");
    try manager.setDestinationDirectory(job, "/destination");
    const operation = try manager.addEntryOperation(job, root, .move_entry);
    try manager.queueJob(job);

    try std.testing.expect(manager.dispatchDiscovery() == null);
    const token = manager.dispatchNext() orelse return error.MissingOperation;
    try std.testing.expectEqual(operation, token.operation_id);
    try std.testing.expect(manager.completeWork(token, .waiting));

    const detach = try manager.fallbackDirectoryMove(token);
    try std.testing.expectEqual(io_manager.OperationState.pending, manager.operationState(job, operation).?);
    try std.testing.expectEqual(io_manager.OperationState.pending, manager.operationState(job, detach).?);
    try std.testing.expectEqual(false, manager.discoveryComplete(job).?);

    const create_token = manager.dispatchNext() orelse return error.MissingOperation;
    try std.testing.expectEqual(operation, create_token.operation_id);
    const details = manager.operationDetails(create_token) orelse return error.MissingOperation;
    try std.testing.expectEqual(io_manager.OperationKind.create_directory, details.kind);
    try std.testing.expect(manager.completeWork(create_token, .completed));

    // Source detachment must remain blocked until discovery completes.
    try std.testing.expect(manager.dispatchNext() == null);
    const discovery = manager.dispatchDiscovery() orelse return error.MissingDiscovery;
    try std.testing.expectEqual(root, discovery.entry_id);
    try std.testing.expect(manager.dispatchNext() == null);
}

test "Manager discovers only the directory root requiring move fallback" {
    var manager = io_manager.Manager.init(std.testing.allocator);
    defer manager.deinit();
    const job = try manager.createJob(null);
    const first = try manager.addTreeRoot(job, "first", .directory, .{}, null);
    const second = try manager.addTreeRoot(job, "second", .directory, .{}, null);
    try manager.setRootSourcePath(job, first, "/source/first");
    try manager.setRootSourcePath(job, second, "/source/second");
    try manager.setDestinationDirectory(job, "/destination");
    const first_operation = try manager.addEntryOperation(job, first, .move_entry);
    const second_operation = try manager.addEntryOperation(job, second, .move_entry);
    try manager.queueJob(job);

    const first_token = manager.dispatchNext() orelse return error.MissingOperation;
    try std.testing.expectEqual(first_operation, first_token.operation_id);
    try std.testing.expect(manager.completeWork(first_token, .completed));

    const second_token = manager.dispatchNext() orelse return error.MissingOperation;
    try std.testing.expectEqual(second_operation, second_token.operation_id);
    try std.testing.expect(manager.completeWork(second_token, .waiting));
    _ = try manager.fallbackDirectoryMove(second_token);

    const discovery = manager.dispatchDiscovery() orelse return error.MissingDiscovery;
    try std.testing.expectEqual(second, discovery.entry_id);
    try std.testing.expectEqual(io_manager.OperationState.completed, manager.operationState(job, first_operation).?);
    try std.testing.expect(manager.dispatchDiscovery() == null);
}

test "Manager supports sequential directory fallbacks within one job" {
    var manager = io_manager.Manager.init(std.testing.allocator);
    defer manager.deinit();

    const job = try manager.createJob(null);
    const first = try manager.addTreeRoot(job, "first", .directory, .{}, null);
    const second = try manager.addTreeRoot(job, "second", .directory, .{}, null);
    try manager.setRootSourcePath(job, first, "/source/first");
    try manager.setRootSourcePath(job, second, "/source/second");
    try manager.setDestinationDirectory(job, "/destination");

    const first_move = try manager.addEntryOperation(job, first, .move_entry);
    const second_move = try manager.addEntryOperation(job, second, .move_entry);
    try manager.queueJob(job);

    const first_token = manager.dispatchNext() orelse return error.MissingOperation;
    try std.testing.expectEqual(first_move, first_token.operation_id);
    try std.testing.expect(manager.completeWork(first_token, .waiting));

    const second_token = manager.dispatchNext() orelse return error.MissingOperation;
    try std.testing.expectEqual(second_move, second_token.operation_id);
    try std.testing.expect(manager.completeWork(second_token, .waiting));

    const first_detach = try manager.fallbackDirectoryMove(first_token);
    const second_detach = try manager.fallbackDirectoryMove(second_token);

    try std.testing.expectEqual(
        io_manager.OperationState.pending,
        manager.operationState(job, first_detach).?,
    );
    try std.testing.expectEqual(
        io_manager.OperationState.pending,
        manager.operationState(job, second_detach).?,
    );

    const first_scan = manager.dispatchDiscovery() orelse return error.MissingDiscovery;
    try std.testing.expectEqual(first, first_scan.entry_id);
    try std.testing.expect(manager.dispatchDiscovery() == null);

    var batch: io_discovery.Batch = .{
        .allocator = std.testing.allocator,
        .complete = true,
    };
    try std.testing.expect(try manager.completeDiscovery(first_scan, &batch));

    const second_scan = manager.dispatchDiscovery() orelse return error.MissingDiscovery;
    try std.testing.expectEqual(second, second_scan.entry_id);
    var second_batch: io_discovery.Batch = .{
        .allocator = std.testing.allocator,
        .complete = true,
    };
    try std.testing.expect(try manager.completeDiscovery(second_scan, &second_batch));
    try std.testing.expectEqual(true, manager.discoveryComplete(job).?);
}

test "Manager does not turn rename-only directory moves into recursive moves" {
    var manager = io_manager.Manager.init(std.testing.allocator);
    defer manager.deinit();

    const job = try manager.createJob(null);
    try manager.setRenameOnly(job);
    const root = try manager.addTreeRoot(job, "directory", .directory, .{}, null);
    try manager.setSourceRootPath(job, "/source/directory");
    try manager.setDestinationDirectory(job, "/destination");
    const operation = try manager.addEntryOperation(job, root, .move_entry);
    try manager.queueJob(job);

    const token = manager.dispatchNext() orelse return error.MissingOperation;
    try std.testing.expectEqual(operation, token.operation_id);
    try std.testing.expect(manager.completeWork(token, .waiting));
    try std.testing.expectError(
        error.InvalidOperationKind,
        manager.fallbackDirectoryMove(token),
    );
    try std.testing.expectEqual(
        io_manager.OperationState.waiting,
        manager.operationState(job, operation).?,
    );
    try std.testing.expect(manager.dispatchDiscovery() == null);
}

test "Manager Runtime rebuilds prepared input after a renamed collision" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    defer cleanup(temp, true);

    const source = try join(allocator, temp, "source.bin");
    defer allocator.free(source);
    defer cleanup(source, false);
    const destination_dir = try join(allocator, temp, "destination");
    defer allocator.free(destination_dir);
    defer cleanup(destination_dir, true);
    const destination = try join(allocator, destination_dir, "source.bin");
    defer allocator.free(destination);
    defer cleanup(destination, false);
    const renamed_destination = try join(allocator, destination_dir, "source-renamed.bin");
    defer allocator.free(renamed_destination);
    defer cleanup(renamed_destination, false);

    try makeDirectory(destination_dir);
    try writeFile(source, "new source contents");
    try writeFile(destination, "pre-existing destination");

    var manager = io_manager.Manager.init(allocator);
    defer manager.deinit();
    const job = try manager.createJob(null);
    const root = try manager.addTreeRoot(
        job,
        "source.bin",
        .regular_file,
        .{},
        null,
    );
    try manager.setSourceRootPath(job, source);
    try manager.setDestinationDirectory(job, destination_dir);
    const operation = try manager.addEntryOperation(job, root, .copy_file);
    try manager.queueJob(job);

    var runtime = try operation_executor.Runtime.init(allocator, &manager, 1, 4);
    defer runtime.deinit();

    // A taken name is seen before anything is copied: the first unit waits.
    try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
    try waitForOne(&runtime);
    try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());
    try std.testing.expectEqual(
        io_manager.OperationState.waiting,
        manager.operationState(job, operation).?,
    );

    const conflict = manager.nextConflict() orelse return error.MissingConflict;
    try manager.renameConflict(conflict.id, renamed_destination);

    try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
    try waitForOne(&runtime);
    try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());
    // Renaming resolves the conflict; copying then requires its flush unit.
    try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
    try waitForOne(&runtime);
    try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());

    try std.testing.expectEqual(
        io_manager.OperationState.completed,
        manager.operationState(job, operation).?,
    );

    const original_contents = try readFile(allocator, destination);
    defer allocator.free(original_contents);
    try std.testing.expectEqualStrings("pre-existing destination", original_contents);

    const renamed_contents = try readFile(allocator, renamed_destination);
    defer allocator.free(renamed_contents);
    try std.testing.expectEqualStrings("new source contents", renamed_contents);
}

test "Manager Runtime removes an emptied source directory" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);

    const source = try join(allocator, temp, "source");
    defer allocator.free(source);
    const destination_base = try join(allocator, temp, "destination");
    defer allocator.free(destination_base);
    const destination = try join(allocator, destination_base, "source");
    defer allocator.free(destination);
    defer {
        cleanup(destination, true);
        cleanup(destination_base, true);
        cleanup(source, true);
        cleanup(temp, true);
    }

    try makeDirectory(source);
    try makeDirectory(destination_base);

    var manager = io_manager.Manager.init(allocator);
    defer manager.deinit();
    const job = try manager.createJob(null);
    const root = try manager.addTreeRoot(
        job,
        "source",
        .directory,
        try metadataForPath(source),
        null,
    );
    try manager.setRootSourcePath(job, root, source);
    try manager.setDestinationDirectory(job, destination_base);
    _ = try manager.addEntryOperation(job, root, .create_directory);
    const detach_operation = try manager.addEntryOperation(job, root, .detach_source);
    try manager.enableDiscoveredEntryMoves(job);
    try manager.startDiscovery(job, source);
    try manager.queueJob(job);

    const scan = manager.dispatchDiscovery() orelse return error.MissingRootScan;
    var batch: io_discovery.Batch = .{
        .allocator = allocator,
        .complete = true,
    };
    try std.testing.expect(try manager.completeDiscovery(scan, &batch));

    var runtime = try operation_executor.Runtime.init(allocator, &manager, 1, 2);
    defer runtime.deinit();
    while (!manager.jobState(job).?.isTerminal()) {
        try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
        try waitForOne(&runtime);
        try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());
    }

    try std.testing.expectEqual(io_manager.JobState.completed, manager.jobState(job).?);
    try std.testing.expectEqual(
        io_manager.OperationState.completed,
        manager.operationState(job, detach_operation).?,
    );
    const source_z = try allocZ(allocator, source);
    defer allocator.free(source_z);
    var source_stat: c.struct_stat = undefined;
    try std.testing.expect(c.lstat(source_z, &source_stat) != 0);
}

test "Manager Runtime restores directory permissions after population" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);

    const source = try join(allocator, temp, "source");
    defer allocator.free(source);
    const destination_base = try join(allocator, temp, "destination");
    defer allocator.free(destination_base);
    const destination = try join(allocator, destination_base, "source");
    defer allocator.free(destination);
    defer {
        cleanup(destination, true);
        cleanup(destination_base, true);
        cleanup(source, true);
        cleanup(temp, true);
    }

    try makeDirectory(source);
    const source_z = try allocZ(allocator, source);
    defer allocator.free(source_z);
    try std.testing.expectEqual(@as(c_int, 0), c.chmod(source_z, 0o500));
    try makeDirectory(destination_base);

    var manager = io_manager.Manager.init(allocator);
    defer manager.deinit();
    const job = try manager.createJob(null);
    const root = try manager.addTreeRoot(
        job,
        "source",
        .directory,
        try metadataForPath(source),
        null,
    );
    try manager.setRootSourcePath(job, root, source);
    try manager.setDestinationDirectory(job, destination_base);
    _ = try manager.addEntryOperation(job, root, .create_directory);
    try manager.queueJob(job);

    var runtime = try operation_executor.Runtime.init(allocator, &manager, 1, 2);
    defer runtime.deinit();
    var iterations: usize = 0;
    while (!manager.jobState(job).?.isTerminal()) : (iterations += 1) {
        if (iterations == 10) return error.DirectoryFinalizationDidNotComplete;
        try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
        try waitForOne(&runtime);
        try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());
    }

    try std.testing.expectEqual(io_manager.JobState.completed, manager.jobState(job).?);
    const destination_z = try allocZ(allocator, destination);
    defer allocator.free(destination_z);
    var destination_stat: c.struct_stat = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.lstat(destination_z, &destination_stat));
    try std.testing.expectEqual(@as(c_uint, 0o500), destination_stat.st_mode & 0o777);
}

test "Manager Runtime reports partial directory finalization failures" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);

    const source_good = try join(allocator, temp, "source-good");
    defer allocator.free(source_good);
    const source_replaced = try join(allocator, temp, "source-replaced");
    defer allocator.free(source_replaced);
    const destination_base = try join(allocator, temp, "destination");
    defer allocator.free(destination_base);
    const destination_good = try join(allocator, destination_base, "source-good");
    defer allocator.free(destination_good);
    const destination_replaced = try join(allocator, destination_base, "source-replaced");
    defer allocator.free(destination_replaced);
    const displaced = try join(allocator, destination_base, "displaced");
    defer allocator.free(displaced);
    defer {
        cleanup(destination_good, true);
        cleanup(destination_replaced, true);
        cleanup(displaced, true);
        cleanup(destination_base, true);
        cleanup(source_good, true);
        cleanup(source_replaced, true);
        cleanup(temp, true);
    }

    try makeDirectory(source_good);
    try makeDirectory(source_replaced);
    const source_good_z = try allocZ(allocator, source_good);
    defer allocator.free(source_good_z);
    try std.testing.expectEqual(@as(c_int, 0), c.chmod(source_good_z, 0o500));
    try makeDirectory(destination_base);

    var manager = io_manager.Manager.init(allocator);
    defer manager.deinit();
    const job = try manager.createJob(null);
    const good_root = try manager.addTreeRoot(
        job,
        "source-good",
        .directory,
        try metadataForPath(source_good),
        null,
    );
    const replaced_root = try manager.addTreeRoot(
        job,
        "source-replaced",
        .directory,
        try metadataForPath(source_replaced),
        null,
    );
    try manager.setRootSourcePath(job, good_root, source_good);
    try manager.setRootSourcePath(job, replaced_root, source_replaced);
    try manager.setDestinationDirectory(job, destination_base);
    const good_operation = try manager.addEntryOperation(
        job,
        good_root,
        .create_directory,
    );
    const replaced_operation = try manager.addEntryOperation(
        job,
        replaced_root,
        .create_directory,
    );
    try manager.queueJob(job);

    var runtime = try operation_executor.Runtime.init(allocator, &manager, 1, 1);
    defer runtime.deinit();

    while (manager.operationState(job, good_operation).? != .completed or
        manager.operationState(job, replaced_operation).? != .completed)
    {
        try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
        try waitForOne(&runtime);
        try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());
    }

    const destination_replaced_z = try allocZ(allocator, destination_replaced);
    defer allocator.free(destination_replaced_z);
    const displaced_z = try allocZ(allocator, displaced);
    defer allocator.free(displaced_z);
    try std.testing.expectEqual(
        @as(c_int, 0),
        c.rename(destination_replaced_z, displaced_z),
    );
    try makeDirectory(destination_replaced);

    var replacement_stat: c.struct_stat = undefined;
    try std.testing.expectEqual(
        @as(c_int, 0),
        c.lstat(destination_replaced_z, &replacement_stat),
    );
    const replacement_mode: c_uint = @intCast(replacement_stat.st_mode & 0o777);

    try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
    try waitForOne(&runtime);
    try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());

    try std.testing.expectEqual(
        io_manager.JobState.completed_with_errors,
        manager.jobState(job).?,
    );

    const destination_good_z = try allocZ(allocator, destination_good);
    defer allocator.free(destination_good_z);
    var good_stat: c.struct_stat = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.lstat(destination_good_z, &good_stat));
    try std.testing.expectEqual(@as(c_uint, 0o500), good_stat.st_mode & 0o777);

    var replacement_after_stat: c.struct_stat = undefined;
    try std.testing.expectEqual(
        @as(c_int, 0),
        c.lstat(destination_replaced_z, &replacement_after_stat),
    );
    try std.testing.expectEqual(
        replacement_mode,
        replacement_after_stat.st_mode & 0o777,
    );
}

test "Manager Runtime refuses to remove a non-empty source directory" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);

    const source = try join(allocator, temp, "source");
    defer allocator.free(source);
    const source_file = try join(allocator, source, "unexpected.txt");
    defer allocator.free(source_file);
    const destination_base = try join(allocator, temp, "destination");
    defer allocator.free(destination_base);
    const destination = try join(allocator, destination_base, "source");
    defer allocator.free(destination);
    defer {
        cleanup(destination, true);
        cleanup(destination_base, true);
        cleanup(source_file, false);
        cleanup(source, true);
        cleanup(temp, true);
    }

    try makeDirectory(source);
    try writeFile(source_file, "must remain");
    try makeDirectory(destination_base);

    var manager = io_manager.Manager.init(allocator);
    defer manager.deinit();
    const job = try manager.createJob(null);
    const root = try manager.addTreeRoot(
        job,
        "source",
        .directory,
        try metadataForPath(source),
        null,
    );
    try manager.setRootSourcePath(job, root, source);
    try manager.setDestinationDirectory(job, destination_base);
    _ = try manager.addEntryOperation(job, root, .create_directory);
    const detach_operation = try manager.addEntryOperation(job, root, .detach_source);
    try manager.enableDiscoveredEntryMoves(job);
    try manager.startDiscovery(job, source);
    try manager.queueJob(job);

    const scan = manager.dispatchDiscovery() orelse return error.MissingRootScan;
    var batch: io_discovery.Batch = .{
        .allocator = allocator,
        .complete = true,
    };
    try std.testing.expect(try manager.completeDiscovery(scan, &batch));

    var runtime = try operation_executor.Runtime.init(allocator, &manager, 1, 2);
    defer runtime.deinit();
    while (!manager.jobState(job).?.isTerminal()) {
        try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
        try waitForOne(&runtime);
        try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());
    }

    try std.testing.expectEqual(
        io_manager.OperationState.failed,
        manager.operationState(job, detach_operation).?,
    );
    try std.testing.expectEqual(
        io_manager.JobState.completed_with_errors,
        manager.jobState(job).?,
    );
    const source_z = try allocZ(allocator, source);
    defer allocator.free(source_z);
    var source_stat: c.struct_stat = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.lstat(source_z, &source_stat));
    const contents = try readFile(allocator, source_file);
    defer allocator.free(contents);
    try std.testing.expectEqualStrings("must remain", contents);
}

test "Manager Runtime copies and detaches file and symlink roots" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);

    const source_file = try join(allocator, temp, "payload.bin");
    defer allocator.free(source_file);
    const source_link = try join(allocator, temp, "shortcut");
    defer allocator.free(source_link);
    const destination_base = try join(allocator, temp, "destination");
    defer allocator.free(destination_base);
    const destination_file = try join(allocator, destination_base, "payload.bin");
    defer allocator.free(destination_file);
    const destination_link = try join(allocator, destination_base, "shortcut");
    defer allocator.free(destination_link);
    defer {
        cleanup(destination_link, false);
        cleanup(destination_file, false);
        cleanup(destination_base, true);
        cleanup(source_link, false);
        cleanup(source_file, false);
        cleanup(temp, true);
    }

    try makeDirectory(destination_base);
    try writeFile(source_file, "copy then detach payload");
    try makeSymlink("../literal-target", source_link);

    var manager = io_manager.Manager.init(allocator);
    defer manager.deinit();
    const job = try manager.createJob(null);
    const file_root = try manager.addTreeRoot(
        job,
        "payload.bin",
        .regular_file,
        try metadataForPath(source_file),
        null,
    );
    const link_root = try manager.addTreeRoot(
        job,
        "shortcut",
        .symlink,
        try metadataForPath(source_link),
        "../literal-target",
    );
    try manager.setRootSourcePath(job, file_root, source_file);
    try manager.setRootSourcePath(job, link_root, source_link);
    try manager.setDestinationDirectory(job, destination_base);

    const file_copy = try manager.addEntryOperation(job, file_root, .copy_file);
    const file_detach = try manager.addEntryOperation(job, file_root, .detach_source);
    const link_copy = try manager.addEntryOperation(job, link_root, .copy_symlink);
    const link_detach = try manager.addEntryOperation(job, link_root, .detach_source);
    try manager.queueJob(job);

    var runtime = try operation_executor.Runtime.init(allocator, &manager, 1, 1);
    defer runtime.deinit();

    while (!manager.jobState(job).?.isTerminal()) {
        try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
        try waitForOne(&runtime);
        try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());
    }

    try std.testing.expectEqual(io_manager.JobState.completed, manager.jobState(job).?);
    for ([_]io_manager.OperationId{ file_copy, file_detach, link_copy, link_detach }) |operation| {
        try std.testing.expectEqual(
            io_manager.OperationState.completed,
            manager.operationState(job, operation).?,
        );
    }

    const source_file_z = try allocZ(allocator, source_file);
    defer allocator.free(source_file_z);
    const source_link_z = try allocZ(allocator, source_link);
    defer allocator.free(source_link_z);
    var source_stat: c.struct_stat = undefined;
    try std.testing.expect(c.lstat(source_file_z, &source_stat) != 0);
    try std.testing.expect(c.lstat(source_link_z, &source_stat) != 0);

    const copied_contents = try readFile(allocator, destination_file);
    defer allocator.free(copied_contents);
    try std.testing.expectEqualStrings("copy then detach payload", copied_contents);

    const copied_target = try readLink(allocator, destination_link);
    defer allocator.free(copied_target);
    try std.testing.expectEqualStrings("../literal-target", copied_target);
}

test "Manager Runtime preserves a same-type source replacement before detach" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);

    const source = try join(allocator, temp, "payload.bin");
    defer allocator.free(source);
    const original_source = try join(allocator, temp, "original-payload.bin");
    defer allocator.free(original_source);
    const destination_base = try join(allocator, temp, "destination");
    defer allocator.free(destination_base);
    const destination = try join(allocator, destination_base, "payload.bin");
    defer allocator.free(destination);
    defer {
        cleanup(destination, false);
        cleanup(destination_base, true);
        cleanup(original_source, false);
        cleanup(source, false);
        cleanup(temp, true);
    }

    try makeDirectory(destination_base);
    try writeFile(source, "published destination contents");

    var manager = io_manager.Manager.init(allocator);
    defer manager.deinit();
    const job = try manager.createJob(null);
    const root = try manager.addTreeRoot(
        job,
        "payload.bin",
        .regular_file,
        try metadataForPath(source),
        null,
    );
    try manager.setRootSourcePath(job, root, source);
    try manager.setDestinationDirectory(job, destination_base);
    const copy_operation = try manager.addEntryOperation(job, root, .copy_file);
    const detach_operation = try manager.addEntryOperation(job, root, .detach_source);
    try manager.queueJob(job);

    var runtime = try operation_executor.Runtime.init(allocator, &manager, 1, 2);
    defer runtime.deinit();

    while (manager.operationState(job, copy_operation).? != .completed) {
        try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
        try waitForOne(&runtime);
        try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());
    }

    // Keep the original inode alive while replacing its pathname with a
    // different regular file.
    const source_z = try allocZ(allocator, source);
    defer allocator.free(source_z);
    const original_source_z = try allocZ(allocator, original_source);
    defer allocator.free(original_source_z);
    try std.testing.expectEqual(@as(c_int, 0), c.rename(source_z, original_source_z));
    try writeFile(source, "replacement source contents");

    try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
    try waitForOne(&runtime);
    try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());

    try std.testing.expectEqual(
        io_manager.OperationState.completed,
        manager.operationState(job, copy_operation).?,
    );
    try std.testing.expectEqual(
        io_manager.OperationState.failed,
        manager.operationState(job, detach_operation).?,
    );
    try std.testing.expectEqual(
        io_manager.JobState.completed_with_errors,
        manager.jobState(job).?,
    );

    var source_stat: c.struct_stat = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.lstat(source_z, &source_stat));
    try std.testing.expect((source_stat.st_mode & c.S_IFMT) == c.S_IFREG);
    const replacement_contents = try readFile(allocator, source);
    defer allocator.free(replacement_contents);
    try std.testing.expectEqualStrings("replacement source contents", replacement_contents);

    const original_contents = try readFile(allocator, original_source);
    defer allocator.free(original_contents);
    try std.testing.expectEqualStrings("published destination contents", original_contents);

    const copied_contents = try readFile(allocator, destination);
    defer allocator.free(copied_contents);
    try std.testing.expectEqualStrings("published destination contents", copied_contents);
}

test "Manager Runtime preserves an in-place modified source before detach" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);

    const source = try join(allocator, temp, "payload.bin");
    defer allocator.free(source);
    const destination_base = try join(allocator, temp, "destination");
    defer allocator.free(destination_base);
    const destination = try join(allocator, destination_base, "payload.bin");
    defer allocator.free(destination);
    defer {
        cleanup(destination, false);
        cleanup(destination_base, true);
        cleanup(source, false);
        cleanup(temp, true);
    }

    try makeDirectory(destination_base);
    try writeFile(source, "original source contents");

    var manager = io_manager.Manager.init(allocator);
    defer manager.deinit();
    const job = try manager.createJob(null);
    const root = try manager.addTreeRoot(
        job,
        "payload.bin",
        .regular_file,
        try metadataForPath(source),
        null,
    );
    try manager.setRootSourcePath(job, root, source);
    try manager.setDestinationDirectory(job, destination_base);
    const copy_operation = try manager.addEntryOperation(job, root, .copy_file);
    const detach_operation = try manager.addEntryOperation(job, root, .detach_source);
    try manager.queueJob(job);

    var runtime = try operation_executor.Runtime.init(allocator, &manager, 1, 2);
    defer runtime.deinit();

    while (manager.operationState(job, copy_operation).? != .completed) {
        try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
        try waitForOne(&runtime);
        try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());
    }

    // Change one byte without replacing the inode or changing the file size.
    const source_z = try allocZ(allocator, source);
    defer allocator.free(source_z);
    const source_fd = c.open(source_z, c.O_WRONLY | c.O_CLOEXEC);
    try std.testing.expect(source_fd >= 0);
    const replacement = [_]u8{'X'};
    try std.testing.expectEqual(
        @as(isize, 1),
        c.pwrite(source_fd, replacement[0..].ptr, 1, 0),
    );
    try std.testing.expectEqual(@as(c_int, 0), c.close(source_fd));

    try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
    try waitForOne(&runtime);
    try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());

    try std.testing.expectEqual(
        io_manager.OperationState.completed,
        manager.operationState(job, copy_operation).?,
    );
    try std.testing.expectEqual(
        io_manager.OperationState.failed,
        manager.operationState(job, detach_operation).?,
    );
    try std.testing.expectEqual(
        io_manager.JobState.completed_with_errors,
        manager.jobState(job).?,
    );

    var source_stat: c.struct_stat = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.lstat(source_z, &source_stat));
    try std.testing.expectEqual(@as(i64, 24), @as(i64, @intCast(source_stat.st_size)));
    const source_contents = try readFile(allocator, source);
    defer allocator.free(source_contents);
    try std.testing.expectEqualStrings("Xriginal source contents", source_contents);

    const copied_contents = try readFile(allocator, destination);
    defer allocator.free(copied_contents);
    try std.testing.expectEqualStrings("original source contents", copied_contents);
}

test "Manager Runtime removes partial staging after encrypted extraction rejects a wrong password" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    const source_file = try join(allocator, temp, "secret.txt");
    defer allocator.free(source_file);
    const source = try join(allocator, temp, "protected.zip");
    defer allocator.free(source);
    const destination = try join(allocator, temp, "destination");
    defer allocator.free(destination);
    defer {
        cleanup(source, false);
        cleanup(destination, true);
        cleanup(temp, true);
    }

    try writeFile(source_file, "plaintext must never survive a failed decrypt");
    var create_cancel: archive.Cancel = .init(false);
    const encrypted = archive_create.createTemporaryFormatWithPassphrase(
        allocator,
        temp,
        &.{source_file},
        .zip,
        .normal,
        "correct archive password",
        &create_cancel,
        null,
    ) catch |err| {
        if (err == error.EncryptionUnavailable) return error.SkipZigTest;
        return err;
    };
    defer allocator.free(encrypted);
    // The creator returns a private temporary path; move it to the stable
    // fixture name so the extraction operation sees an ordinary ZIP source.
    const encrypted_z = try allocZ(allocator, encrypted);
    defer allocator.free(encrypted_z);
    const source_z = try allocZ(allocator, source);
    defer allocator.free(source_z);
    try std.testing.expectEqual(@as(c_int, 0), c.rename(encrypted_z, source_z));

    try makeDirectory(destination);

    var manager = io_manager.Manager.init(allocator);
    defer manager.deinit();
    const job = try manager.createJob(null);
    const operation = try manager.addArchiveOperation(
        job,
        .archive_extract,
        .{
            .source_path = source,
            .staging_parent = destination,
            .passphrase = "incorrect archive password",
        },
    );
    try manager.setDestinationDirectory(job, destination);
    try manager.queueJob(job);

    var runtime = try operation_executor.Runtime.init(allocator, &manager, 1, 2);
    defer runtime.deinit();
    try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
    try waitForOne(&runtime);
    try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());

    try std.testing.expectEqual(
        io_manager.OperationState.failed,
        manager.operationState(job, operation).?,
    );
    // Failed extraction retains its private staging lease so the coordinator
    // can hand cleanup to a worker without blocking completion delivery.
    // This standalone Runtime test performs that cleanup explicitly.
    var staging_iter = runtime.context.archive_staging.iterator();
    const staging_entry = staging_iter.next() orelse
        return error.MissingArchiveStagingLease;
    const staging_handle = staging_entry.value_ptr.ledger_handle;

    // Use the same ownership-transfer API as production cleanup. This removes
    // the lease and transfers its ledger entry from the executor to a worker.
    const staging_path = try runtime.takeStagingForCleanup(staging_handle);
    defer allocator.free(staging_path);
    try std.testing.expect(staging_path.len != 0);

    // Delete the entire staging tree, including any partial plaintext
    // libarchive produced before it rejected the passphrase.
    try ops.deleteRecursive(allocator, staging_path);
    runtime.finishStagingCleanup(staging_handle);
    try std.testing.expect(runtime.archiveStagingToken(job, operation) == null);
    try expectDirectoryEmpty(destination);
}

test "authorized moves reject replaced file directory and symlink roots" {
    const allocator = std.testing.allocator;
    for ([_]io_tree.EntryKind{ .regular_file, .directory, .symlink }) |kind| {
        var temp_buffer: [256]u8 = undefined;
        const temp = try makeTempDir(&temp_buffer);
        const source = try join(allocator, temp, "source");
        defer allocator.free(source);
        const original = try join(allocator, temp, "original");
        defer allocator.free(original);
        const destination_dir = try join(allocator, temp, "destination");
        defer allocator.free(destination_dir);
        const moved = try join(allocator, destination_dir, "source");
        defer allocator.free(moved);
        defer {
            cleanup(moved, kind == .directory);
            cleanup(source, kind == .directory);
            cleanup(original, kind == .directory);
            cleanup(destination_dir, true);
            cleanup(temp, true);
        }

        try makeDirectory(destination_dir);
        switch (kind) {
            .regular_file => try writeFile(source, "original payload"),
            .directory => try makeDirectory(source),
            .symlink => try makeSymlink("original-target", source),
            else => unreachable,
        }

        const source_z = try allocZ(allocator, source);
        defer allocator.free(source_z);
        const original_z = try allocZ(allocator, original);
        defer allocator.free(original_z);
        const observed = io_discovery.inspectStatAt(c.AT_FDCWD, source_z) orelse
            return error.StatFailed;
        const expected: @import("app_model.zig").SearchIncarnation = .{
            .device = observed.device_id,
            .inode = observed.inode_id,
            .birthtime_valid = observed.birthtime_valid,
            .seconds = if (observed.birthtime_valid) observed.birthtime_sec else observed.ctime_sec,
            .nanoseconds = if (observed.birthtime_valid) observed.birthtime_nsec else observed.ctime_nsec,
        };
        var manager = io_manager.Manager.init(allocator);
        defer manager.deinit();
        const job = try manager.createJob(null);
        const root = try manager.addTreeRoot(
            job,
            "source",
            kind,
            try metadataForPath(source),
            if (kind == .symlink) "original-target" else null,
        );
        try manager.setRootSourcePath(job, root, source);
        try manager.setRootExpectedIncarnation(job, root, expected);
        try manager.setDestinationDirectory(job, destination_dir);
        const operation = try manager.addEntryOperation(job, root, .move_entry);
        try manager.queueJob(job);

        try std.testing.expectEqual(@as(c_int, 0), c.rename(source_z, original_z));
        switch (kind) {
            .regular_file => try writeFile(source, "replacement payload"),
            .directory => try makeDirectory(source),
            .symlink => try makeSymlink("replacement-target", source),
            else => unreachable,
        }

        var runtime = try operation_executor.Runtime.init(allocator, &manager, 1, 2);
        defer runtime.deinit();
        try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
        try waitForOne(&runtime);
        try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());
        try std.testing.expectEqual(
            io_manager.OperationState.failed,
            manager.operationState(job, operation).?,
        );
        const moved_z = try allocZ(allocator, moved);
        defer allocator.free(moved_z);
        var stat: c.struct_stat = undefined;
        try std.testing.expect(c.lstat(moved_z, &stat) != 0);
        try std.testing.expectEqual(@as(c_int, 0), c.lstat(source_z, &stat));
        try std.testing.expectEqual(@as(c_int, 0), c.lstat(original_z, &stat));
        switch (kind) {
            .regular_file => {
                const before = try readFile(allocator, original);
                defer allocator.free(before);
                const after = try readFile(allocator, source);
                defer allocator.free(after);
                try std.testing.expectEqualStrings("original payload", before);
                try std.testing.expectEqualStrings("replacement payload", after);
            },
            .symlink => {
                const before = try readLink(allocator, original);
                defer allocator.free(before);
                const after = try readLink(allocator, source);
                defer allocator.free(after);
                try std.testing.expectEqualStrings("original-target", before);
                try std.testing.expectEqualStrings("replacement-target", after);
            },
            .directory => {},
            else => unreachable,
        }
    }
}

test "authorized symlink copy refuses a replaced source before publishing" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    const source = try join(allocator, temp, "source");
    defer allocator.free(source);
    const original = try join(allocator, temp, "original");
    defer allocator.free(original);
    const destination_dir = try join(allocator, temp, "destination");
    defer allocator.free(destination_dir);
    const copied = try join(allocator, destination_dir, "source");
    defer allocator.free(copied);
    defer {
        cleanup(copied, false);
        cleanup(source, false);
        cleanup(original, false);
        cleanup(destination_dir, true);
        cleanup(temp, true);
    }
    try makeDirectory(destination_dir);
    try makeSymlink("original-target", source);
    const source_z = try allocZ(allocator, source);
    defer allocator.free(source_z);
    const original_z = try allocZ(allocator, original);
    defer allocator.free(original_z);
    const observed = io_discovery.inspectStatAt(c.AT_FDCWD, source_z) orelse
        return error.StatFailed;
    const expected: @import("app_model.zig").SearchIncarnation = .{
        .device = observed.device_id,
        .inode = observed.inode_id,
        .birthtime_valid = observed.birthtime_valid,
        .seconds = if (observed.birthtime_valid) observed.birthtime_sec else observed.ctime_sec,
        .nanoseconds = if (observed.birthtime_valid) observed.birthtime_nsec else observed.ctime_nsec,
    };
    var manager = io_manager.Manager.init(allocator);
    defer manager.deinit();
    const job = try manager.createJob(null);
    const root = try manager.addTreeRoot(job, "source", .symlink, try metadataForPath(source), "original-target");
    try manager.setRootSourcePath(job, root, source);
    try manager.setRootExpectedIncarnation(job, root, expected);
    try manager.setDestinationDirectory(job, destination_dir);
    const operation = try manager.addEntryOperation(job, root, .copy_symlink);
    try manager.queueJob(job);
    try std.testing.expectEqual(@as(c_int, 0), c.rename(source_z, original_z));
    try makeSymlink("replacement-target", source);

    var runtime = try operation_executor.Runtime.init(allocator, &manager, 1, 2);
    defer runtime.deinit();
    try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
    try waitForOne(&runtime);
    try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());
    try std.testing.expectEqual(io_manager.OperationState.failed, manager.operationState(job, operation).?);
    const copied_z = try allocZ(allocator, copied);
    defer allocator.free(copied_z);
    var stat: c.struct_stat = undefined;
    try std.testing.expect(c.lstat(copied_z, &stat) != 0);
    const before = try readLink(allocator, original);
    defer allocator.free(before);
    const after = try readLink(allocator, source);
    defer allocator.free(after);
    try std.testing.expectEqualStrings("original-target", before);
    try std.testing.expectEqualStrings("replacement-target", after);
}


fn expectAuthorizedSymlinkCopy(deferred_sync: bool) !void {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    const source = try join(allocator, temp, "source");
    defer allocator.free(source);
    const destination_dir = try join(allocator, temp, "destination");
    defer allocator.free(destination_dir);
    const copied = try join(allocator, destination_dir, "source");
    defer allocator.free(copied);
    defer {
        cleanup(copied, false);
        cleanup(source, false);
        cleanup(destination_dir, true);
        cleanup(temp, true);
    }
    const target = "../missing/./literal-target";
    try makeDirectory(destination_dir);
    try makeSymlink(target, source);
    const source_z = try allocZ(allocator, source);
    defer allocator.free(source_z);
    const observed = io_discovery.inspectStatAt(c.AT_FDCWD, source_z) orelse
        return error.StatFailed;
    const expected: @import("app_model.zig").SearchIncarnation = .{
        .device = observed.device_id,
        .inode = observed.inode_id,
        .birthtime_valid = observed.birthtime_valid,
        .seconds = if (observed.birthtime_valid) observed.birthtime_sec else observed.ctime_sec,
        .nanoseconds = if (observed.birthtime_valid) observed.birthtime_nsec else observed.ctime_nsec,
    };
    var manager = io_manager.Manager.init(allocator);
    defer manager.deinit();
    const job = try manager.createJob(null);
    const root = try manager.addTreeRoot(job, "source", .symlink, try metadataForPath(source), target);
    try manager.setRootSourcePath(job, root, source);
    try manager.setRootExpectedIncarnation(job, root, expected);
    try manager.setDestinationDirectory(job, destination_dir);
    const operation = try manager.addEntryOperation(job, root, .copy_symlink);
    if (deferred_sync) try manager.setDeferredSync(job);
    try manager.queueJob(job);

    var runtime = try operation_executor.Runtime.init(allocator, &manager, 1, 2);
    defer runtime.deinit();
    var iterations: usize = 0;
    while (!manager.jobState(job).?.isTerminal()) : (iterations += 1) {
        try std.testing.expect(iterations < 8);
        try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
        try waitForOne(&runtime);
        try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());
    }
    try std.testing.expectEqual(io_manager.OperationState.completed, manager.operationState(job, operation).?);
    try std.testing.expectEqual(io_manager.JobState.completed, manager.jobState(job).?);
    try std.testing.expectEqual(@as(usize, 0), runtime.context.ledger.jobResourceCount(job));
    const original_target = try readLink(allocator, source);
    defer allocator.free(original_target);
    const copied_target = try readLink(allocator, copied);
    defer allocator.free(copied_target);
    try std.testing.expectEqualStrings(target, original_target);
    try std.testing.expectEqualStrings(target, copied_target);
    const after = io_discovery.inspectStatAt(c.AT_FDCWD, source_z) orelse
        return error.StatFailed;
    try std.testing.expectEqual(observed.device_id, after.device_id);
    try std.testing.expectEqual(observed.inode_id, after.inode_id);
}

test "authorized symlink copy preserves literal target with immediate sync" {
    try expectAuthorizedSymlinkCopy(false);
}

test "authorized symlink copy preserves literal target with deferred sync" {
    try expectAuthorizedSymlinkCopy(true);
}

test "authorized directory copy refuses a replacement before destination creation" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    const source = try join(allocator, temp, "source");
    defer allocator.free(source);
    const original = try join(allocator, temp, "original");
    defer allocator.free(original);
    const destination_dir = try join(allocator, temp, "destination");
    defer allocator.free(destination_dir);
    const copied = try join(allocator, destination_dir, "source");
    defer allocator.free(copied);
    defer {
        cleanup(copied, true);
        cleanup(source, true);
        cleanup(original, true);
        cleanup(destination_dir, true);
        cleanup(temp, true);
    }
    try makeDirectory(destination_dir);
    try makeDirectory(source);
    const source_z = try allocZ(allocator, source);
    defer allocator.free(source_z);
    const original_z = try allocZ(allocator, original);
    defer allocator.free(original_z);
    const observed = io_discovery.inspectStatAt(c.AT_FDCWD, source_z) orelse return error.StatFailed;
    const expected: @import("app_model.zig").SearchIncarnation = .{
        .device = observed.device_id,
        .inode = observed.inode_id,
        .birthtime_valid = observed.birthtime_valid,
        .seconds = if (observed.birthtime_valid) observed.birthtime_sec else observed.ctime_sec,
        .nanoseconds = if (observed.birthtime_valid) observed.birthtime_nsec else observed.ctime_nsec,
    };
    var manager = io_manager.Manager.init(allocator);
    defer manager.deinit();
    const job = try manager.createJob(null);
    const root = try manager.addTreeRoot(job, "source", .directory, try metadataForPath(source), null);
    try manager.setRootSourcePath(job, root, source);
    try manager.setRootExpectedIncarnation(job, root, expected);
    try manager.setDestinationDirectory(job, destination_dir);
    const operation = try manager.addEntryOperation(job, root, .create_directory);
    try manager.queueJob(job);
    try std.testing.expectEqual(@as(c_int, 0), c.rename(source_z, original_z));
    try makeDirectory(source);

    var runtime = try operation_executor.Runtime.init(allocator, &manager, 1, 2);
    defer runtime.deinit();
    try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
    try waitForOne(&runtime);
    try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());
    try std.testing.expectEqual(io_manager.OperationState.failed, manager.operationState(job, operation).?);
    const copied_z = try allocZ(allocator, copied);
    defer allocator.free(copied_z);
    var stat: c.struct_stat = undefined;
    try std.testing.expect(c.lstat(copied_z, &stat) != 0);
    try std.testing.expectEqual(@as(c_int, 0), c.lstat(source_z, &stat));
    try std.testing.expectEqual(@as(c_int, 0), c.lstat(original_z, &stat));
}

test "authorized source detach rejects a replacement even if discovery metadata names it" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    const source = try join(allocator, temp, "source");
    defer allocator.free(source);
    const original = try join(allocator, temp, "original");
    defer allocator.free(original);
    const destination_dir = try join(allocator, temp, "destination");
    defer allocator.free(destination_dir);
    const copied = try join(allocator, destination_dir, "source");
    defer allocator.free(copied);
    defer {
        cleanup(copied, false);
        cleanup(source, false);
        cleanup(original, false);
        cleanup(destination_dir, true);
        cleanup(temp, true);
    }
    try makeDirectory(destination_dir);
    try writeFile(source, "original");
    const source_z = try allocZ(allocator, source);
    defer allocator.free(source_z);
    const original_z = try allocZ(allocator, original);
    defer allocator.free(original_z);
    const observed = io_discovery.inspectStatAt(c.AT_FDCWD, source_z) orelse
        return error.StatFailed;
    const expected: @import("app_model.zig").SearchIncarnation = .{
        .device = observed.device_id,
        .inode = observed.inode_id,
        .birthtime_valid = observed.birthtime_valid,
        .seconds = if (observed.birthtime_valid) observed.birthtime_sec else observed.ctime_sec,
        .nanoseconds = if (observed.birthtime_valid) observed.birthtime_nsec else observed.ctime_nsec,
    };
    try std.testing.expectEqual(@as(c_int, 0), c.rename(source_z, original_z));
    try writeFile(source, "replacement");

    // Model a newer filesystem observation: metadata now names the replacement,
    // but the selected result must retain its original authorization.
    // The freshly observed metadata names the replacement. The original
    // search authorization still names the old inode, so detach must fail.
    var input = try @import("io_detach.zig").makeInput(
        allocator,
        source,
        .regular_file,
        try metadataForPath(source),
    );
    input.expected_incarnation = expected;
    var completion = @import("io_detach.zig").execute(allocator, .{
        .token = .{ .job_id = 1, .operation_id = 1, .generation = 1 },
        .operation_kind = .detach_source,
        .input = input,
    });
    defer completion.deinit();
    try std.testing.expectEqual(io_manager.WorkResult.failed, completion.outcome);

    const replacement = try readFile(allocator, source);
    defer allocator.free(replacement);
    try std.testing.expectEqualStrings("replacement", replacement);
    const preserved = try readFile(allocator, original);
    defer allocator.free(preserved);
    try std.testing.expectEqualStrings("original", preserved);
}

test "authorized source detach permits an unchanged regular file" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    const source = try join(allocator, temp, "source");
    defer allocator.free(source);
    const destination_dir = try join(allocator, temp, "destination");
    defer allocator.free(destination_dir);
    const copied = try join(allocator, destination_dir, "source");
    defer allocator.free(copied);
    defer {
        cleanup(copied, false);
        cleanup(source, false);
        cleanup(destination_dir, true);
        cleanup(temp, true);
    }
    try makeDirectory(destination_dir);
    try writeFile(source, "unchanged");
    const source_z = try allocZ(allocator, source);
    defer allocator.free(source_z);
    const observed = io_discovery.inspectStatAt(c.AT_FDCWD, source_z) orelse
        return error.StatFailed;
    const expected: @import("app_model.zig").SearchIncarnation = .{
        .device = observed.device_id,
        .inode = observed.inode_id,
        .birthtime_valid = observed.birthtime_valid,
        .seconds = if (observed.birthtime_valid) observed.birthtime_sec else observed.ctime_sec,
        .nanoseconds = if (observed.birthtime_valid) observed.birthtime_nsec else observed.ctime_nsec,
    };
    var manager = io_manager.Manager.init(allocator);
    defer manager.deinit();
    const job = try manager.createJob(null);
    const root = try manager.addTreeRoot(
        job,
        "source",
        .regular_file,
        try metadataForPath(source),
        null,
    );
    try manager.setRootSourcePath(job, root, source);
    try manager.setRootExpectedIncarnation(job, root, expected);
    try manager.setDestinationDirectory(job, destination_dir);
    const copy_operation = try manager.addEntryOperation(job, root, .copy_file);
    const operation = try manager.addEntryOperation(job, root, .detach_source);
    try manager.queueJob(job);

    var runtime = try operation_executor.Runtime.init(allocator, &manager, 1, 2);
    defer runtime.deinit();
    // Copy may yield several times before it publishes the destination.
    while (manager.operationState(job, copy_operation).? == .pending) {
        try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
        try waitForOne(&runtime);
        try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());
    }
    try std.testing.expectEqual(io_manager.OperationState.completed, manager.operationState(job, copy_operation).?);
    try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
    try waitForOne(&runtime);
    try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());
    try std.testing.expectEqual(io_manager.OperationState.completed, manager.operationState(job, operation).?);
    var stat: c.struct_stat = undefined;
    try std.testing.expect(c.lstat(source_z, &stat) != 0);
}

test "directory detach characterizes original incarnation after child removal" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    const source = try join(allocator, temp, "source");
    defer allocator.free(source);
    const child = try join(allocator, source, "child");
    defer allocator.free(child);
    defer {
        cleanup(child, false);
        cleanup(source, true);
        cleanup(temp, true);
    }
    try makeDirectory(source);
    try writeFile(child, "transferred");
    const source_z = try allocZ(allocator, source);
    defer allocator.free(source_z);
    const child_z = try allocZ(allocator, child);
    defer allocator.free(child_z);
    const before = io_discovery.inspectStatAt(c.AT_FDCWD, source_z) orelse
        return error.StatFailed;
    const metadata = try metadataForPath(source);
    const expected: @import("app_model.zig").SearchIncarnation = .{
        .device = before.device_id,
        .inode = before.inode_id,
        .birthtime_valid = before.birthtime_valid,
        .seconds = if (before.birthtime_valid) before.birthtime_sec else before.ctime_sec,
        .nanoseconds = if (before.birthtime_valid) before.birthtime_nsec else before.ctime_nsec,
    };
    try std.testing.expect(io_discovery.matchesIncarnation(expected, before));
    // Separate the namespace changes on filesystems with second-resolution
    // timestamps. This is characterization, not a race synchronization hook.
    _ = c.sleep(2);
    try std.testing.expectEqual(@as(c_int, 0), c.unlink(child_z));
    const after = io_discovery.inspectStatAt(c.AT_FDCWD, source_z) orelse
        return error.StatFailed;
    try std.testing.expectEqual(before.device_id, after.device_id);
    try std.testing.expectEqual(before.inode_id, after.inode_id);
    try std.testing.expectEqual(before.birthtime_valid, after.birthtime_valid);
    if (before.ctime_sec == after.ctime_sec and before.ctime_nsec == after.ctime_nsec)
        return error.SkipZigTest;

    // Exercise the fallback comparison even on a birth-time-capable volume.
    // Only the local evidence copies are modified; worker evidence is native.
    var fallback_before = before;
    fallback_before.birthtime_valid = false;
    var fallback_after = after;
    fallback_after.birthtime_valid = false;
    const fallback_expected: @import("app_model.zig").SearchIncarnation = .{
        .device = before.device_id,
        .inode = before.inode_id,
        .birthtime_valid = false,
        .seconds = before.ctime_sec,
        .nanoseconds = before.ctime_nsec,
    };
    try std.testing.expect(io_discovery.matchesIncarnation(fallback_expected, fallback_before));
    try std.testing.expect(!io_discovery.matchesIncarnation(fallback_expected, fallback_after));

    var input = try @import("io_detach.zig").makeInput(allocator, source, .directory, metadata);
    input.expected_incarnation = expected;
    var completion = @import("io_detach.zig").execute(allocator, .{
        .token = .{ .job_id = 1, .operation_id = 1, .generation = 1 },
        .operation_kind = .detach_source,
        .input = input,
    });
    defer completion.deinit();
    // Document current behavior, not the desired eventual fallback contract.
    if (before.birthtime_valid) {
        try std.testing.expectEqual(io_manager.WorkResult.completed, completion.outcome);
        try std.testing.expect(io_discovery.inspectStatAt(c.AT_FDCWD, source_z) == null);
    } else {
        try std.testing.expectEqual(io_manager.WorkResult.failed, completion.outcome);
        const retained = io_discovery.inspectStatAt(c.AT_FDCWD, source_z) orelse
            return error.StatFailed;
        try std.testing.expectEqual(before.inode_id, retained.inode_id);
        try std.testing.expectEqual(before.device_id, retained.device_id);
    }
}

test "Manager Runtime metadata match cannot complete a destructive copy" {
    const allocator = std.testing.allocator;
    const Resolution = enum { ordinary, skip, cancel, replace };
    for ([_]Resolution{ .ordinary, .skip, .cancel, .replace }) |resolution| {
        var temp_buffer: [256]u8 = undefined;
        const temp = try makeTempDir(&temp_buffer);
        defer cleanup(temp, true);
        const source = try join(allocator, temp, "payload");
        defer allocator.free(source);
        defer cleanup(source, false);
        const destination_dir = try join(allocator, temp, "destination");
        defer allocator.free(destination_dir);
        defer cleanup(destination_dir, true);
        const destination = try join(allocator, destination_dir, "payload");
        defer allocator.free(destination);
        defer cleanup(destination, false);
        try makeDirectory(destination_dir);
        try writeFile(source, "AAAA");
        try writeFile(destination, "BBBB");
        const source_z = try allocZ(allocator, source);
        defer allocator.free(source_z);
        const destination_z = try allocZ(allocator, destination);
        defer allocator.free(destination_z);
        const times = [2]c.struct_timespec{
            .{ .tv_sec = 1700000000, .tv_nsec = 0 },
            .{ .tv_sec = 1700000000, .tv_nsec = 0 },
        };
        try std.testing.expectEqual(@as(c_int, 0), c.utimensat(c.AT_FDCWD, source_z, &times, 0));
        try std.testing.expectEqual(@as(c_int, 0), c.utimensat(c.AT_FDCWD, destination_z, &times, 0));

        const destructive = resolution != .ordinary;
        var manager = io_manager.Manager.init(allocator);
        defer manager.deinit();
        const job = try manager.createJob(null);
        const root = try manager.addTreeRoot(job, "payload", .regular_file, try metadataForPath(source), null);
        try manager.setSourceRootPath(job, source);
        try manager.setDestinationDirectory(job, destination_dir);
        const copy = try manager.addEntryOperation(job, root, .copy_file);
        const detach = if (destructive) try manager.addEntryOperation(job, root, .detach_source) else null;
        try manager.queueJob(job);
        var runtime = try operation_executor.Runtime.init(allocator, &manager, 1, 2);
        defer runtime.deinit();
        try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
        try waitForOne(&runtime);
        try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());
        if (detach) |id| {
            try std.testing.expectEqual(io_manager.OperationState.waiting, manager.operationState(job, copy).?);
            try std.testing.expectEqual(io_manager.OperationState.pending, manager.operationState(job, id).?);
            try std.testing.expectEqual(@as(usize, 0), try runtime.dispatchReady());
            const conflict = manager.nextConflict() orelse return error.MissingConflict;
            switch (resolution) {
                .skip => try manager.skipConflict(conflict.id),
                .cancel => try runtime.cancelJob(job),
                .replace => {
                    try manager.replaceConflict(conflict.id);
                    var iterations: usize = 0;
                    while (!manager.jobState(job).?.isTerminal()) {
                        iterations += 1;
                        try std.testing.expect(iterations <= 16);
                        try std.testing.expectEqual(@as(usize, 1), try runtime.dispatchReady());
                        try waitForOne(&runtime);
                        try std.testing.expectEqual(@as(usize, 1), try runtime.drainCompletions());
                    }
                    try std.testing.expectEqual(io_manager.JobState.completed, manager.jobState(job).?);
                    try std.testing.expectEqual(io_manager.OperationState.completed, manager.operationState(job, id).?);
                    var source_stat: c.struct_stat = undefined;
                    try std.testing.expect(c.lstat(source_z, &source_stat) != 0);
                    const replaced = try readFile(allocator, destination);
                    defer allocator.free(replaced);
                    try std.testing.expectEqualStrings("AAAA", replaced);
                    continue;
                },
                .ordinary => unreachable,
            }
            try std.testing.expectEqual(@as(usize, 0), try runtime.dispatchReady());
            try std.testing.expect(manager.jobState(job).?.isTerminal());
            try std.testing.expectEqual(if (resolution == .cancel) io_manager.OperationState.cancelled else .skipped, manager.operationState(job, id).?);
            if (resolution == .cancel) try std.testing.expectEqual(io_manager.JobState.cancelled, manager.jobState(job).?);
        } else {
            try std.testing.expectEqual(io_manager.OperationState.completed, manager.operationState(job, copy).?);
        }
        const source_contents = try readFile(allocator, source);
        defer allocator.free(source_contents);
        const destination_contents = try readFile(allocator, destination);
        defer allocator.free(destination_contents);
        try std.testing.expectEqualStrings("AAAA", source_contents);
        try std.testing.expectEqualStrings("BBBB", destination_contents);
    }
}

test "Manager failed destructive copy cannot release source detach" {
    var manager = io_manager.Manager.init(std.testing.allocator);
    defer manager.deinit();
    const job = try manager.createJob(null);
    const root = try manager.addTreeRoot(job, "payload", .regular_file, .{}, null);
    const copy = try manager.addEntryOperation(job, root, .copy_file);
    const detach = try manager.addEntryOperation(job, root, .detach_source);
    try manager.queueJob(job);

    const token = manager.dispatchNext() orelse return error.MissingCopyWork;
    try std.testing.expectEqual(copy, token.operation_id);
    // A failed fsync is reported by io_copy as a failed work completion.
    // Exercise the dependency boundary without claiming a real fsync fault.
    try std.testing.expect(manager.completeWork(token, .failed));
    try std.testing.expectEqual(io_manager.OperationState.failed, manager.operationState(job, copy).?);
    try std.testing.expectEqual(io_manager.OperationState.skipped, manager.operationState(job, detach).?);
    try std.testing.expect(manager.dispatchNext() == null);
    try std.testing.expectEqual(io_manager.JobState.failed, manager.jobState(job).?);
}
