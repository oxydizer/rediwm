//! Single-threaded Wayland-loop D-Bus connection. Opening authenticates with a
//! bounded startup wait; Hello and all subsequent messages are asynchronous.
//! No implicit connection to a host bus and no name is acquired automatically.
const std = @import("std");
const wl = @import("wayland").server.wl;
const c = std.posix.system;
const wire = @import("wire.zig");
const address = @import("address.zig");
const connection_calls = @import("connection_calls.zig");
const connection_io = @import("connection_io.zig");
const log = std.log.scoped(.dbus);
extern "c" fn eventfd(initval: c_uint, flags: c_int) c_int;
pub const bus_name = "org.freedesktop.DBus";
pub const bus_path = "/org/freedesktop/DBus";
pub const queue_limit = 8 * 1024 * 1024;
pub const pending_limit = 256;
/// Incoming messages over these are read past, not kept: any app may send one,
/// and hanging up would let it take the desktop off the bus. The session bus
/// carries notification images; 64 MiB holds a raw 5K screenshot.
pub const session_incoming_limit = 64 << 20;
pub const system_incoming_limit = 16 << 20;

pub const Connection = struct {
    allocator: std.mem.Allocator,
    fd: c_int,
    receive_fds: bool = false,
    read_fds: [16]c_int = undefined,
    read_fd_count: usize = 0,
    source: ?*wl.EventSource = null,
    timer: ?*wl.EventSource = null,
    event_loop: ?*wl.EventLoop = null,
    capacity_observer: ?CapacityObserver = null,
    capacity_interest: ?CapacityInterest = null,
    capacity_idle: ?*wl.EventSource = null,
    capacity_wake: ?CapacityWake = null,
    /// Rearming from an executing capacity callback must not add a new idle
    /// to the same dispatchIdle() drain, which otherwise can spin forever.
    capacity_callback_active: bool = false,
    read_buf: std.ArrayList(u8) = .empty,
    incoming_limit: usize = session_incoming_limit,
    /// Bytes still to come of a message that was over the limit.
    discard_bytes: usize = 0,
    write_buf: std.ArrayList(u8) = .empty,
    write_offset: usize = 0,
    /// Descriptors queued with their messages; ours until they are sent.
    write_fds: std.ArrayList(WriteFd) = .empty,
    /// Set for connections carrying secrets, alongside a locked allocator.
    wipe_buffers: bool = false,
    pending: std.ArrayList(Pending) = .empty,
    handlers: std.ArrayList(Handler) = .empty,
    signals: std.ArrayList(SignalHandler) = .empty,
    next_serial: u32 = 1,
    unique_name: ?[]const u8 = null,
    closed: bool = false,
    hello_sent: bool = false,
    callback_depth: usize = 0,
    /// Invoked once on close, before destroy; may clean up consumer work but
    /// must not destroy this connection or recursively dispatch the loop.
    on_disconnect: ?struct { owner: ?*anyopaque, callback: *const fn (?*anyopaque) void } = null,

    /// All requested resources must be available before a one-shot notification.
    pub const CapacityInterest = struct {
        pending_slot: bool = false,
        outbound_bytes: usize = 0,
    };
    const CapacityWake = struct {
        fd: c_int,
        source: *wl.EventSource,
        signaled: bool = false,
    };

    pub const CapacityObserver = struct {
        owner: ?*anyopaque,
        callback: *const fn (?*anyopaque, *Connection) void,
    };

    pub const Failure = error{ Disconnected, Timeout, InvalidReply, OutOfMemory };
    /// Message, slices and received FDs are borrowed only during the callback.
    /// Duplicate an FD with CLOEXEC to retain it after dispatch.
    /// Callbacks may enqueue calls/replies or close, but must not destroy or
    /// recursively dispatch the event loop. Destroy after dispatch returns.
    pub const Callback = *const fn (?*anyopaque, *Connection, Failure!wire.Message) void;
    pub const Method = *const fn (?*anyopaque, *Connection, wire.Message) anyerror!void;
    /// Owned reply address, not a copy of the request body. Do not copy this
    /// value; release it before destroying its connection, even after close.
    pub const Deferred = struct {
        serial: u32,
        sender: []u8,
        connection: ?*Connection,
        no_reply: bool,
    };
    pub const Handler = struct { path: []const u8, interface: []const u8, member: []const u8, owner: ?*anyopaque = null, callback: Method };
    pub const Signal = *const fn (?*anyopaque, *Connection, wire.Message) anyerror!void;
    pub const SignalCallback = Signal;
    pub const SignalHandler = struct {
        sender: ?[]const u8 = null,
        path: ?[]const u8 = null,
        interface: ?[]const u8 = null,
        member: ?[]const u8 = null,
        owner: ?*anyopaque = null,
        callback: Signal,
    };
    /// `offset` is where its message starts in `write_buf`.
    const WriteFd = struct { offset: usize, fd: c_int };
    const Pending = struct { serial: u32, deadline: i64, owner: ?*anyopaque, callback: Callback, hello: bool = false };

    pub fn openSession(allocator: std.mem.Allocator, loop: *wl.EventLoop, environ: std.process.Environ) !*Connection {
        return open(allocator, loop, environ.getPosix("DBUS_SESSION_BUS_ADDRESS") orelse return error.NoSessionBus);
    }
    /// `DBUS_SYSTEM_BUS_ADDRESS` overrides the well-known socket per the D-Bus
    /// spec; tests use this to point a consumer at a private bus instead of
    /// the host's real system bus.
    pub fn openSystem(allocator: std.mem.Allocator, loop: *wl.EventLoop, environ: std.process.Environ) !*Connection {
        return openSystemBus(allocator, loop, environ, false);
    }
    /// Opt in to UNIX_FDs: receiving them, and sending one with `callWithFd`.
    pub fn openSystemWithFds(allocator: std.mem.Allocator, loop: *wl.EventLoop, environ: std.process.Environ) !*Connection {
        return openSystemBus(allocator, loop, environ, true);
    }
    fn openSystemBus(allocator: std.mem.Allocator, loop: *wl.EventLoop, environ: std.process.Environ, receive_fds: bool) !*Connection {
        const self = try openWithFds(allocator, loop, environ.getPosix("DBUS_SYSTEM_BUS_ADDRESS") orelse "unix:path=/var/run/dbus/system_bus_socket", receive_fds);
        self.incoming_limit = system_incoming_limit;
        return self;
    }
    pub fn open(allocator: std.mem.Allocator, loop: *wl.EventLoop, addresses: []const u8) !*Connection {
        return openWithFds(allocator, loop, addresses, false);
    }
    pub fn openWithFds(allocator: std.mem.Allocator, loop: *wl.EventLoop, addresses: []const u8, receive_fds: bool) !*Connection {
        var iterator: address.Iterator = .{ .remaining = addresses };
        var last_error: anyerror = error.NoSupportedAddress;
        while (try iterator.next()) |addr| {
            const fd = connectAuth(addr, receive_fds) catch |err| {
                last_error = err;
                continue;
            };
            return adoptAuthenticated(allocator, loop, fd, receive_fds);
        }
        return last_error;
    }

    /// Takes ownership of fd on both success and failure. Hello remains
    /// explicit, as with the synchronous opening API.
    pub fn adoptAuthenticated(allocator: std.mem.Allocator, loop: *wl.EventLoop, fd: c_int, receive_fds: bool) !*Connection {
        errdefer _ = c.close(fd);
        const self = try allocator.create(Connection);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .fd = fd, .receive_fds = receive_fds, .event_loop = loop };
        self.source = try loop.addFd(*Connection, fd, .{ .readable = true }, onFd, self);
        errdefer self.source.?.remove();
        self.timer = try loop.addTimer(*Connection, onTimer, self);
        return self;
    }
    pub fn destroy(self: *Connection) void {
        std.debug.assert(self.callback_depth == 0);
        self.close();
        self.read_buf.deinit(self.allocator);
        self.write_buf.deinit(self.allocator);
        self.write_fds.deinit(self.allocator);
        self.pending.deinit(self.allocator);
        self.handlers.deinit(self.allocator);
        self.signals.deinit(self.allocator);
        if (self.unique_name) |name| self.allocator.free(name);
        self.allocator.destroy(self);
    }
    /// Completes every pending call exactly once. Idempotent; retains storage
    /// until destroy so closing from inside a callback is safe.
    pub fn close(self: *Connection) void {
        if (self.closed) return;
        self.closed = true;
        self.unregisterCapacityObserver();
        if (self.source) |source| source.remove();
        self.source = null;
        if (self.timer) |source| source.remove();
        self.timer = null;
        _ = c.close(self.fd);
        self.closeReadFds();
        for (self.write_fds.items) |queued| _ = c.close(queued.fd);
        self.write_fds.clearRetainingCapacity();
        if (self.wipe_buffers) {
            std.crypto.secureZero(u8, self.write_buf.allocatedSlice());
            std.crypto.secureZero(u8, self.read_buf.allocatedSlice());
        }
        while (self.pending.items.len > 0) self.complete(self.pending.orderedRemove(0), error.Disconnected);
        if (self.on_disconnect) |handler| {
            self.callback_depth += 1;
            defer self.callback_depth -= 1;
            handler.callback(handler.owner);
        }
    }
    /// Register one capacity observer per connection. Registering does not
    /// schedule a notification until interest is explicitly armed.
    pub fn registerCapacityObserver(self: *Connection, observer: CapacityObserver) !void {
        if (self.closed) return error.Disconnected;
        if (self.capacity_observer != null) return error.AlreadyRegistered;
        if (self.event_loop == null) return error.NoEventLoop;
        self.capacity_observer = observer;
    }

    /// Opt in to a wake source allocated at registration. Capacity changes
    /// can then schedule delivery without allocating a Wayland idle source.
    pub fn registerCapacityObserverWithWake(self: *Connection, observer: CapacityObserver) !void {
        return self.registerCapacityWake(observer, attachCapacityWake);
    }

    fn registerCapacityWake(self: *Connection, observer: CapacityObserver, comptime attach: anytype) !void {
        try self.registerCapacityObserver(observer);
        errdefer self.unregisterCapacityObserver();
        // Linux EFD_NONBLOCK and EFD_CLOEXEC use the same values as SOCK_*.
        const flags = std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC;
        const fd = eventfd(0, @intCast(flags));
        if (fd < 0) return error.CapacityWakeOpenFailed;
        errdefer _ = c.close(fd);
        const source = try attach(self, fd);
        self.capacity_wake = .{ .fd = fd, .source = source };
    }

    fn attachCapacityWake(self: *Connection, fd: c_int) !*wl.EventSource {
        return self.event_loop.?.addFd(*Connection, fd, .{ .readable = true }, onCapacityWake, self);
    }

    /// Cancel outstanding demand without unregistering the observer.
    pub fn cancelCapacityInterest(self: *Connection) void {
        self.capacity_interest = null;
        if (self.capacity_idle) |source| source.remove();
        self.capacity_idle = null;
    }

    /// Cancel before freeing the observer's owner. Idempotent.
    pub fn unregisterCapacityObserver(self: *Connection) void {
        self.cancelCapacityInterest();
        self.capacity_observer = null;
        if (self.capacity_wake) |wake| {
            self.capacity_wake = null;
            wake.source.remove();
            _ = c.close(wake.fd);
        }
    }

    pub fn capacityReady(self: *const Connection, demand: CapacityInterest) bool {
        if (self.closed) return false;
        if (demand.pending_slot and self.pending.items.len >= pending_limit) return false;
        if (demand.outbound_bytes > queue_limit) return false;
        const queued = self.write_buf.items.len - self.write_offset;
        if (queued > queue_limit) return false;
        return demand.outbound_bytes <= queue_limit - queued;
    }

    /// Arm demand and schedule asynchronous delivery if it is already ready.
    /// If scheduling fails, demand stays armed for future transport progress.
    pub fn armCapacityInterest(self: *Connection, demand: CapacityInterest) !void {
        if (self.closed) return error.Disconnected;
        if (self.capacity_observer == null) return error.NoCapacityObserver;
        if (demand.outbound_bytes > queue_limit) return error.MessageTooLarge;
        self.cancelCapacityInterest();
        self.capacity_interest = demand;
        // libwayland drains newly added idle sources in the current idle
        // dispatch. Do not immediately schedule from inside the observer.
        // The next explicit progress/check may schedule this demand.
        if (!self.capacity_callback_active) try self.checkCapacityInterest();
    }

    /// Yield runnable consumer work to a later fd dispatch. Call only after
    /// making progress, and never in place of arming a blocked resource.
    pub fn requestCapacityTurn(self: *Connection) !void {
        if (self.closed) return error.Disconnected;
        if (self.capacity_wake == null) return error.NoCapacityWake;
        self.cancelCapacityInterest();
        self.capacity_interest = .{};
        try self.scheduleCapacity();
    }

    /// Transport-progress hook; never invokes the observer synchronously.
    pub fn checkCapacityInterest(self: *Connection) !void {
        if (self.capacity_callback_active) return;
        try self.scheduleCapacity();
    }

    fn scheduleCapacity(self: *Connection) !void {
        if (self.closed or self.capacity_idle != null) return;
        const demand = self.capacity_interest orelse return;
        if (!self.capacityReady(demand)) return;
        if (self.capacity_wake) |*wake| {
            if (wake.signaled) return;
            const increment: u64 = 1;
            while (true) {
                const written = c.write(wake.fd, @ptrCast(&increment), @sizeOf(u64));
                if (written == @sizeOf(u64)) break;
                switch (std.posix.errno(written)) {
                    .INTR => continue,
                    .AGAIN => break, // The counter is already readable.
                    else => return error.CapacityWakeWriteFailed,
                }
            }
            wake.signaled = true;
            return;
        }
        const loop = self.event_loop orelse return error.NoEventLoop;
        self.capacity_idle = try loop.addIdle(*Connection, onCapacityIdle, self);
    }

    fn onCapacityIdle(self: *Connection) void {
        // libwayland automatically destroys this source after the callback;
        // removing it from inside the callback is undefined behavior.
        self.capacity_idle = null;
        self.deliverCapacity();
    }

    fn onCapacityWake(fd: c_int, mask: wl.EventMask, self: *Connection) c_int {
        if (self.closed) return 0;
        const wake = if (self.capacity_wake) |*source| source else return 0;
        if (fd != wake.fd) return 0;
        // A broken wake descriptor cannot deliver another capacity turn.
        // Close the transport instead of leaving its consumer blocked forever
        // or repeatedly dispatching an unreadable/error fd.
        if (mask.hangup or mask.@"error") {
            log.warn("capacity wake source failed", .{});
            self.close();
            return 0;
        }
        if (!mask.readable) return 0;
        var counter: u64 = undefined;
        // Leave a still-readable eventfd for a later dispatch after repeated
        // interruptions, rather than monopolizing the compositor event loop.
        for (0..4) |_| {
            const count = c.read(wake.fd, @ptrCast(&counter), @sizeOf(u64));
            if (count == @sizeOf(u64)) {
                if (counter == 0) {
                    log.warn("capacity wake returned zero counter", .{});
                    self.close();
                    return 0;
                }
                wake.signaled = false;
                self.deliverCapacity();
                return 0;
            }
            if (count < 0) switch (std.posix.errno(count)) {
                .INTR => continue,
                .AGAIN => {
                    // A stale wake is harmless. A still-ready demand must be
                    // signaled again so the observer cannot miss its turn.
                    wake.signaled = false;
                    self.checkCapacityInterest() catch self.close();
                    return 0;
                },
                else => {},
            };
            // A short read, zero counter or terminal errno is unusable.
            log.warn("capacity wake descriptor read failed", .{});
            self.close();
            return 0;
        }
        // Four consecutive interruptions cannot monopolize this dispatch.
        // The level-triggered eventfd remains readable for another turn.
        return 0;
    }

    fn deliverCapacity(self: *Connection) void {
        if (self.closed) return;
        const demand = self.capacity_interest orelse return;
        if (!self.capacityReady(demand)) return;
        const observer = self.capacity_observer orelse return;
        // Disarm before callback so rearming is always a new demand.
        self.capacity_interest = null;
        self.callback_depth += 1;
        self.capacity_callback_active = true;
        defer {
            self.capacity_callback_active = false;
            self.callback_depth -= 1;
        }
        observer.callback(observer.owner, self);
    }

    pub fn complete(self: *Connection, pending: Pending, result: Failure!wire.Message) void {
        self.callback_depth += 1;
        defer self.callback_depth -= 1;
        pending.callback(pending.owner, self, result);
    }

    pub const register = connection_calls.register;
    pub const unregisterMethodsByOwner = connection_calls.unregisterMethodsByOwner;
    pub const registerSignal = connection_calls.registerSignal;
    pub const unregisterSignal = connection_calls.unregisterSignal;
    pub const unregisterSignalsByOwner = connection_calls.unregisterSignalsByOwner;
    pub const hasSignal = connection_calls.hasSignal;
    pub const formatMatchRule = connection_calls.formatMatchRule;
    pub const addMatch = connection_calls.addMatch;
    pub const removeMatch = connection_calls.removeMatch;
    pub const subscribe = connection_calls.subscribe;
    pub const unsubscribe = connection_calls.unsubscribe;
    pub const hello = connection_calls.hello;
    pub const requestName = connection_calls.requestName;
    pub const call = connection_calls.call;
    pub const callWithFd = connection_calls.callWithFd;
    pub const callWithFlags = connection_calls.callWithFlags;
    pub const callWithCapacity = connection_calls.callWithCapacity;
    pub const callInternal = connection_calls.callInternal;
    pub const reply = connection_calls.reply;

    /// Queue a single borrowed descriptor as the entire return value.
    pub fn replyWithFd(self: *Connection, request: wire.Message, fd: c_int) !void {
        if (!self.receive_fds) return error.UnsupportedFd;
        if (request.kind != .method_call) return error.InvalidRequest;
        if (request.flags & wire.flag_no_reply_expected != 0) return;
        var body: wire.Writer = .{ .allocator = self.allocator };
        defer body.deinit();
        try body.uint32(0);
        try connection_io.sendMessage(self, .method_return, 0, self.allocateSerial(), .{
            .destination = request.headers.sender orelse return error.MissingSender,
            .reply_serial = request.serial,
            .signature = "h",
        }, &body, fd, null);
    }

    pub const deferReply = connection_calls.deferReply;
    pub const replyDeferred = connection_calls.replyDeferred;
    pub const replyErrorDeferred = connection_calls.replyErrorDeferred;
    pub const checkDeferred = connection_calls.checkDeferred;
    pub const releaseDeferred = connection_calls.releaseDeferred;
    pub const replyError = connection_calls.replyError;
    pub const signal = connection_calls.signal;

    pub const allocateSerial = connection_io.allocateSerial;
    pub const send = connection_io.send;
    pub const compactWrites = connection_io.compactWrites;
    pub const interest = connection_io.interest;
    pub const dispatch = connection_io.dispatch;
    pub const closeReadFds = connection_io.closeReadFds;
    pub const readWithFds = connection_io.readWithFds;
    pub const read = connection_io.read;
    pub const flush = connection_io.flush;
    pub const write = connection_io.write;
    pub const onFd = connection_io.onFd;
    pub const onTimer = connection_io.onTimer;
    pub const armTimer = connection_io.armTimer;
};
pub fn eq(first: []const u8, second: []const u8) bool {
    return std.mem.eql(u8, first, second);
}
pub fn eqOpt(first: ?[]const u8, second: ?[]const u8) bool {
    if (first == null and second == null) return true;
    if (first == null or second == null) return false;
    return eq(first.?, second.?);
}
pub const nowMs = @import("platform").clock.monotonicMs;
fn waitFd(fd: c_int, events: i16, deadline: i64) !void {
    while (true) {
        const left = deadline - nowMs();
        if (left <= 0) return error.AuthTimeout;
        var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
        const ready = c.poll(&fds, 1, @intCast(left));
        if (ready < 0) {
            if (std.posix.errno(ready) == .INTR) continue;
            return error.ConnectFailed;
        }
        if (ready == 0) return error.AuthTimeout;
        if (fds[0].revents & events != 0) return;
        return error.Disconnected;
    }
}
fn authWrite(fd: c_int, bytes: []const u8, deadline: i64) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        try waitFd(fd, std.posix.POLL.OUT, deadline);
        const sent = c.send(fd, bytes[offset..].ptr, bytes.len - offset, std.posix.MSG.NOSIGNAL);
        if (sent < 0) {
            const err = std.posix.errno(sent);
            if (err == .AGAIN or err == .INTR) continue;
            return error.AuthFailed;
        }
        if (sent == 0) return error.Disconnected;
        offset += @intCast(sent);
    }
}
fn connectAuth(addr: address.Address, receive_fds: bool) !c_int {
    const fd = c.socket(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC, 0);
    if (fd < 0) return error.SocketFailed;
    errdefer _ = c.close(fd);
    const deadline = nowMs() + 2000;
    const result = c.connect(fd, @ptrCast(&addr.socket), addr.len);
    if (result < 0) {
        const err = std.posix.errno(result);
        if (err != .INPROGRESS and err != .AGAIN and err != .INTR) return error.ConnectFailed;
        try waitFd(fd, std.posix.POLL.OUT, deadline);
        var socket_error: c_int = 0;
        var len: std.posix.socklen_t = @sizeOf(c_int);
        if (c.getsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.ERROR, @ptrCast(&socket_error), &len) != 0 or socket_error != 0) return error.ConnectFailed;
    }
    var uid_buf: [20]u8 = undefined;
    const uid = try std.fmt.bufPrint(&uid_buf, "{d}", .{c.getuid()});
    var auth: [80]u8 = undefined;
    const prefix = "\x00AUTH EXTERNAL ";
    @memcpy(auth[0..prefix.len], prefix);
    const hex = "0123456789abcdef";
    for (uid, 0..) |char, i| {
        auth[prefix.len + i * 2] = hex[char >> 4];
        auth[prefix.len + i * 2 + 1] = hex[char & 15];
    }
    const end = prefix.len + uid.len * 2;
    @memcpy(auth[end..][0..2], "\r\n");
    try authWrite(fd, auth[0 .. end + 2], deadline);
    var line: [1024]u8 = undefined;
    var count: usize = 0;
    while (count < line.len) {
        try waitFd(fd, std.posix.POLL.IN, deadline);
        const got = c.read(fd, line[count..].ptr, 1);
        if (got < 0) {
            const err = std.posix.errno(got);
            if (err == .AGAIN or err == .INTR) continue;
            return error.AuthFailed;
        }
        if (got == 0) return error.Disconnected;
        count += 1;
        if (count >= 2 and eq(line[count - 2 .. count], "\r\n")) break;
    }
    if (count != 37 or !eq(line[0..3], "OK ") or !eq(line[count - 2 .. count], "\r\n")) return error.AuthFailed;
    for (line[3..35]) |char| if (!std.ascii.isHex(char)) return error.AuthFailed;
    if (addr.guid) |guid| if (!std.ascii.eqlIgnoreCase(&guid, line[3..35])) return error.GuidMismatch;
    if (receive_fds) {
        try authWrite(fd, "NEGOTIATE_UNIX_FD\r\n", deadline);
        const expected = "AGREE_UNIX_FD\r\n";
        for (expected) |char| {
            var byte: [1]u8 = undefined;
            while (true) {
                try waitFd(fd, std.posix.POLL.IN, deadline);
                const got = c.read(fd, &byte, 1);
                if (got < 0 and (std.posix.errno(got) == .AGAIN or std.posix.errno(got) == .INTR)) continue;
                if (got != 1 or byte[0] != char) return error.AuthFailed;
                break;
            }
        }
    }
    try authWrite(fd, "BEGIN\r\n", deadline);
    return fd;
}

