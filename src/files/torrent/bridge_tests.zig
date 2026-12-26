//! The bridge against the real libtorrent, on loopback only: build/apps.zig
//! links tests/torrent_network.c into this program.

const std = @import("std");
const c = @import("bridge");
const testing = std.testing;
const io = testing.io;

const piece_length = 16 * 1024;
// One piece each: libtorrent counts a shared piece for both files.
const wanted_data: [piece_length]u8 = @splat('w');
const skipped_data = "This one is not.\n";

fn check(result: c_int, failure: *const c.TorrentError) !void {
    if (result == 0) return;
    std.debug.print("bridge: {s}\n", .{std.mem.sliceTo(&failure.text, 0)});
    return error.BridgeFailed;
}

fn expectFailure(result: c_int, failure: *const c.TorrentError) !void {
    try testing.expectEqual(-1, result);
    try testing.expect(std.mem.sliceTo(&failure.text, 0).len > 0);
}

/// A torrent of two files in the folder "bundle". One name is not ASCII, which
/// libtorrent 2.0 writes correctly only with a locale.
fn writeTorrent(dir: std.Io.Dir) !void {
    var pieces: [40]u8 = undefined;
    std.crypto.hash.Sha1.hash(&wanted_data, pieces[0..20], .{});
    std.crypto.hash.Sha1.hash(skipped_data, pieces[20..40], .{});
    var buffer: [1024]u8 = undefined;
    const torrent = try std.fmt.bufPrint(&buffer, "d4:infod5:filesl" ++
        "d6:lengthi{d}e4:pathl12:wanted.t\u{e9}xtee" ++
        "d6:lengthi{d}e4:pathl11:skipped.txteee" ++
        "4:name6:bundle12:piece lengthi{d}e6:pieces40:{s}ee", .{ wanted_data.len, skipped_data.len, piece_length, &pieces });
    try dir.writeFile(io, .{ .sub_path = "bundle.torrent", .data = torrent });
}

fn load(path: [:0]const u8) !*c.TorrentInfo {
    var info: ?*c.TorrentInfo = null;
    var failure: c.TorrentError = undefined;
    try check(c.torrent_info_load(path, &info, &failure), &failure);
    return info.?;
}

const Session = struct {
    session: *c.TorrentSession,
    wake: std.posix.fd_t,

    fn open() !Session {
        const wake = std.c.eventfd(0, std.os.linux.EFD.NONBLOCK | std.os.linux.EFD.CLOEXEC);
        if (wake < 0) return error.EventFd;
        var session: ?*c.TorrentSession = null;
        var failure: c.TorrentError = undefined;
        try check(c.torrent_session_open(wake, &session, &failure), &failure);
        return .{ .session = session.?, .wake = wake };
    }

    fn close(self: Session) void {
        c.torrent_session_close(self.session);
        _ = std.c.close(self.wake);
    }

    /// Waits, through the eventfd, for an alert about `handle`.
    fn expect(self: Session, kind: c.TorrentAlertKind, handle: *const c.TorrentHandle) !c.TorrentAlert {
        var rounds: usize = 0;
        while (rounds < 500) : (rounds += 1) {
            var fds = [_]std.posix.pollfd{.{ .fd = self.wake, .events = std.posix.POLL.IN, .revents = 0 }};
            if (try std.posix.poll(&fds, 10_000) == 0) return error.NoAlert;
            var value: u64 = 0;
            _ = std.c.read(self.wake, std.mem.asBytes(&value), 8);
            var failure: c.TorrentError = undefined;
            var count: usize = 0;
            try check(c.torrent_session_take_alerts(self.session, &count, &failure), &failure);
            for (0..count) |index| {
                var alert: c.TorrentAlert = undefined;
                try check(c.torrent_session_alert(self.session, index, &alert, &failure), &failure);
                if (alert.kind != kind) continue;
                const torrent = alert.torrent orelse return error.AlertWithoutTorrent;
                if (c.torrent_handle_equal(torrent, handle)) return alert;
            }
            // Past the last one there is nothing.
            var alert: c.TorrentAlert = undefined;
            try expectFailure(c.torrent_session_alert(self.session, count, &alert, &failure), &failure);
        }
        return error.NoAlert;
    }
};

