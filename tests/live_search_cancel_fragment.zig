// Independent logical cancellation test. Append only in disposable candidate.
test "QA LS cancellation preserves worker retirement and unrelated conflict" {
    var manager = Manager.init(std.testing.allocator);
    defer manager.deinit();
    const cancelled = try manager.createJob(null);
    const a = try manager.addTreeRoot(cancelled, "a", .directory, .{}, null);
    const b = try manager.addTreeRoot(cancelled, "b", .directory, .{}, null);
    _ = try manager.addEntryOperation(cancelled, a, .create_directory);
    _ = try manager.addEntryOperation(cancelled, b, .create_directory);
    try manager.queueJob(cancelled);
    const first = manager.dispatchNext() orelse return error.MissingFirstWork;
    const second = manager.dispatchNext() orelse return error.MissingSecondWork;
    try std.testing.expectEqual(cancelled, first.job_id);
    try std.testing.expectEqual(cancelled, second.job_id);
    try std.testing.expect(first.operation_id != second.operation_id);

    const independent = try manager.createJob(null);
    const c = try manager.addTreeRoot(independent, "c", .directory, .{}, null);
    _ = try manager.addEntryOperation(independent, c, .create_directory);
    try manager.queueJob(independent);
    const third = manager.dispatchNext() orelse return error.MissingIndependentWork;
    try std.testing.expectEqual(independent, third.job_id);
    const live = try manager.registerConflict(third, c, "/source/c", "/destination/c", .directory, .directory);

    try manager.cancelJob(cancelled);
    const entry = findOperation(manager.findJob(cancelled).?, second.operation_id).?.entry_id.?;
    try std.testing.expectError(error.StaleWorkToken, manager.registerConflict(
        second, entry, "/source/late", "/destination/late", .directory, .directory,
    ));
    try std.testing.expectEqual(live, manager.nextConflict().?.id);
    try std.testing.expect(manager.completeWork(first, .completed));
    try std.testing.expectEqual(OperationState.completed, manager.operationState(cancelled, first.operation_id).?);
    try std.testing.expectEqual(JobState.running, manager.jobState(cancelled).?);
    try std.testing.expect(!manager.completeWork(first, .completed));
    try std.testing.expect(manager.completeWork(second, .waiting));
    try std.testing.expectEqual(OperationState.cancelled, manager.operationState(cancelled, second.operation_id).?);
    try std.testing.expectEqual(JobState.cancelled, manager.jobState(cancelled).?);
    try std.testing.expectEqual(live, manager.nextConflict().?.id);
    try manager.mergeConflict(live);
    const retry = manager.dispatchNext() orelse return error.MissingIndependentRetry;
    try std.testing.expectEqual(independent, retry.job_id);
    try std.testing.expectEqual(third.operation_id, retry.operation_id);
    try std.testing.expect(manager.completeWork(retry, .completed));
    try std.testing.expect(manager.nextConflict() == null);
    try std.testing.expect(manager.dispatchNext() == null);
}
