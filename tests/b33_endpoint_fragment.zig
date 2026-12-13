
// QA-only: appended to io_endpoint.zig in a detached candidate checkout.
// Drive real endpoint framing, admission, output, subscriber and close paths
// synchronously over Unix sockets; peer authorization is pre-established.
const QaEndpoint = struct {
    const a = std.testing.allocator;
    const submit = "{\"version\":1,\"id\":\"r1\",\"command\":\"SubmitJob\",\"params\":{\"operation\":\"delete\",\"sources\":[\"/qa-never-executed\"],\"notification_origin\":\"desktop\"}}\n";
    const subscribe = "{\"version\":1,\"id\":\"s1\",\"command\":\"Subscribe\",\"params\":{\"scope\":\"own\"}}\n";
    const bad = "{\"version\":1,\"id\":\"bad\",\"command\":\"SubmitJob\",\"params\":{\"operation\":\"delete\",\"sources\":[\"/qa-never-executed\"],\"notification_origin\":\"invalid\"}}\n";

    fn pair(conn: *Connection) !c_int {
        var fds: [2]c_int = undefined;
        try std.testing.expectEqual(@as(c_int, 0), c.socketpair(c.AF_UNIX, c.SOCK_STREAM | c.SOCK_CLOEXEC, 0, &fds));
        conn.* = .{ .fd = fds[0], .trust = .local };
        return fds[1];
    }

    fn send(fd: c_int, bytes: []const u8) !void {
        try std.testing.expectEqual(@as(isize, @intCast(bytes.len)), c.send(fd, bytes.ptr, bytes.len, c.MSG_NOSIGNAL));
    }

    fn read(fd: c_int, buf: []u8) ![]const u8 {
        var n: usize = 0;
        while (n < buf.len) {
            const got = c.recv(fd, buf[n..].ptr, buf.len - n, c.MSG_DONTWAIT);
            if (got < 0) {
                try std.testing.expectEqual(std.posix.E.AGAIN, std.posix.errno(got));
                break;
            }
            if (got == 0) break;
            n += @intCast(got);
        }
        try std.testing.expect(n < buf.len);
        return buf[0..n];
    }

    fn record(service: *io_service.Service, routed: io_service.RoutedCommand) !void {
        try service.createJobRecord(.{
            .id = routed.command.job_id,
            .origin_window_id = routed.window_id,
            .state = .running,
            .desktop_notification = routed.command.desktop_notification,
        }, true);
    }

    fn has(bytes: []const u8, needle: []const u8) bool {
        return std.mem.indexOf(u8, bytes, needle) != null;
    }

    fn run() !void {
        var service: io_service.Service = .{};
        try service.init();
        defer service.deinit();
        var ep: Endpoint = .{ .allocator = a, .service = &service };
        var first: Connection = .{};
        var second: Connection = .{};
        defer if (first.active()) ep.closeConnection(&first);
        defer if (second.active()) ep.closeConnection(&second);
        const fd1 = try pair(&first);
        var fd1_open = true;
        defer if (fd1_open) { _ = c.close(fd1); };
        // Admit through real request parsing, then deliberately lose the
        // receipt before the endpoint's queued output can be flushed.
        ep.handle(&first, submit[0 .. submit.len - 1], 1);
        try std.testing.expect(has(first.output.items, "\"notification_origin\":\"desktop\""));
        const old_origin = first.consumer.?.id;
        const old_slot = first.consumer.?.index;
        _ = c.close(fd1);
        fd1_open = false;
        ep.flush(&first, 2);
        try std.testing.expect(!first.active());
        var old = service.tryReceiveCommand() orelse return error.MissingAdmission;
        defer old.command.deinitPayload();
        try std.testing.expectEqual(old_origin, old.window_id);
        try std.testing.expect(old.command.desktop_notification);
        try std.testing.expect(service.tryReceiveCommand() == null);
        try record(&service, old);

        const fd2 = try pair(&second);
        defer _ = c.close(fd2);
        var buf: [16384]u8 = undefined;
        try send(fd2, subscribe);
        ep.serve(&second, 3);
        const snapshot = try read(fd2, &buf);
        try std.testing.expect(has(snapshot, "\"event\":\"snapshot\""));
        try std.testing.expect(has(snapshot, "\"jobs\":[]"));
        try std.testing.expectEqual(old_slot, second.consumer.?.index);
        try std.testing.expect(old_origin != second.consumer.?.id);

        try send(fd2, bad);
        ep.serve(&second, 4);
        const refusal = try read(fd2, &buf);
        try std.testing.expect(has(refusal, "\"id\":\"bad\""));
        try std.testing.expect(has(refusal, "\"error\":"));
        try std.testing.expect(service.tryReceiveCommand() == null);

        try send(fd2, submit);
        ep.serve(&second, 5);
        const receipt = try read(fd2, &buf);
        try std.testing.expect(has(receipt, "\"id\":\"r1\""));
        try std.testing.expect(has(receipt, "\"notification_origin\":\"desktop\""));
        var current = service.tryReceiveCommand() orelse return error.MissingAdmission;
        defer current.command.deinitPayload();
        try std.testing.expect(current.command.job_id != old.command.job_id);
        try std.testing.expectEqual(second.consumer.?.id, current.window_id);
        try std.testing.expect(current.command.desktop_notification);
        try record(&service, current);
        ep.pumpSubscriber(&second, 6);
        const update = try read(fd2, &buf);
        try std.testing.expect(has(update, "\"event\":\"jobs\""));
        try std.testing.expect(has(update, "\"state\":\"running\""));
        // Q03: a live nonterminal record retired without terminal publication
        // must emit its own removed tombstone, not the previous client's.
        try service.retireJobRecord(old.command.job_id);
        ep.pumpSubscriber(&second, 7);
        try std.testing.expectEqual(@as(usize, 0), (try read(fd2, &buf)).len);
        try service.retireJobRecord(current.command.job_id);
        ep.pumpSubscriber(&second, 8);
        const removed = try read(fd2, &buf);
        try std.testing.expect(has(removed, "\"removed\":true"));
        try std.testing.expect(has(removed, "\"state\":\"running\""));
        try std.testing.expect(service.tryReceiveCommand() == null);

        // A separate service lifetime starts its own numeric ID sequence.
        // Keep the old service alive to detect accidental cross-service state.
        var fresh: io_service.Service = .{};
        try fresh.init();
        defer fresh.deinit();
        var fresh_ep: Endpoint = .{ .allocator = a, .service = &fresh };
        var fresh_conn: Connection = .{};
        defer if (fresh_conn.active()) fresh_ep.closeConnection(&fresh_conn);
        const fresh_fd = try pair(&fresh_conn);
        defer _ = c.close(fresh_fd);
        try send(fresh_fd, subscribe);
        fresh_ep.serve(&fresh_conn, 9);
        const fresh_snapshot = try read(fresh_fd, &buf);
        try std.testing.expect(has(fresh_snapshot, "\"jobs\":[]"));
        try send(fresh_fd, submit);
        fresh_ep.serve(&fresh_conn, 10);
        const fresh_receipt = try read(fresh_fd, &buf);
        try std.testing.expect(has(fresh_receipt, "\"notification_origin\":\"desktop\""));
        var fresh_job = fresh.tryReceiveCommand() orelse return error.MissingAdmission;
        defer fresh_job.command.deinitPayload();
        try std.testing.expectEqual(old.command.job_id, fresh_job.command.job_id);
        try std.testing.expect(fresh_job.command.desktop_notification);
        try record(&fresh, fresh_job);
        fresh_ep.pumpSubscriber(&fresh_conn, 11);
        try std.testing.expect(has(try read(fresh_fd, &buf), "\"state\":\"running\""));
        ep.pumpSubscriber(&second, 12);
        try std.testing.expectEqual(@as(usize, 0), (try read(fd2, &buf)).len);
        try std.testing.expect(service.getJobRecord(fresh_job.command.job_id) == null);
        try std.testing.expect(fresh.getJobRecord(fresh_job.command.job_id) != null);
        try fresh.retireJobRecord(fresh_job.command.job_id);
        fresh_ep.pumpSubscriber(&fresh_conn, 13);
        try std.testing.expect(has(try read(fresh_fd, &buf), "\"removed\":true"));
        try std.testing.expect(fresh.tryReceiveCommand() == null);
    }
};