const Status = struct { status: c.TorrentStatus, name: [64]u8, save_path: [std.posix.PATH_MAX]u8 };

fn statusOf(handle: *const c.TorrentHandle) !Status {
    var result: Status = undefined;
    var failure: c.TorrentError = undefined;
    try check(c.torrent_handle_status(handle, &result.status, &result.name, result.name.len, &result.save_path, result.save_path.len, &failure), &failure);
    return result;
}

test "a torrent file's names, sizes and id" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTorrent(tmp.dir);
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const path = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/bundle.torrent", .{root}, 0);
    defer testing.allocator.free(path);
    const info = try load(path);
    defer c.torrent_info_free(info);

    // The length is the whole one, also when the copy is cut.
    var short: [4]u8 = undefined;
    try testing.expectEqual(6, c.torrent_info_name(info, &short, short.len));
    try testing.expectEqualStrings("bun", std.mem.sliceTo(&short, 0));
    try testing.expectEqual(6, c.torrent_info_name(info, null, 0));

    var failure: c.TorrentError = undefined;
    var id: c.TorrentId = undefined;
    try check(c.torrent_info_id(info, &id, &failure), &failure);
    try testing.expectEqual(40, std.mem.sliceTo(&id.text, 0).len);

    try testing.expectEqual(2, c.torrent_info_file_count(info));
    var file: c.TorrentFile = undefined;
    var name: [64]u8 = undefined;
    try check(c.torrent_info_file(info, 0, &file, &name, name.len, &failure), &failure);
    try testing.expectEqualStrings("bundle/wanted.t\u{e9}xt", std.mem.sliceTo(&name, 0));
    try testing.expectEqual(std.mem.sliceTo(&name, 0).len, file.path_length);
    try testing.expectEqual(wanted_data.len, @as(usize, @intCast(file.size)));
    try testing.expect(!file.pad and !file.symlink);
    for ([_]c_int{ -1, 2 }) |index|
        try expectFailure(c.torrent_info_file(info, index, &file, null, 0, &failure), &failure);
}

test "what cannot be read says why, and gives nothing" {
    var failure: c.TorrentError = undefined;
    var info: ?*c.TorrentInfo = undefined;
    try expectFailure(c.torrent_info_load("/nonexistent.torrent", &info, &failure), &failure);
    try testing.expectEqual(null, info);
    var params: ?*c.TorrentParams = undefined;
    try expectFailure(c.torrent_params_from_magnet("magnet:?dn=nothing", &params, &failure), &failure);
    try testing.expectEqual(null, params);
    try expectFailure(c.torrent_params_from_resume_data("junk", 4, &params, &failure), &failure);
    try testing.expectEqual(null, params);
    // The reason is optional.
    try testing.expectEqual(-1, c.torrent_params_from_magnet("junk", &params, null));
    c.torrent_info_free(null);
    c.torrent_params_free(null);
    c.torrent_handle_free(null);
    c.torrent_session_close(null);
}

test "a magnet has an id before it has files" {
    const hash = "0123456789abcdef0123456789abcdef01234567";
    var failure: c.TorrentError = undefined;
    var params: ?*c.TorrentParams = null;
    try check(c.torrent_params_from_magnet("magnet:?xt=urn:btih:" ++ hash, &params, &failure), &failure);
    defer c.torrent_params_free(params);
    var id: c.TorrentId = undefined;
    try check(c.torrent_params_id(params, &id, &failure), &failure);
    try testing.expectEqualStrings(hash, std.mem.sliceTo(&id.text, 0));
    var info: ?*c.TorrentInfo = undefined;
    try check(c.torrent_params_info(params, &info, &failure), &failure);
    try testing.expectEqual(null, info);
}

