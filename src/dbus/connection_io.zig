//! Wire I/O: serials, sending, dispatching incoming messages, reading (with fds), writing, and the loop's fd and timer callbacks.

const std = @import("std");
const wl = @import("wayland").server.wl;
const c = std.posix.system;
const wire = @import("wire.zig");
const log = std.log.scoped(.dbus);
const connection_mod = @import("connection.zig");
const Connection = connection_mod.Connection;
const queue_limit = connection_mod.queue_limit;
const eq = connection_mod.eq;
const nowMs = connection_mod.nowMs;
const SignalHandler = Connection.SignalHandler;

pub fn allocateSerial(self: *Connection) u32 {
    while (true) {
        const value = self.next_serial;
        self.next_serial +%= 1;
        if (self.next_serial == 0) self.next_serial = 1;
        var used = false;
        for (self.pending.items) |call| if (call.serial == value) {
            used = true;
            break;
        };
        if (!used) return value;
    }
}

pub fn send(self: *Connection, kind: wire.Kind, flags: u8, value: u32, h: wire.Headers, body: *const wire.Writer) !void {
    return sendMessage(self, kind, flags, value, h, body, null, null);
}

/// Report the encoded size only when queue saturation is retryable.
/// The output belongs to the caller; no encoded message is retained.
/// `fd` travels with the message. It is duplicated: the caller keeps its own.
pub fn sendMessage(self: *Connection, kind: wire.Kind, flags: u8, value: u32, h: wire.Headers, body: *const wire.Writer, fd: ?c_int, required_bytes: ?*usize) !void {
    if (self.closed) return error.Disconnected;
    var headers = h;
    headers.unix_fds = if (fd != null) 1 else 0;
    var message = try wire.encode(self.allocator, kind, flags, value, headers, body);
    defer message.deinit();
    if (message.bytes.items.len > queue_limit) return error.MessageTooLarge;
    if (message.bytes.items.len > queue_limit - (self.write_buf.items.len - self.write_offset)) {
        if (required_bytes) |out| out.* = message.bytes.items.len;
        return error.QueueFull;
    }
    self.compactWrites();
    const old_len = self.write_buf.items.len;
    try self.write_buf.appendSlice(self.allocator, message.bytes.items);
    errdefer self.write_buf.items.len = old_len;
    if (fd) |original| {
        const copy = c.fcntl(original, std.posix.F.DUPFD_CLOEXEC, @as(c_int, 0));
        if (copy < 0) return error.DuplicateFailed;
        errdefer _ = c.close(copy);
        try self.write_fds.append(self.allocator, .{ .offset = old_len, .fd = copy });
        errdefer _ = self.write_fds.pop();
        try self.interest();
    } else try self.interest();
}

pub fn compactWrites(self: *Connection) void {
    const remaining = self.write_buf.items[self.write_offset..];
    std.mem.copyForwards(u8, self.write_buf.items[0..remaining.len], remaining);
    if (self.wipe_buffers) std.crypto.secureZero(u8, self.write_buf.items[remaining.len..]);
    self.write_buf.items.len = remaining.len;
    for (self.write_fds.items) |*queued| queued.offset -= self.write_offset;
    self.write_offset = 0;
}

pub fn interest(self: *Connection) !void {
    if (self.source) |source| try source.fdUpdate(.{ .readable = true, .writable = self.write_buf.items.len > self.write_offset });
}

