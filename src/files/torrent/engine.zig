//! bridge.h with slices, owned memory and Zig errors.

const std = @import("std");
const c = @import("bridge");
const Allocator = std.mem.Allocator;

pub const Error = error{ Refused, OutOfMemory };
pub const Alert = c.TorrentAlert;
pub const skip: u8 = c.TORRENT_FILE_SKIP;
pub const wanted: u8 = c.TORRENT_FILE_WANTED;

/// Why something was refused, in the words the user reads.
pub const Failure = struct {
    reason: c.TorrentError = .{ .text = @splat(0) },

    pub fn refuse(self: *Failure, reason: []const u8) error{Refused} {
        const n = @min(reason.len, self.reason.text.len - 1);
        @memcpy(self.reason.text[0..n], reason[0..n]);
        self.reason.text[n] = 0;
        return error.Refused;
    }

    pub fn text(self: *const Failure) []const u8 {
        return std.mem.sliceTo(&self.reason.text, 0);
    }

    /// The words for `err`, which this failure may or may not have caused.
    pub fn describe(self: *const Failure, err: Error) []const u8 {
        return switch (err) {
            error.Refused => self.text(),
            error.OutOfMemory => "Out of memory",
        };
    }

    fn check(self: *Failure, result: c_int) error{Refused}!void {
        _ = self;
        if (result != 0) return error.Refused;
    }
};

pub fn errorText(reason: *const c.TorrentError) []const u8 {
    return std.mem.sliceTo(&reason.text, 0);
}

fn copyId(arena: Allocator, id: *const c.TorrentId) ![]const u8 {
    return arena.dupe(u8, std.mem.sliceTo(&id.text, 0));
}

pub const File = struct { path: []const u8, size: i64, pad: bool, symlink: bool };

pub const Info = struct {
    info: *c.TorrentInfo,

    pub fn load(path: [:0]const u8, failure: *Failure) Error!Info {
        var info: ?*c.TorrentInfo = null;
        try failure.check(c.torrent_info_load(path, &info, &failure.reason));
        return .{ .info = info.? };
    }

    pub fn deinit(self: Info) void {
        c.torrent_info_free(self.info);
    }

    pub fn id(self: Info, arena: Allocator, failure: *Failure) Error![]const u8 {
        var result: c.TorrentId = undefined;
        try failure.check(c.torrent_info_id(self.info, &result, &failure.reason));
        return copyId(arena, &result);
    }

    pub fn name(self: Info, arena: Allocator) Error![]const u8 {
        const buffer = try arena.alloc(u8, c.torrent_info_name(self.info, null, 0) + 1);
        _ = c.torrent_info_name(self.info, buffer.ptr, buffer.len);
        return buffer[0 .. buffer.len - 1];
    }

    pub fn fileCount(self: Info) usize {
        return @intCast(c.torrent_info_file_count(self.info));
    }

    pub fn file(self: Info, arena: Allocator, index: usize, failure: *Failure) Error!File {
        var result: c.TorrentFile = undefined;
        var short: [512]u8 = undefined;
        try failure.check(c.torrent_info_file(self.info, @intCast(index), &result, &short, short.len, &failure.reason));
        const path = try arena.alloc(u8, result.path_length + 1);
        if (path.len <= short.len) {
            @memcpy(path, short[0..path.len]);
        } else try failure.check(c.torrent_info_file(self.info, @intCast(index), &result, path.ptr, path.len, &failure.reason));
        return .{ .path = path[0 .. path.len - 1], .size = result.size, .pad = result.pad, .symlink = result.symlink };
    }
};

