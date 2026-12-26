//! Backend-independent clipboard pipe receive and allocation lifetime.
//! Reads run on the Wayland event loop; cancellation closes the descriptor
//! and prevents delivery into a previous field or destroyed owner.
const std = @import("std");
const wl = @import("wayland").server.wl;
pub const max_text_bytes = @import("clipboard_formats.zig").max_text_bytes;
pub const text_mime_types = @import("clipboard_formats.zig").text_mime_types;

const Request = struct {
    slot: *Reader,
    allocator: std.mem.Allocator,
    limit: usize,
    truncate: bool,
    owner: *anyopaque,
    deliver: *const fn (*anyopaque, []const u8) void,
    fd: std.posix.fd_t,
    source: ?*wl.EventSource = null,
    timer: ?*wl.EventSource = null,
    buffer: std.ArrayList(u8) = .empty,

    fn finish(self: *Request, deliver_text: bool) void {
        if (self.source) |source| source.remove();
        if (self.timer) |timer| timer.remove();
        _ = std.c.close(self.fd);
        self.slot.pending = null;
        if (deliver_text and self.buffer.items.len != 0) self.deliver(self.owner, self.buffer.items);
        self.buffer.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    fn timedOut(self: *Request) c_int {
        self.finish(false);
        return 0;
    }

    fn readable(fd: c_int, _: wl.EventMask, self: *Request) c_int {
        var chunk: [4096]u8 = undefined;
        // Bound work per dispatch so slow or large transfers do not starve input.
        var budget: usize = 64 * 1024;
        while (budget > 0) {
            const got = std.c.read(fd, &chunk, chunk.len);
            if (got > 0) {
                const len: usize = @intCast(got);
                budget -|= len;
                if (len > self.limit - self.buffer.items.len) {
                    self.finish(self.truncate);
                    return 0;
                }
                self.buffer.appendSlice(self.allocator, chunk[0..len]) catch {
                    self.finish(false);
                    return 0;
                };
                continue;
            }
            if (got == 0) {
                self.finish(true);
                return 0;
            }
            switch (std.posix.errno(got)) {
                .AGAIN => return 0,
                .INTR => continue,
                else => {
                    self.finish(false);
                    return 0;
                },
            }
        }
        return 0;
    }
};

pub const Reader = struct {
    pending: ?*Request = null,

    pub fn cancel(self: *Reader) void {
        if (self.pending) |old| old.finish(false);
    }

    pub fn cancelFor(self: *Reader, owner: *anyopaque) void {
        if (self.pending) |old| if (old.owner == owner) old.finish(false);
    }

    /// Takes ownership of fd even on failure. A new request cancels the old
    /// one. The source keeps its normal blocking write-end semantics.
    pub fn attach(
        self: *Reader,
        loop: *wl.EventLoop,
        allocator: std.mem.Allocator,
        fd: std.posix.fd_t,
        limit: usize,
        truncate: bool,
        timeout_ms: ?i32,
        comptime T: type,
        comptime callback: fn (T, []const u8) void,
        owner: T,
    ) bool {
        self.cancel();
        const flags = std.c.fcntl(fd, std.c.F.GETFL, @as(c_int, 0));
        const nonblock: c_int = @bitCast(std.posix.O{ .NONBLOCK = true });
        if (flags < 0 or std.c.fcntl(fd, std.c.F.SETFL, flags | nonblock) < 0) {
            _ = std.c.close(fd);
            return false;
        }
        const read = allocator.create(Request) catch {
            _ = std.c.close(fd);
            return false;
        };
        const Shim = struct {
            fn deliver(raw: *anyopaque, bytes: []const u8) void {
                callback(@ptrCast(@alignCast(raw)), bytes);
            }
        };
        read.* = .{
            .slot = self,
            .allocator = allocator,
            .limit = limit,
            .truncate = truncate,
            .owner = owner,
            .deliver = &Shim.deliver,
            .fd = fd,
        };
        self.pending = read;
        read.source = loop.addFd(*Request, fd, .{ .readable = true, .hangup = true }, Request.readable, read) catch {
            read.finish(false);
            return false;
        };
        if (timeout_ms) |timeout| {
            read.timer = loop.addTimer(*Request, Request.timedOut, read) catch {
                read.finish(false);
                return false;
            };
            read.timer.?.timerUpdate(@max(1, timeout)) catch {
                read.finish(false);
                return false;
            };
        }
        return true;
    }
};

const Fixture = struct {
    calls: usize = 0,
    bytes: [32]u8 = undefined,
    len: usize = 0,
    fn accept(self: *Fixture, value: []const u8) void {
        self.calls += 1;
        self.len = value.len;
        @memcpy(self.bytes[0..value.len], value);
    }
};

fn makePipe() ![2]std.posix.fd_t {
    var fds: [2]std.posix.fd_t = undefined;
    if (std.c.pipe2(&fds, .{ .CLOEXEC = true }) != 0) return error.PipeFailed;
    return fds;
}

test "pipe reader delivers only after EOF and preserves borrowed bytes" {
    const loop = try wl.EventLoop.create();
    defer loop.destroy();
    var reader: Reader = .{};
    defer reader.cancel();
    var fixture: Fixture = .{};
    const fds = try makePipe();
    var writer = fds[1];
    defer if (writer >= 0) {
        _ = std.c.close(writer);
    };
    try std.testing.expect(reader.attach(loop, std.testing.allocator, fds[0], 32, false, null, *Fixture, Fixture.accept, &fixture));
    const value = "partial";
    try std.testing.expectEqual(@as(isize, value.len), std.c.write(fds[1], value, value.len));
    try loop.dispatch(10);
    try std.testing.expectEqual(@as(usize, 0), fixture.calls);
    _ = std.c.close(writer);
    writer = -1;
    try loop.dispatch(10);
    try std.testing.expect(reader.pending == null);
    try std.testing.expectEqual(@as(usize, 1), fixture.calls);
    try std.testing.expectEqualStrings(value, fixture.bytes[0..fixture.len]);
}

test "replacement, owner cancellation, oversize and timeout cannot deliver stale bytes" {
    const loop = try wl.EventLoop.create();
    defer loop.destroy();
    var reader: Reader = .{};
    defer reader.cancel();
    var old: Fixture = .{};
    var new: Fixture = .{};
    const first = try makePipe();
    defer _ = std.c.close(first[1]);
    try std.testing.expect(reader.attach(loop, std.testing.allocator, first[0], 32, false, null, *Fixture, Fixture.accept, &old));
    const second = try makePipe();
    defer _ = std.c.close(second[1]);
    try std.testing.expect(reader.attach(loop, std.testing.allocator, second[0], 2, false, null, *Fixture, Fixture.accept, &new));
    reader.cancelFor(&old);
    try std.testing.expect(reader.pending != null);
    try std.testing.expectEqual(@as(isize, 3), std.c.write(second[1], "bad", 3));
    try loop.dispatch(10);
    try std.testing.expect(reader.pending == null);
    const third = try makePipe();
    defer _ = std.c.close(third[1]);
    try std.testing.expect(reader.attach(loop, std.testing.allocator, third[0], 32, false, 1, *Fixture, Fixture.accept, &new));
    try loop.dispatch(100);
    try std.testing.expect(reader.pending == null);
    const fourth = try makePipe();
    defer _ = std.c.close(fourth[1]);
    try std.testing.expect(reader.attach(loop, std.testing.allocator, fourth[0], 32, false, null, *Fixture, Fixture.accept, &new));
    reader.cancelFor(&new);
    try std.testing.expect(reader.pending == null);
    try std.testing.expectEqual(@as(usize, 0), old.calls);
    try std.testing.expectEqual(@as(usize, 0), new.calls);
}

// Native clipboard sends must not occupy the filesystem worker or allow a
// client that never reads its pipe to retain unbounded copies of large data.
pub const WriterSet = struct {
    pub const capacity = 4;
    pub const max_payload = 64 * 1024 * 1024;
    const max_total = 64 * 1024 * 1024;

    slots: [capacity]?*Write = @splat(null),
    retained: usize = 0,

    const Write = struct {
        owner: *WriterSet,
        slot: usize,
        allocator: std.mem.Allocator,
        bytes: []u8,
        fd: c_int,
        offset: usize = 0,
        source: ?*wl.EventSource = null,
        timer: ?*wl.EventSource = null,

        fn finish(self: *Write) void {
            if (self.source) |source| source.remove();
            if (self.timer) |timer| timer.remove();
            _ = std.c.close(self.fd);
            self.owner.slots[self.slot] = null;
            self.owner.retained -= self.bytes.len;
            self.allocator.free(self.bytes);
            self.allocator.destroy(self);
        }

        fn timedOut(self: *Write) c_int {
            self.finish();
            return 0;
        }

        fn writable(fd: c_int, mask: wl.EventMask, self: *Write) c_int {
            if (mask.hangup or mask.@"error") {
                self.finish();
                return 0;
            }
            const end = @min(self.bytes.len, self.offset + 64 * 1024);
            while (self.offset < end) {
                const written = std.c.write(fd, self.bytes.ptr + self.offset, end - self.offset);
                if (written > 0) {
                    self.offset += @intCast(written);
                    continue;
                }
                if (written < 0) switch (std.posix.errno(written)) {
                    .AGAIN => return 0,
                    .INTR => continue,
                    else => {},
                };
                self.finish();
                return 0;
            }
            if (self.offset == self.bytes.len) self.finish();
            return 0;
        }
    };

    /// Takes the descriptor on every path. The copy survives selection
    /// replacement, but cancel closes all transfers before lock or teardown.
    /// The caller must keep this set at a fixed address until it is empty.
    pub fn start(self: *WriterSet, loop: *wl.EventLoop, allocator: std.mem.Allocator, fd: c_int, bytes: []const u8, timeout_ms: i32) bool {
        if (bytes.len == 0 or bytes.len > max_payload or bytes.len > max_total - self.retained) {
            _ = std.c.close(fd);
            return false;
        }
        const slot = for (self.slots, 0..) |entry, i| {
            if (entry == null) break i;
        } else {
            _ = std.c.close(fd);
            return false;
        };
        // A regular-file/device write can block even with O_NONBLOCK.
        // Clipboard receivers use pipes; sockets also have nonblocking writes.
        const info = @import("platform").fs.statFd(fd) orelse {
            _ = std.c.close(fd);
            return false;
        };
        if (info.mode & std.posix.S.IFMT != std.posix.S.IFIFO and info.mode & std.posix.S.IFMT != std.posix.S.IFSOCK) {
            _ = std.c.close(fd);
            return false;
        }
        const flags = std.c.fcntl(fd, std.c.F.GETFL, @as(c_int, 0));
        const nonblock: c_int = @bitCast(std.posix.O{ .NONBLOCK = true });
        if (flags < 0 or std.c.fcntl(fd, std.c.F.SETFL, flags | nonblock) < 0) {
            _ = std.c.close(fd);
            return false;
        }
        const transfer = allocator.create(Write) catch {
            _ = std.c.close(fd);
            return false;
        };
        const owned = allocator.dupe(u8, bytes) catch {
            allocator.destroy(transfer);
            _ = std.c.close(fd);
            return false;
        };
        transfer.* = .{ .owner = self, .slot = slot, .allocator = allocator, .bytes = owned, .fd = fd };
        self.slots[slot] = transfer;
        self.retained += owned.len;
        transfer.source = loop.addFd(*Write, fd, .{ .writable = true, .hangup = true }, Write.writable, transfer) catch {
            transfer.finish();
            return false;
        };
        transfer.timer = loop.addTimer(*Write, Write.timedOut, transfer) catch {
            transfer.finish();
            return false;
        };
        transfer.timer.?.timerUpdate(@max(1, timeout_ms)) catch {
            transfer.finish();
            return false;
        };
        return true;
    }

    pub fn cancel(self: *WriterSet) void {
        for (&self.slots) |*entry| if (entry.*) |transfer| transfer.finish();
    }
};

test "pipe writer owns bytes until transfer completes and closes the receiver" {
    const loop = try wl.EventLoop.create();
    defer loop.destroy();
    var writers: WriterSet = .{};
    defer writers.cancel();
    const pipe = try makePipe();
    defer _ = std.c.close(pipe[0]);
    var input = [_]u8{ 'p', 'n', 'g' };
    try std.testing.expect(writers.start(loop, std.testing.allocator, pipe[1], &input, 1000));
    input[0] = 'x';
    try loop.dispatch(100);
    var got: [16]u8 = undefined;
    try std.testing.expectEqual(@as(isize, 3), std.c.read(pipe[0], &got, got.len));
    try std.testing.expectEqualStrings("png", got[0..3]);
    try std.testing.expectEqual(@as(isize, 0), std.c.read(pipe[0], &got, got.len));
    try std.testing.expectEqual(@as(usize, 0), writers.retained);
}

test "pipe writer bounds concurrent sends and cancels every owned descriptor" {
    const loop = try wl.EventLoop.create();
    defer loop.destroy();
    var writers: WriterSet = .{};
    defer writers.cancel();
    var reads: [WriterSet.capacity + 1]c_int = undefined;
    var count: usize = 0;
    defer for (reads[0..count]) |fd| {
        _ = std.c.close(fd);
    };
    for (&reads, 0..) |*read, i| {
        const pipe = try makePipe();
        read.* = pipe[0];
        count += 1;
        try std.testing.expect(writers.start(loop, std.testing.allocator, pipe[1], "payload", 1000) == (i < WriterSet.capacity));
    }
    try std.testing.expectEqual(@as(usize, WriterSet.capacity * "payload".len), writers.retained);
    writers.cancel();
    try std.testing.expectEqual(@as(usize, 0), writers.retained);
    var byte: [1]u8 = undefined;
    for (reads) |read| try std.testing.expectEqual(@as(isize, 0), std.c.read(read, &byte, 1));
}

test "pipe writer releases a blocked reader at its deadline" {
    const loop = try wl.EventLoop.create();
    defer loop.destroy();
    var writers: WriterSet = .{};
    defer writers.cancel();
    const pipe = try makePipe();
    defer _ = std.c.close(pipe[0]);
    const content = try std.testing.allocator.alloc(u8, 1024 * 1024);
    defer std.testing.allocator.free(content);
    @memset(content, 42);
    try std.testing.expect(writers.start(loop, std.testing.allocator, pipe[1], content, 1));
    for (0..3) |_| {
        if (writers.retained == 0) break;
        try loop.dispatch(100);
    }
    try std.testing.expectEqual(@as(usize, 0), writers.retained);
}

test "pipe writer rejects a device descriptor rather than blocking the event loop" {
    const loop = try wl.EventLoop.create();
    defer loop.destroy();
    var writers: WriterSet = .{};
    defer writers.cancel();
    const fd = std.c.open("/dev/null", .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, @as(std.c.mode_t, 0));
    try std.testing.expect(fd >= 0);
    try std.testing.expect(!writers.start(loop, std.testing.allocator, fd, "png", 1000));
    try std.testing.expectEqual(@as(c_int, -1), std.c.fcntl(fd, std.c.F.GETFL, @as(c_int, 0)));
}