test {
    _ = @import("connection_tests.zig");
}

test "failed capacity wake attachment closes its fd and permits a fresh registration" {
    const Fixture = struct {
        threadlocal var failed_fd: c_int = -1;

        fn attach(_: *Connection, fd: c_int) !*wl.EventSource {
            failed_fd = fd;
            return error.InjectedCapacityAttachmentFailure;
        }

        fn notified(owner: ?*anyopaque, _: *Connection) void {
            const count: *usize = @ptrCast(@alignCast(owner.?));
            count.* += 1;
        }
    };
    const display = try wl.Server.create();
    defer display.destroy();
    const loop = display.getEventLoop();
    var conn: Connection = .{ .allocator = std.testing.allocator, .fd = -1, .event_loop = loop };
    defer conn.close();
    var notices: usize = 0;
    const observer: Connection.CapacityObserver = .{ .owner = &notices, .callback = Fixture.notified };

    try std.testing.expectError(error.InjectedCapacityAttachmentFailure, conn.registerCapacityWake(observer, Fixture.attach));
    try std.testing.expect(conn.capacity_observer == null);
    try std.testing.expect(conn.capacity_wake == null);
    try std.testing.expect(Fixture.failed_fd >= 0);
    var counter: u64 = undefined;
    const read_result = c.read(Fixture.failed_fd, @ptrCast(&counter), @sizeOf(u64));
    try std.testing.expect(std.posix.errno(read_result) == .BADF);
    try conn.registerCapacityObserverWithWake(observer);
    try conn.armCapacityInterest(.{});
    try loop.dispatch(0);
    try std.testing.expectEqual(@as(usize, 1), notices);
}

