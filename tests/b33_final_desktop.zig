
test "QA B33 final partial placement and duplicate terminal" {
    var worker: Worker = undefined;
    worker.wake_main = -1;
    worker.drop_done = .init(false);
    worker.drop_success = .init(true);
    var transfers: Transfers = .{ .worker = &worker };
    try std.testing.expectEqual(@as(c_int, 0), c.pthread_mutex_init(&transfers.mutex, null));
    defer transfers.deinit();
    const places = [_]grid.Cell{ .{ .col = 3, .row = 1 }, .{ .col = 3, .row = 2 } };
    const sources = [_][]const u8{ "/qa/A", "/qa/B" };
    try transfers.jobs.append(a, .{ .request_id = 1, .tracked_drop = true, .source_count = 2, .targets = makeTargets(.{ .operation = .copy, .sources = &sources, .places = &places }) });
    transfers.handleLine("{\"version\":1,\"id\":\"r1\",\"result\":{\"job_id\":7,\"notification_origin\":\"desktop\"}}");
    const event = "{\"version\":1,\"event\":\"jobs\",\"jobs\":[{\"id\":7,\"state\":\"completed_with_errors\",\"results\":[{\"source\":\"/qa/A\",\"status\":\"failed\"},{\"source\":\"/qa/B\",\"status\":\"done\",\"path\":\"/qa/dest/B\"}]}]}";
    transfers.handleLine(event);
    transfers.handleLine(event);
    try std.testing.expect(worker.drop_done.load(.acquire));
    try std.testing.expect(!worker.drop_success.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), transfers.jobs.items.len);
    try std.testing.expectEqual(@as(usize, 0), transfers.notifications.messages.items.len);
    try std.testing.expectEqual(@as(usize, 1), transfers.landed.items.len);
    try std.testing.expectEqualStrings("/qa/dest/B", transfers.landed.items[0].path);
    try std.testing.expectEqual(places[1], transfers.landed.items[0].place);
}

test "QA B33 final explicit refusal" {
    var worker: Worker = undefined;
    worker.wake_main = -1;
    worker.drop_done = .init(false);
    worker.drop_success = .init(true);
    var transfers: Transfers = .{ .worker = &worker };
    try std.testing.expectEqual(@as(c_int, 0), c.pthread_mutex_init(&transfers.mutex, null));
    defer transfers.deinit();
    try transfers.jobs.append(a, .{ .request_id = 1, .tracked_drop = true });
    const refusal = "{\"version\":1,\"id\":\"r1\",\"error\":{\"message\":\"Queue full\"}}";
    transfers.handleLine(refusal);
    transfers.handleLine(refusal);
    try std.testing.expect(worker.drop_done.load(.acquire));
    try std.testing.expect(!worker.drop_success.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), transfers.jobs.items.len);
    try std.testing.expectEqual(@as(usize, 0), transfers.landed.items.len);
    try std.testing.expectEqual(@as(usize, 1), transfers.notifications.messages.items.len);
}