test "a torrent from adding to removing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // The program does what the helper does in main().
    if (std.c.setlocale(.CTYPE, "C.UTF-8") == null) return error.SkipZigTest;
    try writeTorrent(tmp.dir);
    try tmp.dir.createDirPath(io, "T\u{e9}l\u{e9}/bundle");
    try tmp.dir.writeFile(io, .{ .sub_path = "T\u{e9}l\u{e9}/bundle/wanted.t\u{e9}xt", .data = &wanted_data });
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const torrent_path = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/bundle.torrent", .{root}, 0);
    defer testing.allocator.free(torrent_path);
    const storage = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/T\u{e9}l\u{e9}", .{root}, 0);
    defer testing.allocator.free(storage);
    const moved = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/moved", .{root}, 0);
    defer testing.allocator.free(moved);

    var failure: c.TorrentError = undefined;
    var session = try Session.open();
    var open = true;
    defer if (open) session.close();
    const info = try load(torrent_path);
    defer c.torrent_info_free(info);
    var params: ?*c.TorrentParams = null;
    try check(c.torrent_params_from_info(info, &params, &failure), &failure);
    defer c.torrent_params_free(params);
    try check(c.torrent_params_set_save_path(params, storage, &failure), &failure);
    const none = [_]u8{ c.TORRENT_FILE_SKIP, c.TORRENT_FILE_SKIP };
    try check(c.torrent_params_set_priorities(params, &none, none.len, &failure), &failure);
    const flags = c.TORRENT_PAUSED | c.TORRENT_UPLOAD_MODE | c.TORRENT_DUPLICATE_IS_ERROR;
    c.torrent_params_set_flags(params, flags, flags | c.TORRENT_AUTO_MANAGED);

    var added: ?*c.TorrentHandle = null;
    try check(c.torrent_session_add(session.session, params, &added, &failure), &failure);
    const handle = added.?;
    defer c.torrent_handle_free(handle);
    var again: ?*c.TorrentHandle = undefined;
    try expectFailure(c.torrent_session_add(session.session, params, &again, &failure), &failure);
    try testing.expectEqual(null, again);

    var now = try statusOf(handle);
    try testing.expect(now.status.paused and !now.status.failed);
    try testing.expectEqualStrings("bundle", std.mem.sliceTo(&now.name, 0));
    try testing.expectEqualStrings(storage, std.mem.sliceTo(&now.save_path, 0));
    try testing.expectEqual(storage.len, now.status.save_path_length);

    // Choose the file whose data is there already, then let it run.
    const one = [_]u8{ c.TORRENT_FILE_WANTED, c.TORRENT_FILE_SKIP };
    try check(c.torrent_handle_set_priorities(handle, &one, one.len, &failure), &failure);
    const chosen = try session.expect(c.TORRENT_ALERT_PRIORITIES, handle);
    try testing.expect(!chosen.failed);
    var priorities: [2]u8 = undefined;
    var count: usize = 0;
    try check(c.torrent_handle_priorities(handle, &priorities, priorities.len, &count, &failure), &failure);
    try testing.expectEqual(2, count);
    try testing.expectEqualSlices(u8, &one, &priorities);
    try check(c.torrent_handle_set_upload_limit(handle, 64 * 1024, &failure), &failure);
    try check(c.torrent_handle_set_upload_mode(handle, false, &failure), &failure);
    try check(c.torrent_handle_resume(handle, &failure), &failure);
    try check(c.torrent_handle_reannounce(handle, &failure), &failure);
    var rounds: usize = 0;
    while (!now.status.finished or now.status.checking or now.status.paused) : (rounds += 1) {
        if (rounds == 1000) return error.NeverFinished;
        try io.sleep(.fromMilliseconds(10), .awake);
        now = try statusOf(handle);
    }
    try testing.expectEqual(1_000_000, now.status.progress_ppm);
    try testing.expectEqual(wanted_data.len, @as(usize, @intCast(now.status.wanted_done)));
    // The count is the whole one, also when not all of them fit.
    var progress: [1]i64 = undefined;
    try check(c.torrent_handle_file_progress(handle, &progress, progress.len, &count, &failure), &failure);
    try testing.expectEqual(2, count);
    try testing.expectEqual(wanted_data.len, @as(usize, @intCast(progress[0])));

    try check(c.torrent_handle_pause(handle, &failure), &failure);
    _ = try session.expect(c.TORRENT_ALERT_PAUSED, handle);
    try check(c.torrent_handle_flush(handle, &failure), &failure);
    _ = try session.expect(c.TORRENT_ALERT_FLUSHED, handle);

    // The helper renames the folder; libtorrent only learns the new place.
    try tmp.dir.rename("T\u{e9}l\u{e9}", tmp.dir, "moved", io);
    try check(c.torrent_handle_set_moved(handle, moved, &failure), &failure);
    _ = try session.expect(c.TORRENT_ALERT_MOVED, handle);
    now = try statusOf(handle);
    try testing.expectEqualStrings(moved, std.mem.sliceTo(&now.save_path, 0));

    // What is saved brings back the same torrent, files included.
    var needs_save = false;
    try check(c.torrent_handle_needs_save(handle, &needs_save, &failure), &failure);
    try testing.expect(needs_save);
    try check(c.torrent_handle_request_save(handle, &failure), &failure);
    const saved = try session.expect(c.TORRENT_ALERT_RESUME_DATA, handle);
    var restored: ?*c.TorrentParams = null;
    try check(c.torrent_params_from_resume_data(saved.data, saved.data_size, &restored, &failure), &failure);
    defer c.torrent_params_free(restored);
    var path: [std.posix.PATH_MAX]u8 = undefined;
    try testing.expectEqual(moved.len, c.torrent_params_save_path(restored, &path, path.len));
    try testing.expectEqualStrings(moved, std.mem.sliceTo(&path, 0));
    var restored_info: ?*c.TorrentInfo = null;
    try check(c.torrent_params_info(restored, &restored_info, &failure), &failure);
    defer c.torrent_info_free(restored_info);
    var ids: [2]c.TorrentId = undefined;
    try check(c.torrent_info_id(info, &ids[0], &failure), &failure);
    try check(c.torrent_info_id(restored_info, &ids[1], &failure), &failure);
    try testing.expectEqualStrings(std.mem.sliceTo(&ids[0].text, 0), std.mem.sliceTo(&ids[1].text, 0));

    try testing.expect(c.torrent_handle_valid(handle));
    try check(c.torrent_session_remove(session.session, handle, &failure), &failure);
    _ = try session.expect(c.TORRENT_ALERT_REMOVED, handle);
    session.close();
    open = false;
    // A handle that outlives its session fails and does not crash.
    try testing.expect(!c.torrent_handle_valid(handle));
    try expectFailure(c.torrent_handle_pause(handle, &failure), &failure);
    try tmp.dir.access(io, "moved/bundle/wanted.t\u{e9}xt", .{});
}

