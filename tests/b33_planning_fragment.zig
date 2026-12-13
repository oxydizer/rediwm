
test "QA B33 planning failure and cancellation retain admitted ownership" {
    const Capture = struct {
        threadlocal var count: usize = 0;
        threadlocal var last: io_service.JobRecord = .{};
        fn receive(record: io_service.JobRecord, _: []const u8, _: []const u8) void {
            count += 1;
            last = record;
        }
    };
    const alloc = std.testing.allocator;
    var service: io_service.Service = .{};
    try service.init();
    defer service.deinit();
    var runtime = io_runtime.Runtime.init(alloc);
    defer runtime.deinit();
    var coordinator: Coordinator = .{
        .allocator = alloc, .service = &service, .runtime = &runtime,
        .notifier = .{ .io = std.testing.io, .sink = Capture.receive },
    };
    defer coordinator.published.deinit(alloc);
    var window = try service.registerWindow();
    defer window.close();
    Capture.count = 0;
    for ([_]bool{ true, false }) |desktop| {
        const id = try runtime.manager.createJob(null);
        const record: io_service.JobRecord = .{ .id = id, .state = .planning, .desktop_notification = desktop };
        try service.createJobRecord(record, false);
        try coordinator.published.put(alloc, id, .{ .record = record });
        coordinator.endPlanningJob(id, .cancelled, null);
        coordinator.endPlanningJob(id, .cancelled, null);
        try std.testing.expect(service.getJobRecord(id) == null);
        try std.testing.expectEqual(@as(usize, 1), Capture.count);
        try std.testing.expectEqual(io_service.JobState.cancelled, Capture.last.state);
    }
    const id = try runtime.manager.createJob(null);
    const record: io_service.JobRecord = .{ .id = id, .state = .planning, .desktop_notification = true };
    try service.createJobRecord(record, false);
    try coordinator.published.put(alloc, id, .{ .record = record });
    coordinator.endPlanningJob(id, .failed, error.FileNotFound);
    try std.testing.expectEqual(@as(usize, 2), Capture.count);
    try std.testing.expectEqual(id, Capture.last.id);
    try std.testing.expectEqual(io_service.JobState.failed, Capture.last.state);
    try std.testing.expect(service.getJobRecord(id) == null);
}
