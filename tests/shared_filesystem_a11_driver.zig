// Append to io_operation_executor_tests.zig only in disposable test worktrees.
// Reuses that test module's imports and helper functions.
test "QA A11 independent recursive cross-device driver" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const source_base = std.mem.span(c.getenv("REDIWM_QA_A11_SOURCE") orelse return error.SkipZigTest);
    const destination_base = std.mem.span(c.getenv("REDIWM_QA_A11_DESTINATION") orelse return error.SkipZigTest);
    const action = std.mem.span(c.getenv("REDIWM_QA_A11_ACTION") orelse return error.SkipZigTest);
    const source = try join(allocator, source_base, "tree");
    defer allocator.free(source);
    const leaf = try join(allocator, source, "nested/collision.txt");
    defer allocator.free(leaf);
    const target = try join(allocator, destination_base, "tree/nested/collision.txt");
    defer allocator.free(target);
    const dest_z = try allocZ(allocator, destination_base);
    defer allocator.free(dest_z);
    const device = platform_fs.stat(dest_z.ptr) orelse return error.DestinationDirectoryStatFailed;
    const metadata = try metadataForPath(source);
    if (metadata.device_id == device.dev) return error.SkipZigTest;

    const ordinary = std.mem.eql(u8, action, "copy");
    var manager = io_manager.Manager.init(allocator);
    defer manager.deinit();
    const job = try manager.createJob(null);
    const root = try manager.addTreeRoot(job, "tree", .directory, metadata, null);
    try manager.setDestinationDirectory(job, destination_base);
    _ = try manager.addEntryOperation(job, root, .create_directory);
    if (ordinary) {
        try manager.setDeferredSync(job);
        try manager.enableDiscoveredEntryOperations(job);
    } else {
        try manager.setDestinationDeviceId(job, device.dev);
        _ = try manager.addEntryOperation(job, root, .detach_source);
        try manager.enableDiscoveredEntryMoves(job);
    }
    try manager.queueJobWithDiscoveryRoots(job, &.{.{ .root_id = root, .path = source }});

    var leaf_conflict = false;
    var leaf_operation: ?io_manager.OperationId = null;
    {
        var discovery = try io_discovery_executor.Executor.init(allocator, 1, 2, 1);
        defer discovery.deinit();
        var runtime = try operation_executor.Runtime.init(allocator, &manager, 1, 2);
        defer runtime.deinit();
        var iterations: usize = 0;
        while (!manager.jobState(job).?.isTerminal()) : (iterations += 1) {
            if (iterations == 1500) return error.QaA11Timeout;
            if (manager.nextConflict()) |conflict| {
                try std.testing.expectEqual(job, conflict.job_id);
                if (conflict.source_kind == .directory and conflict.destination_kind == .directory) {
                    try manager.mergeConflict(conflict.id);
                } else {
                    try std.testing.expectEqualStrings(leaf, conflict.source_path);
                    try std.testing.expectEqualStrings(target, conflict.destination_path);
                    try std.testing.expectEqual(io_tree.EntryKind.regular_file, conflict.source_kind);
                    try std.testing.expectEqual(io_tree.EntryKind.regular_file, conflict.destination_kind);
                    try std.testing.expect(!leaf_conflict);
                    const conflict_id = conflict.id;
                    const leaf_operation_id = conflict.operation_id;
                    // Finish read-only discovery before exposing the checkpoint.
                    // Do not dispatch any additional mutation operations.
                    for (0..1500) |_| {
                        if (runtime.isJobQuiescent(job) and discovery.isJobQuiescent(job)) break;
                        _ = try discovery.dispatchReady(&manager);
                        try waitForEither(&runtime, &discovery, 20);
                        _ = try discovery.drainCompletions(&manager);
                        _ = try runtime.drainCompletions();
                    }
                    if (!runtime.isJobQuiescent(job) or !discovery.isJobQuiescent(job))
                        return error.QaA11CheckpointNotQuiescent;
                    const current = manager.nextConflict() orelse return error.QaA11MissingConflict;
                    try std.testing.expectEqual(leaf_operation_id, current.operation_id);
                    try std.testing.expectEqual(conflict_id, current.id);
                    try std.testing.expectEqualStrings(leaf, current.source_path);
                    try std.testing.expectEqualStrings(target, current.destination_path);
                    leaf_conflict = true;
                    leaf_operation = leaf_operation_id;
                    std.debug.print("QA_A11 leaf_conflict=1\n", .{});
                    // Private parent-owned checkpoint channel, outside fixture roots.
                    const permission_path = c.getenv("REDIWM_QA_A11_PERMISSION") orelse return error.QaA11MissingPermissionPath;
                    const ready_path = c.getenv("REDIWM_QA_A11_READY") orelse return error.QaA11MissingReadyPath;
                    const ready_fd = c.open(ready_path, c.O_WRONLY | c.O_CREAT | c.O_EXCL | c.O_NOFOLLOW | c.O_CLOEXEC, @as(c_uint, 0o600));
                    if (ready_fd < 0) return error.QaA11ReadyFailed;
                    if (c.close(ready_fd) != 0) return error.QaA11ReadyFailed;
                    var permitted = false;
                    for (0..6000) |_| {
                        const fd = c.open(permission_path, c.O_RDONLY | c.O_NOFOLLOW | c.O_CLOEXEC | c.O_NONBLOCK, @as(c_uint, 0));
                        if (fd >= 0) {
                            var permission: [1]u8 = undefined;
                            const count = c.read(fd, &permission, 1);
                            _ = c.close(fd);
                            if (count != 1 or permission[0] != 'Y') return error.QaA11CheckpointRejected;
                            permitted = true;
                            break;
                        }
                        _ = c.usleep(10000);
                    }
                    if (!permitted) return error.QaA11CheckpointTimeout;
                    if (std.mem.eql(u8, action, "skip")) {
                        try manager.skipConflict(current.id);
                    } else if (std.mem.eql(u8, action, "cancel")) {
                        try runtime.cancelJob(job);
                        discovery.cancelJob(&manager, job);
                    } else if (std.mem.eql(u8, action, "replace")) {
                        try manager.replaceConflict(current.id);
                    } else return error.QaA11UnexpectedConflict;
                }
            }
            if (manager.jobState(job).?.isTerminal()) break;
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
                try waitForEither(&runtime, &discovery, 20);
                _ = try discovery.drainCompletions(&manager);
                _ = try runtime.drainCompletions();
            }
        }
        const leaf_state = if (leaf_operation) |id| @tagName(manager.operationState(job, id) orelse return error.QaA11MissingOperation) else "none";
        std.debug.print("QA_A11 terminal={s} conflict={} leaf={s}\n", .{ @tagName(manager.jobState(job).?), leaf_conflict, leaf_state });
    }
    try std.testing.expect(manager.retireTerminalJob(job));
    try std.testing.expect(manager.jobState(job) == null);
    std.debug.print("QA_A11 retired=1\n", .{});
}
