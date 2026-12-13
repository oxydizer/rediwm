
test "QA B33 delivery four terminal outcomes through native notifier" {
    const c = @import("c_gfx");
    var notifier: Notifier = .{ .io = std.testing.io };
    defer notifier.deinit();
    for ([_]io_service.JobState{ .completed, .completed_with_errors, .cancelled, .failed }, 0..) |state, i| {
        var record: io_service.JobRecord = .{
            .id = @intCast(i + 1), .kind = .copy, .state = state,
            .desktop_notification = true,
        };
        record.setLabel("QA-B33-native-delivery");
        decide(&notifier, record, true);
        try std.testing.expectEqual(@as(usize, 1), notifier.count);
        const deadline = std.Io.Clock.awake.now(std.testing.io).nanoseconds + 5 * std.time.ns_per_s;
        while (notifier.count != 0) {
            notifier.reap();
            if (std.Io.Clock.awake.now(std.testing.io).nanoseconds >= deadline) return error.QaDeliveryTimeout;
            _ = c.poll(null, 0, 10);
        }
    }
    try std.testing.expect(!notifier.missing);
}
