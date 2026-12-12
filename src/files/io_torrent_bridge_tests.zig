const std = @import("std");
const c = @import("c");
const io_service = @import("io_service.zig");
const torrents = @import("torrents.zig");
const bridge_mod = @import("io_torrent_bridge.zig");

const base = io_service.torrent_job_base;

fn transfer(comptime id: []const u8, comptime flags: []const u8, comptime failure: []const u8) []const u8 {
    return "{\"id\":\"" ++ id ++ "\",\"name\":\"" ++ id ++ ".iso\",\"destination\":\"/d\",\"download_directory\":\"/home/u/Downloads\",\"storage\":\"/s\"," ++
        "\"progress\":0,\"download_rate\":2048,\"upload_rate\":512,\"total\":1000,\"done\":250,\"uploaded\":300,\"ratio\":1,\"limit\":1048576,\"error\":\"" ++ failure ++ "\",\"files\":[]," ++ flags ++ "}";
}

const downloading = "\"pending\":false,\"metadata\":true,\"paused\":false,\"finished\":false,\"published\":false";
const publishing = "\"pending\":false,\"metadata\":true,\"paused\":true,\"finished\":true,\"published\":false";
const published = "\"pending\":false,\"metadata\":true,\"paused\":true,\"finished\":true,\"published\":true";

fn feed(bridge: *bridge_mod.Bridge, json: []const u8, now: i64) !void {
    if (bridge.client.snapshot) |*s| s.deinit();
    bridge.client.snapshot = try std.json.parseFromSlice(torrents.Snapshot, std.heap.c_allocator, json, .{ .allocate = .alloc_always, .ignore_unknown_fields = true });
    bridge.mirror(now);
}

test "downloads mirror into the job table and leave it as they stop" {
    var service: io_service.Service = .{};
    try service.init();
    defer service.deinit();
    var bridge: bridge_mod.Bridge = .{ .service = &service };
    defer if (bridge.client.snapshot) |*s| s.deinit();

    const running = comptime transfer("a", downloading, "");
    const choosing = comptime transfer("b", "\"pending\":true,\"metadata\":true,\"paused\":true,\"finished\":false,\"published\":false", "");
    const old = comptime transfer("c", published, "");
    try feed(&bridge, "{\"transfers\":[" ++ running ++ "," ++ choosing ++ "," ++ old ++ "]}", 1000);
    const a = service.getJobRecord(base).?;
    try std.testing.expectEqual(io_service.JobState.running, a.state);
    try std.testing.expectEqual(io_service.JobKind.download, a.kind);
    try std.testing.expectEqualStrings("a.iso", a.label());
    try std.testing.expectEqualStrings("/home/u/Downloads", a.destination());
    try std.testing.expectEqual(@as(u64, 2048), a.rate_bytes_per_second);
    try std.testing.expectEqual(@as(u64, 300), a.uploaded_bytes);
    const b = service.getJobRecord(base + 1).?;
    try std.testing.expect(b.choose_files and b.state == .queued);
    // Stopped before this process saw it: not a job.
    try std.testing.expect(service.getJobRecord(base + 2) == null);

    const seeding = comptime transfer("a", "\"pending\":false,\"metadata\":true,\"paused\":false,\"finished\":true,\"published\":true", "");
    try feed(&bridge, "{\"transfers\":[" ++ seeding ++ "," ++ old ++ "]}", 2000);
    const s = service.getJobRecord(base).?;
    try std.testing.expectEqual(io_service.JobState.seeding, s.state);
    try std.testing.expectEqual(@as(u64, 512), s.rate_bytes_per_second);
    // Removed from the helper: gone.
    try std.testing.expect(service.getJobRecord(base + 1) == null);

    const stopped = comptime transfer("a", published, "");
    try feed(&bridge, "{\"transfers\":[" ++ stopped ++ "," ++ old ++ "]}", 3000);
    try std.testing.expect(service.getJobRecord(base) == null);
    try std.testing.expect(!bridge.active());
}

test "download controls go to the bridge, not the coordinator" {
    var service: io_service.Service = .{};
    try service.init();
    defer service.deinit();
    var record: io_service.JobRecord = .{ .id = base + 7, .kind = .download, .state = .failed };
    record.setLabel("x");
    try service.createJobRecord(record, false);
    // A failed download can still be removed.
    try service.sendControl(.cancel, base + 7);
    try std.testing.expect(!service.hasQueuedCommands());
    const control = service.takeTorrentControl().?;
    try std.testing.expectEqual(io_service.TorrentControlKind.remove_keep, control.control);
    try std.testing.expectEqual(base + 7, control.job_id);
    try std.testing.expect(service.takeTorrentControl() == null);
}

test "torrent-specific controls reject ordinary file jobs" {
    var service: io_service.Service = .{};
    try service.init();
    defer service.deinit();

    var record: io_service.JobRecord = .{
        .id = 7,
        .kind = .copy,
        .state = .running,
    };
    record.setLabel("ordinary copy");
    try service.createJobRecord(record, false);

    try std.testing.expectError(
        error.InvalidJobKind,
        service.sendTorrentControl(.move_to_trash, 7),
    );

    try std.testing.expect(service.takeTorrentControl() == null);
}

