
test "QA B33 fault capacity shutdown child failure and spawn refusal" {
    const c = @import("c_gfx");
    const helper = c.getenv("QA_B33_HELPER") orelse return error.QaMissingHelper;
    var notifier: Notifier = .{ .io = std.testing.io };
    defer notifier.deinit();
    for (0..max_children) |_| notifier.send("slow", "");
    try std.testing.expectEqual(max_children, notifier.count);
    const children = notifier.children;
    notifier.send("slow", "");
    try std.testing.expectEqual(max_children, notifier.count);
    try std.testing.expectEqualSlices(platform.child.Pid, &children, &notifier.children);
    notifier.deinit();
    try std.testing.expectEqual(@as(usize, 0), notifier.count);
    notifier.send("fail", "");
    try std.testing.expectEqual(@as(usize, 1), notifier.count);
    for (0..500) |_| {
        notifier.reap();
        if (notifier.count == 0) break;
        _ = c.poll(null, 0, 10);
    }
    try std.testing.expectEqual(@as(usize, 0), notifier.count);
    try std.testing.expectEqual(@as(c_int, 0), c.chmod(helper, 0o600));
    notifier.send("denied", "");
    try std.testing.expectEqual(@as(usize, 0), notifier.count);
    try std.testing.expect(!notifier.missing);
    try std.testing.expectEqual(@as(c_int, 0), c.unlink(helper));
    notifier.send("missing", "");
    try std.testing.expect(notifier.missing);
    try std.testing.expectEqual(@as(usize, 0), notifier.count);
    notifier.send("missing again", "");
    try std.testing.expectEqual(@as(usize, 0), notifier.count);
}
