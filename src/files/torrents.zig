//! Bounded, nonblocking client for the per-user transfer helper.
const std = @import("std");
const tr = @import("i18n").tr;
const c = @import("c");
const platform = @import("platform");
pub const File = struct { index: usize, path: []const u8, size: i64 };
pub const Transfer = struct {
    source: []const u8 = "",
    download_directory: []const u8 = "",
    peers: i32 = 0,
    known_peers: i32 = 0,
    seeds: i32 = 0,
    id: []const u8,
    name: []const u8,
    destination: []const u8,
    storage: []const u8,
    pending: bool,
    metadata: bool,
    paused: bool,
    /// Older helpers can only resume downloads that have already started.
    can_resume: ?bool = null,
    deletion_phase: []const u8 = "none",
    finished: bool,
    published: bool,
    progress: i32,
    download_rate: i64,
    upload_rate: i64,
    total: i64,
    done: i64,
    /// Everything shared since it was added, for the share ratio.
    uploaded: i64 = 0,
    ratio: i32,
    limit: i32,
    @"error": []const u8,
    files: []const File,

    pub fn canResume(self: Transfer) bool {
        return std.mem.eql(u8, self.deletion_phase, "none") and (self.can_resume orelse !self.pending);
    }

    pub fn toggle(self: Transfer) enum { choose, pause, @"resume", disabled } {
        if (self.pending and self.@"error".len == 0 and std.mem.eql(u8, self.deletion_phase, "none")) return .choose;
        if (!self.canResume()) return .disabled;
        return if (self.paused or self.@"error".len > 0) .@"resume" else .pause;
    }
};
/// One file of a torrent as `inspect` and `files` list it.
pub const Entry = struct {
    index: usize,
    path: []const u8,
    size: i64,
    /// Bytes downloaded, by whole pieces.
    done: i64 = 0,
    /// Chosen to download (a started download only).
    wanted: bool = false,
};
/// A torrent's file list: of a torrent file looked into (`inspect`, `id` is
/// what the transfer would be), or of a transfer (`files`).
pub const Listing = struct {
    id: []const u8,
    source: []const u8 = "",
    name: []const u8 = "",
    metadata: bool = true,
    files: []const Entry = &.{},
};
/// What the helper sends: a snapshot for everyone (`transfers`), an error,
/// or the reply to this connection's `inspect` or `files`.
pub const Snapshot = struct {
    transfers: ?[]const Transfer = null,
    @"error": []const u8 = "",
    inspect: ?Listing = null,
    detail: ?Listing = null,
};
pub const Client = struct {
    rows_changed: bool = false,
    /// Bumped with every snapshot taken in.
    generation: u64 = 0,
    fd: c_int = -1,
    snapshot: ?std.json.Parsed(Snapshot) = null,
    /// The latest `inspect` or `files` reply.
    reply: ?std.json.Parsed(Snapshot) = null,
    /// Bumped with every reply, and every error.
    reply_generation: u64 = 0,
    error_generation: u64 = 0,
    retry_at: ?i64 = null,
    attempts: u8 = 0,
    error_buf: [256]u8 = @splat(0),
    pub fn deinit(self: *Client) void {
        if (self.fd >= 0) _ = c.close(self.fd);
        if (self.snapshot) |*snapshot| snapshot.deinit();
        if (self.reply) |*reply| reply.deinit();
    }
    pub fn items(self: *const Client) []const Transfer {
        return if (self.snapshot) |snapshot| snapshot.value.transfers orelse &.{} else &.{};
    }
    /// The latest reply, an `inspect` or a `files` one.
    pub fn listing(self: *const Client) ?Listing {
        const reply = self.reply orelse return null;
        return reply.value.inspect orelse reply.value.detail;
    }
    pub fn message(self: *const Client) []const u8 {
        return std.mem.sliceTo(&self.error_buf, 0);
    }
    pub fn fail(self: *Client, msg: []const u8) void {
        const length = @min(msg.len, self.error_buf.len - 1);
        @memcpy(self.error_buf[0..length], msg[0..length]);
        self.error_buf[length] = 0;
    }
    pub fn connect(self: *Client, runtime: []const u8) bool {
        var address: c.struct_sockaddr_un = std.mem.zeroes(c.struct_sockaddr_un);
        address.sun_family = c.AF_UNIX;
        _ = std.fmt.bufPrintSentinel(@ptrCast(&address.sun_path), "{s}/files-transfers.sock", .{runtime}, 0) catch return false;
        const fd = c.socket(c.AF_UNIX, c.SOCK_SEQPACKET | c.SOCK_NONBLOCK | c.SOCK_CLOEXEC, 0);
        if (fd < 0) return false;
        if (std.c.connect(fd, @ptrCast(&address), @sizeOf(@TypeOf(address))) != 0) {
            _ = c.close(fd);
            return false;
        }
        const same_user = if (platform.peer.of(fd)) |peer| peer.uid == c.getuid() else false;
        if (!same_user) {
            _ = c.close(fd);
            return false;
        }
        self.fd = fd;
        self.retry_at = null;
        self.error_buf[0] = 0;
        return true;
    }
    pub fn send(self: *Client, value: anytype) bool {
        if (self.fd < 0) {
            self.fail(tr("Downloads are not reachable right now. Try again in a moment."));
            return false;
        }
        const bytes = std.json.Stringify.valueAlloc(std.heap.c_allocator, value, .{}) catch return false;
        defer std.heap.c_allocator.free(bytes);
        if (bytes.len > 192 * 1024 or c.send(self.fd, bytes.ptr, bytes.len, c.MSG_DONTWAIT | c.MSG_NOSIGNAL) != @as(isize, @intCast(bytes.len))) {
            self.fail(tr("Transfer request could not be sent. Please retry."));
            return false;
        }
        self.error_buf[0] = 0;
        return true;
    }
    pub fn drain(self: *Client) void {
        var buffer: [192 * 1024]u8 = undefined;
        // Bounded per loop so a busy session cannot starve Wayland input.
        for (0..8) |_| {
            const got = c.recv(self.fd, &buffer, buffer.len, c.MSG_DONTWAIT | c.MSG_TRUNC);
            if (got < 0 and std.posix.errno(got) == .AGAIN) return;
            if (got <= 0 or got >= buffer.len) {
                _ = c.close(self.fd);
                self.fd = -1;
                self.fail(tr("Downloads stopped answering. Open the folder again to reconnect."));
                return;
            }
            const next = std.json.parseFromSlice(Snapshot, std.heap.c_allocator, buffer[0..@intCast(got)], .{ .allocate = .alloc_always, .ignore_unknown_fields = true, .max_value_len = 16384 }) catch {
                self.fail(tr("Invalid transfer update"));
                return;
            };
            if (next.value.@"error".len > 0) {
                self.fail(next.value.@"error");
                self.error_generation +%= 1;
                next.deinit();
                continue;
            }
            if (next.value.inspect orelse next.value.detail) |list| {
                var fine = list.id.len <= 64 and list.files.len <= 512;
                for (list.files) |file| fine = fine and file.index < 512;
                if (!fine) {
                    next.deinit();
                    self.fail(tr("Invalid transfer metadata"));
                    self.error_generation +%= 1;
                    return;
                }
                if (self.reply) |*old| old.deinit();
                self.reply = next;
                self.reply_generation +%= 1;
                continue;
            }
            const transfers = next.value.transfers orelse {
                next.deinit();
                continue;
            };
            var valid = transfers.len <= 64;
            for (transfers) |transfer| {
                valid = valid and transfer.id.len <= 64 and transfer.files.len <= 512;
                for (transfer.files) |file| valid = valid and file.index < 512;
            }
            if (!valid) {
                next.deinit();
                self.fail(tr("Invalid transfer metadata"));
                return;
            }
            self.rows_changed = self.rows_changed or !sameRows(self.items(), transfers);
            if (self.snapshot) |*old| old.deinit();
            self.snapshot = next;
            self.generation +%= 1;
        }
    }
};

fn sameRows(first: []const Transfer, second: []const Transfer) bool {
    if (first.len != second.len) return false;
    for (first, second) |old, next| {
        if (old.published != next.published or !std.mem.eql(u8, old.id, next.id) or
            !std.mem.eql(u8, old.name, next.name) or !std.mem.eql(u8, old.source, next.source) or
            !std.mem.eql(u8, old.download_directory, next.download_directory) or
            !std.mem.eql(u8, old.destination, next.destination) or !std.mem.eql(u8, old.storage, next.storage)) return false;
    }
    return true;
}

pub fn etaSeconds(transfer: Transfer) ?i64 {
    if (transfer.pending or transfer.@"error".len > 0) return null;
    if (transfer.finished) return 0;
    if (transfer.paused or transfer.download_rate <= 0 or transfer.total <= 0) return null;
    const remaining = transfer.total -| @max(0, transfer.done);
    if (remaining <= 0) return 0;
    return @divTrunc(remaining - 1, transfer.download_rate) + 1;
}
