
// Append to src/files/io_coordinator.zig in a disposable candidate worktree.
const QaB33 = struct {
    const Slot = struct {
        id: JobId = 0,
        updates: usize = 0,
        requests: usize = 0,
        notices: usize = 0,
        fail_updates: usize = 0,
        fail_requests: usize = 0,
        finish: ?i64 = null,
        mismatch: bool = false,
    };
    slots: [2]Slot = .{ .{}, .{} },
    threadlocal var active: ?*QaB33 = null;

    fn slot(self: *QaB33, id: JobId) *Slot {
        for (&self.slots) |*s| {
            if (s.id == id) return s;
        }
        unreachable;
    }
    fn update(ctx: *anyopaque, record: io_service.JobRecord) ?anyerror {
        const self: *QaB33 = @ptrCast(@alignCast(ctx));
        const s = self.slot(record.id);
        s.updates += 1;
        if (s.finish) |first| {
            if (first != record.finished_at_ms) s.mismatch = true;
        } else s.finish = record.finished_at_ms;
        if (s.updates <= s.fail_updates) return error.QaInjectedUpdate;
        return null;
    }
    fn retirement(ctx: *anyopaque, id: JobId) ?anyerror {
        const self: *QaB33 = @ptrCast(@alignCast(ctx));
        const s = self.slot(id);
        s.requests += 1;
        if (s.requests <= s.fail_requests) return error.QaInjectedRetirement;
        return null;
    }
    fn receive(record: io_service.JobRecord, _: []const u8, _: []const u8) void {
        const s = active.?.slot(record.id);
        s.notices += 1;
        s.finish = record.finished_at_ms;
    }
    fn run(fail_updates: usize, fail_requests: usize, persistent: bool) !void {
        const alloc = std.testing.allocator;
        var service: io_service.Service = .{};
        try service.init();
        defer service.deinit();
        var runtime = io_runtime.Runtime.init(alloc);
        defer runtime.deinit();
        var capture: QaB33 = .{};
        active = &capture;
        defer active = null;
        var coordinator: Coordinator = .{
            .allocator = alloc,
            .service = &service,
            .runtime = &runtime,
            .notifier = .{ .io = std.testing.io, .sink = receive },
            .publication_test_hooks = .{ .context = &capture, .before_update = update, .before_retirement = retirement },
        };
        defer {
            var it = coordinator.published.valueIterator();
            while (it.next()) |entry| entry.freePaths(alloc);
            coordinator.published.deinit(alloc);
        }
        var window = try service.registerWindow();
        var window_open = true;
        defer {
            if (window_open) window.close();
        }
        for (&capture.slots, 0..) |*s, i| {
            s.id = try runtime.manager.createJob(null);
            const record: io_service.JobRecord = .{ .id = s.id, .state = .running, .desktop_notification = i == 0 };
            try service.createJobRecord(record, false);
            try coordinator.published.put(alloc, s.id, .{ .record = record });
            try runtime.manager.queueJob(s.id);
            if (i == 0) {
                s.fail_updates = fail_updates;
                s.fail_requests = fail_requests;
            }
        }
        const target = &capture.slots[0];
        const other = &capture.slots[1];
        var pass: usize = 0;
        const publication_passes = @min(fail_updates + 1, 2);
        const total_passes: usize = publication_passes + (if (persistent) @as(usize, 3) else fail_requests);
        while (pass < total_passes) : (pass += 1) {
            const deadline = coordinator.testPublicationPass(@intCast(100 + pass * 50));
            try std.testing.expectEqual(@as(usize, 1), target.notices);
            try std.testing.expectEqual(@as(usize, 0), other.notices);
            if (window_open) {
                window.close();
                window_open = false;
            }
            try std.testing.expectEqual(@as(usize, 1), other.updates);
            try std.testing.expectEqual(@as(usize, 1), other.requests);
            try std.testing.expect(!coordinator.published.contains(other.id));
            try std.testing.expect(runtime.manager.jobState(other.id) == null);
            try std.testing.expectEqual(@min(pass + 1, publication_passes), target.updates);
            try std.testing.expectEqual(if (pass + 1 < publication_passes) @as(usize, 0) else pass + 2 - publication_passes, target.requests);
            try std.testing.expect(!target.mismatch);
            if (persistent or pass + 1 < total_passes) {
                try std.testing.expect(deadline != null);
                try std.testing.expect(coordinator.published.contains(target.id));
                try std.testing.expect(runtime.manager.jobState(target.id) != null);
                try std.testing.expect(!runtime.retirement_requests.contains(target.id));
                const record = service.getJobRecord(target.id).?;
                if (fail_updates >= 2 or pass + 1 < publication_passes) {
                    try std.testing.expectEqual(io_service.JobState.running, record.state);
                } else {
                    try std.testing.expect(record.state.isTerminal());
                    try std.testing.expectEqual(target.finish.?, record.finished_at_ms);
                }
            }
        }
        if (persistent) {
            // Explicitly release the fault for fixture cleanup, not a production retry limit.
            target.fail_requests = 0;
            _ = coordinator.testPublicationPass(1000);
        }
        try std.testing.expect(!coordinator.published.contains(target.id));
        try std.testing.expect(runtime.manager.jobState(target.id) == null);
        try std.testing.expectEqual(@as(usize, 1), target.notices);
        try std.testing.expectEqual(publication_passes, target.updates);
        try std.testing.expect(!target.mismatch);
        try std.testing.expect(service.getJobRecord(target.id) == null);
        try std.testing.expect(service.getJobRecord(other.id) == null);
    }
};

test "QA B33 A transient publication failure" { try QaB33.run(1, 0, false); }
test "QA B33 B bounded publication abandonment" { try QaB33.run(2, 0, false); }
test "QA B33 C transient retirement failure" { try QaB33.run(0, 1, false); }
test "QA B33 D abandonment then retirement failure" { try QaB33.run(2, 1, false); }
test "QA B33 persistent retirement failure retains ownership" { try QaB33.run(0, std.math.maxInt(usize), true); }