test "QA B33 endpoint lost receipt reconnect own scope refusal and tombstone" {
    try QaEndpoint.run();
}


fn qaThreadLine(fd: c_int, buf: []u8) ![]const u8 {
    const deadline = nowMs() + 5000;
    for (buf, 0..) |*byte, i| {
        if (!waitFor(fd, c.POLLIN, deadline)) return error.QaTimeout;
        if (c.recv(fd, byte, 1, c.MSG_DONTWAIT) != 1) return error.QaClosed;
        if (byte.* == '\n') return buf[0..i];
    }
    return error.QaLineTooLong;
}

fn qaThreadConnect(paths: *const Paths) !c_int {
    const fd = c.socket(c.AF_UNIX, c.SOCK_STREAM | c.SOCK_CLOEXEC, 0);
    if (fd < 0) return error.QaSocket;
    errdefer _ = c.close(fd);
    var address = paths.sockaddr();
    if (std.c.connect(fd, @ptrCast(&address), @sizeOf(c.struct_sockaddr_un)) != 0) return error.QaConnect;
    return fd;
}

test "QA B33 endpoint threaded listener admission and subscriber wake" {
    const a = std.testing.allocator;
    var template = "/tmp/rediwm_qa_b33_XXXXXX".*;
    const runtime = std.mem.span(@as([*:0]const u8, @ptrCast(c.mkdtemp(&template) orelse return error.QaMkdtemp)));
    defer _ = c.rmdir(runtime.ptr);
    var paths = try Paths.init(a, runtime, "qa");
    defer paths.deinit(a);
    defer _ = c.unlink(paths.lock);
    defer _ = c.unlink(paths.socket);
    var service: io_service.Service = .{};
    try service.init();
    defer service.deinit();
    const listen_fd = switch (claim(a, &paths, null)) {
        .instance => |fd| fd,
        else => return error.QaClaim,
    };
    var ep: Endpoint = undefined;
    try ep.start(a, listen_fd, paths.socket, &service);
    defer ep.deinit();
    const first = try qaThreadConnect(&paths);
    var first_open = true;
    defer if (first_open) { _ = c.close(first); };
    const other = try qaThreadConnect(&paths);
    defer _ = c.close(other);
    var buf: [16384]u8 = undefined;
    for ([_]c_int{first, other}) |fd| {
        try QaEndpoint.send(fd, QaEndpoint.subscribe);
        try std.testing.expect(wire.isOk(a, try qaThreadLine(fd, &buf), "s1"));
        try std.testing.expect(QaEndpoint.has(try qaThreadLine(fd, &buf), "\"jobs\":[]"));
    }
    try QaEndpoint.send(first, QaEndpoint.submit);
    const receipt = try qaThreadLine(first, &buf);
    try std.testing.expect(QaEndpoint.has(receipt, "\"id\":\"r1\""));
    try std.testing.expect(QaEndpoint.has(receipt, "\"notification_origin\":\"desktop\""));
    var job = service.tryReceiveCommand() orelse return error.MissingAdmission;
    defer job.command.deinitPayload();
    try QaEndpoint.record(&service, job);
    try std.testing.expect(QaEndpoint.has(try qaThreadLine(first, &buf), "\"state\":\"running\""));
    _ = c.close(first);
    first_open = false;
    // Wait for actual endpoint close, not a guessed scheduling delay.
    const deadline = nowMs() + 5000;
    while (ep.holdsSubmitters()) {
        if (nowMs() >= deadline) return error.QaTimeout;
        _ = c.poll(null, 0, 10);
    }
    const next = try qaThreadConnect(&paths);
    defer _ = c.close(next);
    try QaEndpoint.send(next, QaEndpoint.subscribe);
    try std.testing.expect(wire.isOk(a, try qaThreadLine(next, &buf), "s1"));
    try std.testing.expect(QaEndpoint.has(try qaThreadLine(next, &buf), "\"jobs\":[]"));
    try QaEndpoint.send(next, QaEndpoint.submit);
    try std.testing.expect(QaEndpoint.has(try qaThreadLine(next, &buf), "\"notification_origin\":\"desktop\""));
    var second = service.tryReceiveCommand() orelse return error.MissingAdmission;
    defer second.command.deinitPayload();
    try std.testing.expect(job.window_id != second.window_id);
    try std.testing.expect(job.command.job_id != second.command.job_id);
    try QaEndpoint.record(&service, second);
    try std.testing.expect(QaEndpoint.has(try qaThreadLine(next, &buf), "\"state\":\"running\""));
    try service.retireJobRecord(job.command.job_id);
    try service.retireJobRecord(second.command.job_id);
    try std.testing.expect(QaEndpoint.has(try qaThreadLine(next, &buf), "\"removed\":true"));
    // The unrelated subscriber must receive no job event before its reply.
    try QaEndpoint.send(other, "{\"version\":1,\"id\":\"ping\",\"command\":\"Hello\"}\n");
    try std.testing.expect(wire.isOk(a, try qaThreadLine(other, &buf), "ping"));
    try std.testing.expect(service.tryReceiveCommand() == null);
}