test "a file that cannot be written is an alert with a reason" {
    // Root can write anywhere.
    if (std.c.getuid() == 0) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTorrent(tmp.dir);
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const torrent_path = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/bundle.torrent", .{root}, 0);
    defer testing.allocator.free(torrent_path);

    var failure: c.TorrentError = undefined;
    const session = try Session.open();
    defer session.close();
    const info = try load(torrent_path);
    defer c.torrent_info_free(info);
    var params: ?*c.TorrentParams = null;
    try check(c.torrent_params_from_info(info, &params, &failure), &failure);
    defer c.torrent_params_free(params);
    // A folder that is a file: the first look at the disk fails.
    try check(c.torrent_params_set_save_path(params, torrent_path, &failure), &failure);
    c.torrent_params_set_flags(params, 0, c.TORRENT_PAUSED | c.TORRENT_AUTO_MANAGED);
    var handle: ?*c.TorrentHandle = null;
    try check(c.torrent_session_add(session.session, params, &handle, &failure), &failure);
    defer c.torrent_handle_free(handle);
    const alert = try session.expect(c.TORRENT_ALERT_FILE_ERROR, handle.?);
    try testing.expect(alert.failed);
    try testing.expect(std.mem.sliceTo(&alert.@"error".text, 0).len > 0);
    try testing.expect((try statusOf(handle.?)).status.failed);
    try check(c.torrent_handle_clear_error(handle, &failure), &failure);
    try check(c.torrent_handle_clear_peers(handle, &failure), &failure);
}