pub fn dispatch(self: *Connection, message: wire.Message) !void {
    if (message.kind == .method_return or message.kind == .error_reply) {
        for (self.pending.items, 0..) |call, i| {
            if (call.serial != message.headers.reply_serial.?) continue;
            _ = self.pending.orderedRemove(i);
            // A reply releases a pending slot. Defer observer delivery until
            // an idle boundary rather than reentering from reply dispatch.
            self.checkCapacityInterest() catch |err| {
                log.warn("capacity notification scheduling failed: {}", .{err});
            };
            if (call.hello) {
                if (message.kind != .method_return or !eq(message.headers.signature, "s")) {
                    self.complete(call, error.InvalidReply);
                    self.close();
                    return;
                }
                var body = message.body;
                const name = body.string() catch {
                    self.complete(call, error.InvalidReply);
                    self.close();
                    return;
                };
                if (!wire.validUniqueName(name) or body.offset != body.bytes.len) {
                    self.complete(call, error.InvalidReply);
                    self.close();
                    return;
                }
                self.unique_name = self.allocator.dupe(u8, name) catch {
                    self.complete(call, error.OutOfMemory);
                    self.close();
                    return;
                };
            }
            self.complete(call, message);
            // The completed reply may have been the last pending call. Do
            // not leave its timeout armed: it would wake an idle consumer.
            // Rearm after the callback, which may submit another call.
            if (!self.closed) try self.armTimer();
            return;
        }
    } else if (message.kind == .method_call) {
        for (self.handlers.items) |h| {
            if (eq(h.path, message.headers.path.?) and eq(h.member, message.headers.member.?) and
                (message.headers.interface == null or eq(h.interface, message.headers.interface.?)))
            {
                self.callback_depth += 1;
                defer self.callback_depth -= 1;
                h.callback(h.owner, self, message) catch |err| {
                    if (!self.closed) try self.replyError(message, "org.freedesktop.DBus.Error.InvalidArgs", @errorName(err));
                };
                return;
            }
        }
        try self.replyError(message, "org.freedesktop.DBus.Error.UnknownMethod", "No matching method");
    } else if (message.kind == .signal) {
        if (self.signals.items.len == 0) return;
        var inline_buf: [16]SignalHandler = undefined;
        const snapshot = if (self.signals.items.len <= inline_buf.len) blk: {
            @memcpy(inline_buf[0..self.signals.items.len], self.signals.items);
            break :blk inline_buf[0..self.signals.items.len];
        } else self.allocator.dupe(SignalHandler, self.signals.items) catch return;
        defer if (snapshot.ptr != &inline_buf) self.allocator.free(snapshot);

        for (snapshot) |h| {
            if (self.closed) break;
            if (!self.hasSignal(h)) continue;
            if (h.sender) |sender| if (message.headers.sender == null or !eq(sender, message.headers.sender.?)) continue;
            if (h.path) |path| if (message.headers.path == null or !eq(path, message.headers.path.?)) continue;
            if (h.interface) |iface| if (message.headers.interface == null or !eq(iface, message.headers.interface.?)) continue;
            if (h.member) |member| if (message.headers.member == null or !eq(member, message.headers.member.?)) continue;
            {
                self.callback_depth += 1;
                defer self.callback_depth -= 1;
                h.callback(h.owner, self, message) catch |err| {
                    log.warn("signal callback error: {}", .{err});
                };
            }
        }
    }
}

/// Where a control message's data starts, CMSG_LEN(0): the header padded to
/// the machine word. FreeBSD's header is 12 bytes and its data starts at 16,
/// as on Linux, where the header is already 16.
pub const cmsg_data = std.mem.alignForward(usize, @sizeOf(c.cmsghdr), @sizeOf(usize));

pub fn closeReadFds(self: *Connection) void {
    for (self.read_fds[0..self.read_fd_count]) |fd| _ = c.close(fd);
    self.read_fd_count = 0;
}

