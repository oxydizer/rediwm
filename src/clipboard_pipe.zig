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