test "stale capacity wake does not lose future notification" {
    const Fixture = struct {
        fn notified(owner: ?*anyopaque, _: *Connection) void {
            const count: *usize = @ptrCast(@alignCast(owner.?));
            count.* += 1;
        }
    };
    const display = try wl.Server.create();
    defer display.destroy();
    const loop = display.getEventLoop();
    var connection: Connection = .{ .allocator = std.testing.allocator, .fd = -1, .event_loop = loop };
    defer connection.close();
    var notices: usize = 0;
    try connection.registerCapacityObserverWithWake(.{ .owner = &notices, .callback = Fixture.notified });
    const fd = connection.capacity_wake.?.fd;
    // Stale readiness on an empty nonblocking eventfd is EAGAIN.
    _ = Connection.onCapacityWake(fd, .{ .readable = true }, &connection);
    try std.testing.expect(!connection.closed);
    try std.testing.expectEqual(@as(usize, 0), notices);
    try connection.armCapacityInterest(.{});
    try loop.dispatch(0);
    try std.testing.expectEqual(@as(usize, 1), notices);
    try std.testing.expect(connection.capacity_interest == null);
}

test "broken capacity wake closes connection instead of spinning" {
    const Fixture = struct {
        fn notified(owner: ?*anyopaque, _: *Connection) void {
            const count: *usize = @ptrCast(@alignCast(owner.?));
            count.* += 1;
        }
    };
    const display = try wl.Server.create();
    defer display.destroy();
    const loop = display.getEventLoop();
    var connection: Connection = .{ .allocator = std.testing.allocator, .fd = -1, .event_loop = loop };
    defer connection.close();
    var notices: usize = 0;
    try connection.registerCapacityObserverWithWake(.{ .owner = &notices, .callback = Fixture.notified });
    try connection.armCapacityInterest(.{});
    const fd = connection.capacity_wake.?.fd;
    // Inject a terminal read failure. No other descriptor is allocated before
    // teardown, so the closed fd cannot alias a new resource.
    try std.testing.expectEqual(@as(c_int, 0), c.close(fd));
    _ = Connection.onCapacityWake(fd, .{ .readable = true }, &connection);
    try std.testing.expect(connection.closed);
    try std.testing.expect(connection.capacity_wake == null);
    try std.testing.expect(connection.capacity_observer == null);
    try std.testing.expect(connection.capacity_interest == null);
    try std.testing.expectEqual(@as(usize, 0), notices);
    try loop.dispatch(0);
}