pub fn readWithFds(self: *Connection) !void {
    // Never cross a message boundary: ancillary FDs belong to this frame.
    // Bound each event's work, and close even unclaimed or malformed replies.
    const target = if (self.discard_bytes > 0) self.discard_bytes else (try wire.frameLength(self.read_buf.items)) orelse 16;
    var buf: [16384]u8 = undefined;
    var iov: std.posix.iovec = .{ .base = &buf, .len = @min(buf.len, target - self.read_buf.items.len) };
    var control: [cmsg_data + 16 * @sizeOf(c_int)]u8 align(@alignOf(c.cmsghdr)) = undefined;
    var msg: c.msghdr = std.mem.zeroes(c.msghdr);
    msg.iov = @ptrCast(&iov);
    msg.iovlen = 1;
    msg.control = &control;
    msg.controllen = control.len;
    const got = c.recvmsg(self.fd, &msg, std.posix.MSG.CMSG_CLOEXEC);
    if (got < 0) {
        const err = std.posix.errno(got);
        if (err == .AGAIN or err == .INTR) return;
        return error.ReadFailed;
    }
    var overflow = false;
    var offset: usize = 0;
    while (offset + @sizeOf(c.cmsghdr) <= msg.controllen) {
        const header: *const c.cmsghdr = @ptrCast(@alignCast(&control[offset]));
        if (header.len < @sizeOf(c.cmsghdr) or header.len > msg.controllen - offset) return error.InvalidReply;
        if (header.level == std.posix.SOL.SOCKET and header.type == c.SCM.RIGHTS) {
            const data = control[@min(offset + cmsg_data, offset + header.len) .. offset + header.len];
            const fds: []const c_int = std.mem.bytesAsSlice(c_int, @as([]align(@alignOf(c_int)) const u8, @alignCast(data)));
            for (fds) |fd| {
                if (self.read_fd_count == self.read_fds.len) {
                    _ = c.close(fd);
                    overflow = true;
                } else {
                    self.read_fds[self.read_fd_count] = fd;
                    self.read_fd_count += 1;
                }
            }
        }
        offset += std.mem.alignForward(usize, header.len, @sizeOf(usize));
    }
    if (overflow or msg.flags & std.posix.MSG.CTRUNC != 0) return error.TooManyFds;
    if (got == 0) return error.Disconnected;
    if (self.discard_bytes > 0) {
        self.discard_bytes -= @intCast(got);
        return self.closeReadFds();
    }
    try self.read_buf.appendSlice(self.allocator, buf[0..@intCast(got)]);
    const len = (try wire.frameLength(self.read_buf.items)) orelse return;
    if (len > self.incoming_limit) {
        discard(self, len, self.read_buf.items.len);
        self.read_buf.clearRetainingCapacity();
        return self.closeReadFds();
    }
    if (self.read_buf.items.len < len) return;
    defer self.closeReadFds();
    try self.dispatch(try wire.decodeWithFds(self.read_buf.items, self.read_fds[0..self.read_fd_count]));
    self.read_buf.clearRetainingCapacity();
    releaseReadBuffer(self);
}

pub fn read(self: *Connection) !void {
    if (self.receive_fds) return self.readWithFds();
    // One chunk per event prevents a busy peer starving compositor frames.
    var buf: [16384]u8 = undefined;
    const got = c.read(self.fd, &buf, buf.len);
    if (got < 0) {
        const err = std.posix.errno(got);
        if (err == .AGAIN or err == .INTR) return;
        return error.ReadFailed;
    }
    if (got == 0) return error.Disconnected;
    const skipped = @min(self.discard_bytes, @as(usize, @intCast(got)));
    self.discard_bytes -= skipped;
    try self.read_buf.appendSlice(self.allocator, buf[skipped..@intCast(got)]);
    var consumed: usize = 0;
    while (!self.closed) {
        const bytes = self.read_buf.items[consumed..];
        const len = (try wire.frameLength(bytes)) orelse break;
        if (len > self.incoming_limit) {
            const have = @min(bytes.len, len);
            discard(self, len, have);
            consumed += have;
            continue;
        }
        if (bytes.len < len) break;
        try self.dispatch(try wire.decode(bytes[0..len]));
        consumed += len;
    }
    const rest = self.read_buf.items[consumed..];
    std.mem.copyForwards(u8, self.read_buf.items[0..rest.len], rest);
    self.read_buf.items.len = rest.len;
    releaseReadBuffer(self);
}

fn discard(self: *Connection, len: usize, have: usize) void {
    std.log.scoped(.dbus).warn("skipped a message of {d} MiB; the limit is {d}", .{ len >> 20, self.incoming_limit >> 20 });
    self.discard_bytes = len - have;
}

/// One large message must not keep its memory for the rest of the session.
/// Locked buffers are small and wiped on close, so they stay.
fn releaseReadBuffer(self: *Connection) void {
    const keep = 1 << 20;
    if (self.read_buf.items.len == 0 and self.read_buf.capacity > keep and !self.wipe_buffers)
        self.read_buf.clearAndFree(self.allocator);
}

