
const QaFinal = struct {
    threadlocal var count: usize = 0;
    threadlocal var last: io_service.JobRecord = .{};
    fn receive(record: io_service.JobRecord, _: []const u8, _: []const u8) void {
        count += 1;
        last = record;
    }
    fn execute(_: ?*anyopaque, task: io_deletion.Task) io_deletion.Result {
        return .{ .job_id = task.job_id, .payload = task.payload, .outcome = .{ .state = .completed } };
    }
    fn discard(_: ?*anyopaque, result: io_deletion.Result) void {
        result.payload.deinit();
    }
};

test "QA B33 final failSubmit" {
    const alloc = std.testing.allocator;
    var service: io_service.Service = .{};
    try service.init();
    defer service.deinit();
    var external = try service.registerExternal();
    defer external.close();
    var runtime = io_runtime.Runtime.init(alloc);
    defer runtime.deinit();
    var coordinator: Coordinator = .{
        .allocator = alloc, .service = &service, .runtime = &runtime,
        .notifier = .{ .io = std.testing.io, .sink = QaFinal.receive },
    };
    QaFinal.count = 0;
    for ([_]bool{ true, false }) |desktop| {
        var command: io_service.Command = .{ .kind = .submit_job, .desktop_notification = desktop, .payload = try io_service.OwnedPayload.createTransfer(alloc, .copy, "/qa", &.{"/qa/source"}) };
        defer command.deinitPayload();
        const id = try external.submit(&command);
        var routed = service.tryReceiveCommand() orelse return error.QaMissingCommand;
        defer routed.command.deinitPayload();
        var record: io_service.JobRecord = .{ .id = id, .origin_window_id = external.id, .desktop_notification = desktop };
        coordinator.failSubmit(&record, error.FileNotFound);
        try std.testing.expect(service.getJobRecord(id) == null);
        try std.testing.expectEqual(@as(usize, 1), QaFinal.count);
        try std.testing.expectEqual(io_service.JobState.failed, QaFinal.last.state);
    }
}

test "QA B33 final deletion result routing" {
    const alloc = std.testing.allocator;
    var service: io_service.Service = .{};
    try service.init();
    defer service.deinit();
    var external = try service.registerExternal();
    defer external.close();
    var window = try service.registerWindow();
    defer window.close();
    const pool = try io_deletion.Pool.init(alloc, 1, 8, null, QaFinal.execute, QaFinal.discard);
    defer pool.deinit();
    var runtime = io_runtime.Runtime.init(alloc);
    defer runtime.deinit();
    var coordinator: Coordinator = .{
        .allocator = alloc, .service = &service, .runtime = &runtime, .deletion_pool = pool,
        .notifier = .{ .io = std.testing.io, .sink = QaFinal.receive },
    };
    defer coordinator.deletions.deinit(alloc);
    QaFinal.count = 0;
    for ([_]io_service.DeletionKind{ .delete, .trash, .empty_trash }, 0..) |kind, i| {
        var command: io_service.Command = .{ .kind = .submit_job, .desktop_notification = true, .payload = try io_service.OwnedPayload.createDeletion(alloc, kind, &.{"/qa/never-touched"}, null) };
        defer command.deinitPayload();
        const id = try external.submit(&command);
        var routed = service.tryReceiveCommand() orelse return error.QaMissingCommand;
        defer routed.command.deinitPayload();
        coordinator.submitDeletion(&routed, .{ .id = id, .origin_window_id = external.id, .desktop_notification = true });
        for (0..500) |_| {
            coordinator.pumpDeletions();
            if (!coordinator.deletions.contains(id)) break;
            _ = @import("c_gfx").poll(null, 0, 10);
        }
        try std.testing.expect(!coordinator.deletions.contains(id));
        try std.testing.expect(service.getJobRecord(id) == null);
        try std.testing.expectEqual(i + 1, QaFinal.count);
        try std.testing.expectEqual(deletions.recordKind(kind), QaFinal.last.kind);
        try std.testing.expectEqual(id, QaFinal.last.id);
        coordinator.pumpDeletions();
        try std.testing.expectEqual(i + 1, QaFinal.count);
    }
}