test "all typed torrent controls reach the bridge queue in order" {
    var service: io_service.Service = .{};
    try service.init();
    defer service.deinit();

    const job_id = base + 9;
    var record: io_service.JobRecord = .{
        .id = job_id,
        .kind = .download,
        .state = .running,
    };
    record.setLabel("typed-control.iso");
    try service.createJobRecord(record, false);

    const controls = [_]io_service.TorrentControlKind{
        .pause,
        .@"resume",
        .remove_keep,
        .move_to_trash,
        .delete_permanently,
    };

    for (controls) |expected| {
        try service.sendTorrentControl(expected, job_id);

        const queued = service.takeTorrentControl() orelse
            return error.MissingTorrentControl;
        try std.testing.expectEqual(expected, queued.control);
        try std.testing.expectEqual(job_id, queued.job_id);
    }

    try std.testing.expect(service.takeTorrentControl() == null);
}

test "bridge sends every typed torrent control with the correct helper operation" {
    var service: io_service.Service = .{};
    try service.init();
    defer service.deinit();

    var bridge: bridge_mod.Bridge = .{ .service = &service };
    defer bridge.deinit();

    // Give the bridge a real nonblocking socket so the test observes the
    // actual IPC messages rather than only inspecting its control mapping.
    var sockets: [2]c_int = undefined;
    try std.testing.expectEqual(
        @as(c_int, 0),
        c.socketpair(
            c.AF_UNIX,
            c.SOCK_SEQPACKET | c.SOCK_NONBLOCK | c.SOCK_CLOEXEC,
            0,
            &sockets,
        ),
    );
    defer _ = c.close(sockets[1]);
    bridge.client.fd = sockets[0];

    // Mirror a transfer first so the bridge has a job-to-transfer association.
    const running = comptime transfer("bridge-transfer", downloading, "");
    try feed(
        &bridge,
        "{\"transfers\":[" ++ running ++ "]}",
        1000,
    );

    const job_id = base;
    try std.testing.expectEqualStrings(
        "bridge-transfer",
        bridge.transferOf(job_id).?,
    );

    const cases = [_]struct {
        control: io_service.TorrentControlKind,
        operation: []const u8,
    }{
        .{ .control = .pause, .operation = "pause" },
        .{ .control = .@"resume", .operation = "resume" },
        .{ .control = .remove_keep, .operation = "remove" },
        .{ .control = .move_to_trash, .operation = "delete_trash" },
        .{ .control = .delete_permanently, .operation = "delete_permanent" },
    };

    var buffer: [1024]u8 = undefined;
    for (cases) |case| {
        try service.sendTorrentControl(case.control, job_id);
        bridge.step(2000);

        const received = c.recv(sockets[1], &buffer, buffer.len, c.MSG_DONTWAIT);
        try std.testing.expect(received > 0);

        const expected = try std.fmt.allocPrint(
            std.testing.allocator,
            "{{\"op\":\"{s}\",\"id\":\"bridge-transfer\"}}",
            .{case.operation},
        );
        defer std.testing.allocator.free(expected);

        try std.testing.expectEqualStrings(
            expected,
            buffer[0..@intCast(received)],
        );
    }

    try std.testing.expect(service.takeTorrentControl() == null);

    // The pause before publication must not retire the job or let Files
    // exit before a destination collision can be reported and retried.
    const moving = comptime transfer("bridge-transfer", publishing, "");
    try feed(&bridge, "{\"transfers\":[" ++ moving ++ "]}", 3000);
    try std.testing.expect(bridge.active());
    try std.testing.expectEqual(io_service.JobState.finalizing, service.getJobRecord(job_id).?.state);
    const failed = comptime transfer("bridge-transfer", publishing, "Destination already exists");
    try feed(&bridge, "{\"transfers\":[" ++ failed ++ "]}", 4000);
    const record = service.getJobRecord(job_id).?;
    try std.testing.expect(record.state == .failed and record.retryable and bridge.active());
    try service.sendControl(.@"resume", job_id);
    bridge.step(4000);
    const received = c.recv(sockets[1], &buffer, buffer.len, c.MSG_DONTWAIT);
    try std.testing.expect(received > 0);
    try std.testing.expectEqualStrings("{\"op\":\"resume\",\"id\":\"bridge-transfer\"}", buffer[0..@intCast(received)]);
    try feed(&bridge, "{\"transfers\":[" ++ moving ++ "]}", 5000);
    try std.testing.expectEqual(0, service.getJobRecord(job_id).?.download_error_len);
    const done = comptime transfer("bridge-transfer", published, "");
    try feed(&bridge, "{\"transfers\":[" ++ done ++ "]}", 6000);
    try std.testing.expect(!bridge.active() and service.getJobRecord(job_id) == null);
}