/// Try to drain queued output without waiting or dispatching callbacks.
/// Shutdown users may flush best-effort messages before closing; EAGAIN
/// leaves bytes queued, so delivery is not guaranteed by this operation.
pub fn flush(self: *Connection) !void {
    if (self.closed) return error.Disconnected;
    try self.write();
    try self.interest();
}

pub fn write(self: *Connection) !void {
    var end = self.write_buf.items.len;
    // A descriptor goes with the first byte of its message, so a write stops
    // before the next message that has one.
    var fd: ?c_int = null;
    for (self.write_fds.items) |queued| {
        if (queued.offset > self.write_offset) {
            end = queued.offset;
            break;
        }
        fd = queued.fd;
    }
    const data = self.write_buf.items[self.write_offset..end];
    if (data.len == 0) return;
    const sent = if (fd) |copy| sendWithFd(self.fd, data, copy) else c.send(self.fd, data.ptr, data.len, std.posix.MSG.NOSIGNAL);
    if (sent < 0) {
        const err = std.posix.errno(sent);
        if (err == .AGAIN or err == .INTR) return;
        return error.WriteFailed;
    }
    if (sent == 0) return error.Disconnected;
    // Even a partial write has delivered the descriptor.
    if (fd) |copy| {
        _ = self.write_fds.orderedRemove(0);
        _ = c.close(copy);
    }
    self.write_offset += @intCast(sent);
    self.compactWrites();
    // Socket progress may now admit a previously rejected whole message.
    // Notification scheduling is best-effort here: an allocation failure
    // must not be reported as a socket write failure, since onFd would close
    // an otherwise healthy connection. Demand remains armed for retry.
    self.checkCapacityInterest() catch |err| {
        log.warn("capacity notification scheduling failed: {}", .{err});
    };
}

fn sendWithFd(socket: c_int, data: []const u8, fd: c_int) isize {
    var iov: std.posix.iovec_const = .{ .base = data.ptr, .len = data.len };
    var control: [std.mem.alignForward(usize, cmsg_data + @sizeOf(c_int), @sizeOf(usize))]u8 align(@alignOf(c.cmsghdr)) = @splat(0);
    const header: *c.cmsghdr = @ptrCast(&control);
    header.* = .{ .len = cmsg_data + @sizeOf(c_int), .level = std.posix.SOL.SOCKET, .type = c.SCM.RIGHTS };
    @as(*c_int, @ptrCast(@alignCast(&control[cmsg_data]))).* = fd;
    var message: c.msghdr_const = std.mem.zeroes(c.msghdr_const);
    message.iov = @ptrCast(&iov);
    message.iovlen = 1;
    message.control = &control;
    message.controllen = control.len;
    return c.sendmsg(socket, &message, std.posix.MSG.NOSIGNAL);
}

pub fn onFd(_: c_int, mask: wl.EventMask, self: *Connection) c_int {
    if (mask.readable) self.read() catch |err| {
        log.warn("connection closed: {}", .{err});
        self.close();
    };
    if (!self.closed and mask.writable) self.write() catch {
        self.close();
    };
    if (mask.hangup or mask.@"error") self.close();
    if (!self.closed) self.interest() catch {
        self.close();
    };
    return 0;
}

pub fn onTimer(self: *Connection) c_int {
    const now = nowMs();
    var i: usize = 0;
    while (!self.closed and i < self.pending.items.len) {
        if (self.pending.items[i].deadline <= now) {
            const call = self.pending.orderedRemove(i);
            self.checkCapacityInterest() catch |err| {
                log.warn("capacity notification scheduling failed: {}", .{err});
            };
            self.complete(call, error.Timeout);
            if (call.hello) self.close();
        } else i += 1;
    }
    if (!self.closed) self.armTimer() catch self.close();
    return 0;
}