pub const Params = struct {
    params: *c.TorrentParams,

    pub const paused = c.TORRENT_PAUSED;
    pub const upload_mode = c.TORRENT_UPLOAD_MODE;
    pub const auto_managed = c.TORRENT_AUTO_MANAGED;
    pub const duplicate_is_error = c.TORRENT_DUPLICATE_IS_ERROR;

    pub fn fromInfo(source: Info, failure: *Failure) Error!Params {
        var params: ?*c.TorrentParams = null;
        try failure.check(c.torrent_params_from_info(source.info, &params, &failure.reason));
        return .{ .params = params.? };
    }

    pub fn fromMagnet(uri: [:0]const u8, failure: *Failure) Error!Params {
        var params: ?*c.TorrentParams = null;
        try failure.check(c.torrent_params_from_magnet(uri, &params, &failure.reason));
        return .{ .params = params.? };
    }

    pub fn fromResumeData(data: []const u8, failure: *Failure) Error!Params {
        var params: ?*c.TorrentParams = null;
        try failure.check(c.torrent_params_from_resume_data(data.ptr, data.len, &params, &failure.reason));
        return .{ .params = params.? };
    }

    pub fn deinit(self: Params) void {
        c.torrent_params_free(self.params);
    }

    pub fn id(self: Params, arena: Allocator, failure: *Failure) Error![]const u8 {
        var result: c.TorrentId = undefined;
        try failure.check(c.torrent_params_id(self.params, &result, &failure.reason));
        return copyId(arena, &result);
    }

    /// The file list, if it is known. The caller frees it.
    pub fn info(self: Params, failure: *Failure) Error!?Info {
        var result: ?*c.TorrentInfo = null;
        try failure.check(c.torrent_params_info(self.params, &result, &failure.reason));
        return if (result) |found| .{ .info = found } else null;
    }

    pub fn savePath(self: Params, arena: Allocator) Error![:0]const u8 {
        const buffer = try arena.allocSentinel(u8, c.torrent_params_save_path(self.params, null, 0), 0);
        _ = c.torrent_params_save_path(self.params, buffer.ptr, buffer.len + 1);
        return buffer;
    }

    pub fn setSavePath(self: Params, path: [:0]const u8, failure: *Failure) Error!void {
        try failure.check(c.torrent_params_set_save_path(self.params, path, &failure.reason));
    }

    pub fn setFlags(self: Params, flags: u32, on: bool) void {
        c.torrent_params_set_flags(self.params, if (on) flags else 0, flags);
    }

    pub fn setPriorities(self: Params, priorities: []const u8, failure: *Failure) Error!void {
        try failure.check(c.torrent_params_set_priorities(self.params, priorities.ptr, priorities.len, &failure.reason));
    }
};

pub const Status = struct {
    values: c.TorrentStatus = std.mem.zeroes(c.TorrentStatus),
    name: []const u8 = "",
    save_path: []const u8 = "",

    /// Finished, and known to be. While it checks what is on the disk, libtorrent
    /// can call a torrent finished before it has looked, and does not always
    /// confirm a pause then with the alert that publishing waits for.
    pub fn finished(self: *const Status) bool {
        return self.values.finished and !self.values.checking;
    }

    pub fn failed(self: *const Status) bool {
        return self.values.failed;
    }

    pub fn dupe(self: Status, gpa: Allocator) Error!Status {
        const name = try gpa.dupe(u8, self.name);
        errdefer gpa.free(name);
        return .{ .values = self.values, .name = name, .save_path = try gpa.dupe(u8, self.save_path) };
    }

    pub fn deinit(self: Status, gpa: Allocator) void {
        gpa.free(self.name);
        gpa.free(self.save_path);
    }
};

/// A torrent in a session.
pub const Torrent = struct {
    handle: *c.TorrentHandle,

    pub fn deinit(self: Torrent) void {
        c.torrent_handle_free(self.handle);
    }

    pub fn valid(self: Torrent) bool {
        return c.torrent_handle_valid(self.handle);
    }

    pub fn is(self: Torrent, other: *const c.TorrentHandle) bool {
        return c.torrent_handle_equal(self.handle, other);
    }

    /// Without the name and the path.
    pub fn values(self: Torrent, failure: *Failure) Error!c.TorrentStatus {
        var result: c.TorrentStatus = undefined;
        try failure.check(c.torrent_handle_status(self.handle, &result, null, 0, null, 0, &failure.reason));
        return result;
    }

    pub fn status(self: Torrent, arena: Allocator, failure: *Failure) Error!Status {
        var name = try arena.allocSentinel(u8, 255, 0);
        var path = try arena.allocSentinel(u8, 1023, 0);
        while (true) {
            var result: c.TorrentStatus = undefined;
            try failure.check(c.torrent_handle_status(self.handle, &result, name.ptr, name.len + 1, path.ptr, path.len + 1, &failure.reason));
            if (result.name_length <= name.len and result.save_path_length <= path.len)
                return .{ .values = result, .name = name[0..result.name_length], .save_path = path[0..result.save_path_length] };
            name = try arena.allocSentinel(u8, @max(name.len, result.name_length), 0);
            path = try arena.allocSentinel(u8, @max(path.len, result.save_path_length), 0);
        }
    }

    /// The file list, if it is known. The caller frees it.
    pub fn info(self: Torrent, failure: *Failure) Error!?Info {
        var result: ?*c.TorrentInfo = null;
        try failure.check(c.torrent_handle_info(self.handle, &result, &failure.reason));
        return if (result) |found| .{ .info = found } else null;
    }

    /// Bytes done of each file, padding included; empty without a file list.
    pub fn progress(self: Torrent, allocator: Allocator, failure: *Failure) Error![]i64 {
        return self.all(i64, c.torrent_handle_file_progress, allocator, failure);
    }

    pub fn priorities(self: Torrent, allocator: Allocator, failure: *Failure) Error![]u8 {
        return self.all(u8, c.torrent_handle_priorities, allocator, failure);
    }

    fn all(self: Torrent, comptime T: type, comptime get: anytype, allocator: Allocator, failure: *Failure) Error![]T {
        var result = try allocator.alloc(T, 0);
        errdefer allocator.free(result);
        while (true) {
            var count: usize = 0;
            try failure.check(get(self.handle, result.ptr, result.len, &count, &failure.reason));
            if (count == result.len) return result;
            const larger = try allocator.alloc(T, count);
            allocator.free(result);
            result = larger;
        }
    }

    pub fn needsSave(self: Torrent, failure: *Failure) Error!bool {
        var result = false;
        try failure.check(c.torrent_handle_needs_save(self.handle, &result, &failure.reason));
        return result;
    }

    pub fn pause(self: Torrent, failure: *Failure) Error!void {
        try failure.check(c.torrent_handle_pause(self.handle, &failure.reason));
    }

    /// Writes what is in memory to the files; an alert says when that is done.
    pub fn flush(self: Torrent, failure: *Failure) Error!void {
        try failure.check(c.torrent_handle_flush(self.handle, &failure.reason));
    }

    pub fn unpause(self: Torrent, failure: *Failure) Error!void {
        try failure.check(c.torrent_handle_resume(self.handle, &failure.reason));
    }

    pub fn setPriorities(self: Torrent, chosen: []const u8, failure: *Failure) Error!void {
        try failure.check(c.torrent_handle_set_priorities(self.handle, chosen.ptr, chosen.len, &failure.reason));
    }

    pub fn setUploadMode(self: Torrent, enabled: bool, failure: *Failure) Error!void {
        try failure.check(c.torrent_handle_set_upload_mode(self.handle, enabled, &failure.reason));
    }

    pub fn setUploadLimit(self: Torrent, bytes_per_second: i32, failure: *Failure) Error!void {
        try failure.check(c.torrent_handle_set_upload_limit(self.handle, bytes_per_second, &failure.reason));
    }

    pub fn clearError(self: Torrent, failure: *Failure) Error!void {
        try failure.check(c.torrent_handle_clear_error(self.handle, &failure.reason));
    }

    pub fn clearPeers(self: Torrent, failure: *Failure) Error!void {
        try failure.check(c.torrent_handle_clear_peers(self.handle, &failure.reason));
    }

    pub fn reannounce(self: Torrent, failure: *Failure) Error!void {
        try failure.check(c.torrent_handle_reannounce(self.handle, &failure.reason));
    }

    pub fn requestSave(self: Torrent, failure: *Failure) Error!void {
        try failure.check(c.torrent_handle_request_save(self.handle, &failure.reason));
    }

    pub fn setMoved(self: Torrent, path: [:0]const u8, failure: *Failure) Error!void {
        try failure.check(c.torrent_handle_set_moved(self.handle, path, &failure.reason));
    }
};

pub const Session = struct {
    session: *c.TorrentSession,

    /// `wake` is a nonblocking eventfd that stays open until `close`.
    pub fn open(wake: std.posix.fd_t, failure: *Failure) Error!Session {
        var session: ?*c.TorrentSession = null;
        try failure.check(c.torrent_session_open(wake, &session, &failure.reason));
        return .{ .session = session.? };
    }

    pub fn close(self: Session) void {
        c.torrent_session_close(self.session);
    }

    pub fn add(self: Session, params: Params, failure: *Failure) Error!Torrent {
        var handle: ?*c.TorrentHandle = null;
        try failure.check(c.torrent_session_add(self.session, params.params, &handle, &failure.reason));
        return .{ .handle = handle.? };
    }

    /// Keeps the downloaded files.
    pub fn remove(self: Session, torrent: Torrent, failure: *Failure) Error!void {
        try failure.check(c.torrent_session_remove(self.session, torrent.handle, &failure.reason));
    }

    pub fn takeAlerts(self: Session, failure: *Failure) Error!usize {
        var count: usize = 0;
        try failure.check(c.torrent_session_take_alerts(self.session, &count, &failure.reason));
        return count;
    }

    /// Lasts until the next call.
    pub fn alert(self: Session, index: usize, failure: *Failure) Error!Alert {
        var result: Alert = undefined;
        try failure.check(c.torrent_session_alert(self.session, index, &result, &failure.reason));
        return result;
    }
};

pub const Kind = enum(c.TorrentAlertKind) {
    paused = c.TORRENT_ALERT_PAUSED,
    flushed = c.TORRENT_ALERT_FLUSHED,
    removed = c.TORRENT_ALERT_REMOVED,
    resume_data = c.TORRENT_ALERT_RESUME_DATA,
    resume_data_failed = c.TORRENT_ALERT_RESUME_DATA_FAILED,
    file_error = c.TORRENT_ALERT_FILE_ERROR,
    torrent_error = c.TORRENT_ALERT_TORRENT_ERROR,
    priorities = c.TORRENT_ALERT_PRIORITIES,
    metadata = c.TORRENT_ALERT_METADATA,
    moved = c.TORRENT_ALERT_MOVED,
    move_failed = c.TORRENT_ALERT_MOVE_FAILED,
    _,
};