/// Wake for the earliest reply deadline, or not at all. An idle
/// connection must not poll: a fixed 100 ms sweep woke the compositor
/// 10 times a second per connection with nothing outstanding. A call
/// answered before its deadline leaves at most one early wakeup, which
/// re-arms for the next deadline or disarms.
pub fn armTimer(self: *Connection) !void {
    const timer = self.timer orelse return;
    if (self.pending.items.len == 0) return timer.timerUpdate(0);
    var earliest = self.pending.items[0].deadline;
    for (self.pending.items[1..]) |call| earliest = @min(earliest, call.deadline);
    const delay = std.math.clamp(earliest - nowMs(), 1, std.math.maxInt(c_int));
    try timer.timerUpdate(@intCast(delay));
}

extern "wayland-server" fn wl_event_loop_get_fd(loop: *wl.EventLoop) c_int;

test "completed reply disarms D-Bus timeout without an idle wakeup" {
    const allocator = std.testing.allocator;
    const server = try wl.Server.create();
    defer server.destroy();
    const loop = server.getEventLoop();
    var conn: Connection = .{ .allocator = allocator, .fd = -1, .event_loop = loop };
    defer conn.pending.deinit(allocator);
    const timer = try loop.addTimer(*Connection, Connection.onTimer, &conn);
    conn.timer = timer;
    defer timer.remove();

    const Fixture = struct {
        fn complete(owner: ?*anyopaque, _: *Connection, result: Connection.Failure!wire.Message) void {
            const count: *usize = @ptrCast(@alignCast(owner.?));
            _ = result catch unreachable;
            count.* += 1;
        }
    };
    var completions: usize = 0;
    try conn.pending.append(allocator, .{
        .serial = 7,
        .deadline = nowMs() + 30,
        .owner = &completions,
        .callback = Fixture.complete,
    });
    try conn.armTimer();
    try conn.dispatch(.{
        .kind = .method_return,
        .serial = 8,
        .headers = .{ .reply_serial = 7 },
        .body = .{ .bytes = &.{} },
    });
    try std.testing.expectEqual(@as(usize, 1), completions);
    try std.testing.expectEqual(@as(usize, 0), conn.pending.items.len);

    // Wait beyond the original reply deadline. A stale timer would wake
    // this otherwise empty event loop even though the reply succeeded.
    var fds = [_]std.posix.pollfd{.{
        .fd = wl_event_loop_get_fd(loop),
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    try std.testing.expectEqual(@as(usize, 0), try std.posix.poll(&fds, 75));
}


test "Hello rejects malformed correlated replies and ignores unrelated replies" {
    const allocator = std.testing.allocator;
    const server = try wl.Server.create();
    defer server.destroy();
    const Fixture = struct {
        fn complete(owner: ?*anyopaque, _: *Connection, result: Connection.Failure!wire.Message) void {
            const count: *usize = @ptrCast(@alignCast(owner.?));
            if (result) |_| unreachable else |err| {
                std.testing.expectEqual(error.InvalidReply, err) catch unreachable;
                count.* += 1;
            }
        }
    };
    for ([_][]const u8{ "", "s" }) |signature| {
        var conn: Connection = .{ .allocator = allocator, .fd = -1, .event_loop = server.getEventLoop() };
        defer conn.pending.deinit(allocator);
        var completions: usize = 0;
        try conn.pending.append(allocator, .{
            .serial = 7,
            .deadline = nowMs() + 1000,
            .owner = &completions,
            .callback = Fixture.complete,
            .hello = true,
        });
        try conn.dispatch(.{
            .kind = .method_return,
            .serial = 8,
            .headers = .{ .reply_serial = 6, .signature = signature },
            .body = .{ .bytes = &.{} },
        });
        try std.testing.expectEqual(@as(usize, 0), completions);
        try std.testing.expectEqual(@as(usize, 1), conn.pending.items.len);
        try std.testing.expect(!conn.closed);
        try conn.dispatch(.{
            .kind = .method_return,
            .serial = 9,
            .headers = .{ .reply_serial = 7, .signature = signature },
            .body = .{ .bytes = &.{} },
        });
        try std.testing.expectEqual(@as(usize, 1), completions);
        try std.testing.expectEqual(@as(usize, 0), conn.pending.items.len);
        try std.testing.expect(conn.closed and conn.unique_name == null);
    }
}
