//! Bounded producer for org.freedesktop.Notifications.Notify. Only the worker
//! opens and dispatches D-Bus; the owner never waits for a daemon while posting.
const std = @import("std");
const wl = @import("wayland").server.wl;
const platform = @import("platform");
const connection = @import("connection.zig");
const Connection = connection.Connection;
const Opener = @import("opener.zig").Opener;
const wire = @import("wire.zig");
const sys = std.posix.system;
const log = std.log.scoped(.notify_client);

const destination = "org.freedesktop.Notifications";
const object_path = "/org/freedesktop/Notifications";
const signature = "susssasa{sv}i";
const capacity = 8;
const connect_timeout_ms = 3000;
const delivery_timeout_ms = 2000;
const finish_timeout_ms = 350;
const closing = enum(u8) { open, cancel, finish };

const Message = struct {
    bytes: [4096]u8 = undefined,
    ends: [4]u16 = undefined,
    transfer_complete: bool = false,

    fn init(parts: [4][]const u8) !Message {
        var result: Message = .{};
        var used: usize = 0;
        for (parts, &result.ends) |part, *end| {
            if (part.len > result.bytes.len - used) return error.NotificationTooLarge;
            if (!std.unicode.utf8ValidateSlice(part) or std.mem.indexOfScalar(u8, part, 0) != null)
                return error.InvalidNotificationText;
            @memcpy(result.bytes[used..][0..part.len], part);
            used += part.len;
            end.* = @intCast(used);
        }
        return result;
    }

    fn args(self: *const Message, body: *wire.Writer) !void {
        try body.string(self.bytes[0..self.ends[0]]);
        try body.uint32(0); // No replacement id.
        for (0..3) |i| try body.string(self.bytes[self.ends[i]..self.ends[i + 1]]);
        const actions = try body.beginArray(4);
        try body.endArray(actions);
        const hints = try body.beginArray(8);
        if (self.transfer_complete) {
            // RediWM already announces these jobs from its subscription.
            // Leave other notification daemons' sound policy untouched.
            try body.string("x-rediwm-transfer-complete");
            try body.variant("b");
            try body.boolean(true);
        }
        try body.endArray(hints);
        try body.int(i32, -1); // Use the server's default timeout.
    }
};

pub const NotifyClient = struct {
    // Owner-only fields except for the published ring indices and stop state.
    // Address is immutable and outlives the worker (normally process environ).
    address: []const u8 = "",
    /// Whether posting may start a notification daemon that is not running.
    auto_start: bool = true,
    thread: ?std.Thread = null,
    wake: std.posix.fd_t = -1,
    slots: [capacity]Message = undefined,
    written: std.atomic.Value(usize) = .init(0),
    read: std.atomic.Value(usize) = .init(0),
    stop: std.atomic.Value(closing) = .init(.open),
    failed: std.atomic.Value(bool) = .init(false),

    pub fn init(address: []const u8) NotifyClient {
        return .{ .address = address };
    }

    /// One owner thread submits. Messages are copied into fixed storage, and
    /// admission never waits for a bus, worker, reply or filesystem lease.
    pub fn enqueue(self: *NotifyClient, app: []const u8, icon: []const u8, title: []const u8, body: []const u8) !void {
        return self.enqueueWithHints(app, icon, title, body, .{});
    }

    pub fn enqueueWithHints(self: *NotifyClient, app: []const u8, icon: []const u8, title: []const u8, body: []const u8, hints: struct { transfer_complete: bool = false }) !void {
        if (self.address.len == 0) return error.NoSessionBus;
        if (self.stop.load(.acquire) != .open or self.failed.load(.acquire)) return error.NotificationWorkerUnavailable;
        const write = self.written.load(.monotonic);
        if (write -% self.read.load(.acquire) == capacity) return error.NotificationQueueFull;
        var message = try Message.init(.{ app, icon, title, body });
        message.transfer_complete = hints.transfer_complete;
        if (self.thread == null) {
            self.wake = platform.wake.create() orelse return error.NotificationWakeUnavailable;
            errdefer {
                _ = sys.close(self.wake);
                self.wake = -1;
            }
            self.thread = try std.Thread.spawn(.{}, threadMain, .{self});
        }
        self.slots[write % capacity] = message;
        self.written.store(write +% 1, .release);
        self.signal();
    }

    /// Immediate cancellation. Desktop shutdown does not wait for a daemon.
    pub fn deinit(self: *NotifyClient) void {
        self.shutdown(.cancel);
    }

    /// A brief best-effort drain when the Files process has no work left.
    /// Use only after joining the coordinator; no filesystem lease is held.
    pub fn finish(self: *NotifyClient) void {
        self.shutdown(.finish);
    }

    fn shutdown(self: *NotifyClient, mode: closing) void {
        self.stop.store(mode, .release);
        if (self.thread) |thread| {
            self.signal();
            thread.join();
            _ = sys.close(self.wake);
            self.wake = -1;
            self.thread = null;
        }
    }

    fn signal(self: *NotifyClient) void {
        const one: u64 = 1;
        while (true) {
            const result = sys.write(self.wake, std.mem.asBytes(&one), @sizeOf(u64));
            if (std.posix.errno(result) != .INTR) return; // A full counter is already readable.
        }
    }

    fn onWake(fd: c_int, _: wl.EventMask, _: *NotifyClient) c_int {
        var count: u64 = undefined;
        while (std.posix.errno(sys.read(fd, std.mem.asBytes(&count), @sizeOf(u64))) == .INTR) {}
        return 0;
    }

    fn empty(self: *const NotifyClient) bool {
        return self.read.load(.monotonic) == self.written.load(.acquire);
    }

    fn pop(self: *NotifyClient) ?Message {
        const read = self.read.load(.monotonic);
        if (read == self.written.load(.acquire)) return null;
        const result = self.slots[read % capacity];
        self.read.store(read +% 1, .release);
        return result;
    }

    fn discard(self: *NotifyClient, reason: []const u8) void {
        const old = self.read.load(.monotonic);
        const end = self.written.load(.acquire);
        self.read.store(end, .release);
        if (end != old) log.warn("discarded {d} queued notifications: {s}", .{ end -% old, reason });
    }

    fn threadMain(self: *NotifyClient) void {
        self.run() catch |err| {
            self.failed.store(true, .release);
            log.warn("notification worker stopped: {s}", .{@errorName(err)});
            self.discard("worker stopped");
        };
    }

    fn run(self: *NotifyClient) !void {
        // Do not inherit the compositor's real-time priority.
        try platform.scheduling.setNormal();
        const loop = try wl.EventLoop.create();
        defer loop.destroy();
        const source = try loop.addFd(*NotifyClient, self.wake, .{ .readable = true }, onWake, self);
        defer source.remove();
        var worker: Worker = .{ .owner = self, .loop = loop };
        defer worker.opener.cancel();
        defer if (worker.conn) |conn| conn.destroy();
        defer self.discard("shutdown");
        try worker.dispatch();
    }
};

const Worker = struct {
    owner: *NotifyClient,
    loop: *wl.EventLoop,
    opener: Opener = .{},
    conn: ?*Connection = null,
    opening_deadline: ?i64 = null,
    finish_deadline: ?i64 = null,
    ready: bool = false,
    in_flight: bool = false,

    fn dispatch(self: *Worker) !void {
        while (true) {
            const now = connection.nowMs();
            switch (self.owner.stop.load(.acquire)) {
                .open => {},
                .cancel => return,
                .finish => {
                    if (self.finish_deadline == null) self.finish_deadline = now + finish_timeout_ms;
                    if (now >= self.finish_deadline.?) return;
                    if (self.owner.empty() and !self.in_flight) return;
                },
            }
            if (self.opening_deadline) |deadline| if (now >= deadline) {
                self.opener.cancel();
                if (self.conn) |conn| conn.close();
                self.opening_deadline = null;
                self.owner.discard("session bus setup timed out");
            };
            if (self.conn) |conn| if (conn.closed) {
                conn.destroy();
                self.conn = null;
                self.ready = false;
            };

            if (self.conn == null and self.opening_deadline == null and !self.owner.empty()) {
                self.opening_deadline = now + connect_timeout_ms;
                self.opener.start(std.heap.c_allocator, self.loop, self.owner.address, false, self, opened) catch |err| {
                    self.opening_deadline = null;
                    self.owner.discard(@errorName(err));
                };
            }

            if (self.ready and !self.in_flight) if (self.owner.pop()) |message| {
                self.send(&message) catch |err| {
                    log.warn("notification not submitted: {s}", .{@errorName(err)});
                    continue;
                };
            };

            if (self.finish_deadline != null and self.owner.empty() and !self.in_flight) return;
            const deadline = @min(self.opening_deadline orelse std.math.maxInt(i64), self.finish_deadline orelse std.math.maxInt(i64));
            const timeout: i32 = if (deadline == std.math.maxInt(i64)) -1 else @intCast(@max(0, deadline - connection.nowMs()));
            try self.loop.dispatch(timeout);
        }
    }

    fn opened(ctx: ?*anyopaque, result: anyerror!*Connection) void {
        const self: *Worker = @ptrCast(@alignCast(ctx.?));
        const conn = result catch |err| {
            self.opening_deadline = null;
            self.owner.discard(@errorName(err));
            return;
        };
        self.conn = conn;
        _ = conn.hello(self, helloDone) catch |err| {
            self.opening_deadline = null;
            self.owner.discard(@errorName(err));
            conn.close();
        };
    }

    fn helloDone(ctx: ?*anyopaque, conn: *Connection, reply: Connection.Failure!wire.Message) void {
        const self: *Worker = @ptrCast(@alignCast(ctx.?));
        self.opening_deadline = null;
        _ = reply catch |err| {
            self.owner.discard(@errorName(err));
            conn.close();
            return;
        };
        if (conn.unique_name == null) {
            self.owner.discard("session bus refused Hello");
            conn.close();
            return;
        }
        self.ready = true;
    }

    fn send(self: *Worker, message: *const Message) !void {
        const conn = self.conn.?;
        var body: wire.Writer = .{ .allocator = conn.allocator };
        defer body.deinit();
        try message.args(&body);
        const flags: u8 = if (self.owner.auto_start) 0 else wire.flag_no_auto_start;
        _ = try conn.callWithFlags(destination, object_path, destination, "Notify", signature, &body, self, notifyDone, delivery_timeout_ms, flags);
        self.in_flight = true;
    }

    fn notifyDone(ctx: ?*anyopaque, _: *Connection, reply: Connection.Failure!wire.Message) void {
        const self: *Worker = @ptrCast(@alignCast(ctx.?));
        self.in_flight = false;
        // Never replay once the transport accepted the call. The daemon
        // might have displayed it before losing or delaying the reply.
        const msg = reply catch |err| {
            log.warn("notification delivery unconfirmed: {s}", .{@errorName(err)});
            return;
        };
        if (msg.kind == .error_reply) {
            log.warn("notification daemon rejected delivery: {s}", .{msg.headers.error_name orelse "unknown error"});
        } else if (msg.kind != .method_return or !std.mem.eql(u8, msg.headers.signature, "u")) {
            log.warn("notification daemon returned an invalid delivery reply", .{});
        }
    }
};

test "Notify encodes owned fields, default timeout and empty actions and hints" {
    var title = "sent".*;
    const msg = try Message.init(.{ "Files", "system-file-manager", &title, "two files" });
    title[0] = 'x';
    var body: wire.Writer = .{ .allocator = std.testing.allocator };
    defer body.deinit();
    try msg.args(&body);
    var read: wire.Reader = .{ .bytes = body.bytes.items };
    try std.testing.expectEqualStrings("Files", try read.string());
    try std.testing.expectEqual(@as(u32, 0), try read.uint32());
    try std.testing.expectEqualStrings("system-file-manager", try read.string());
    try std.testing.expectEqualStrings("sent", try read.string());
    try std.testing.expectEqualStrings("two files", try read.string());
    const actions = try read.array(4);
    try std.testing.expect(actions.offset == actions.bytes.len);
    const hints = try read.array(8);
    try std.testing.expect(hints.offset == hints.bytes.len);
    try std.testing.expectEqual(@as(i32, -1), try read.int(i32));
    try std.testing.expectEqual(read.bytes.len, read.offset);
}

test "queue limits input and preserves FIFO across index wrap" {
    const edge = std.math.maxInt(usize);
    var client: NotifyClient = .{};
    defer client.deinit();
    try std.testing.expectError(error.NoSessionBus, client.enqueue("Files", "", "title", "body"));
    try std.testing.expectError(error.InvalidNotificationText, Message.init(.{ "Files", "", "title", "bad\x00value" }));
    const oversized: [4097]u8 = @splat('x');
    try std.testing.expectError(error.NotificationTooLarge, Message.init(.{ "Files", "", "", &oversized }));
    client.written.store(edge - 1, .monotonic);
    client.read.store(edge - 1, .monotonic);
    client.slots[(edge - 1) % capacity] = try Message.init(.{ "A", "", "", "" });
    client.slots[edge % capacity] = try Message.init(.{ "B", "", "", "" });
    client.written.store(0, .release);
    const first = client.pop().?;
    const second = client.pop().?;
    try std.testing.expectEqual(@as(u8, 'A'), first.bytes[0]);
    try std.testing.expectEqual(@as(u8, 'B'), second.bytes[0]);
    try std.testing.expect(client.empty());
    client.address = "test-address";
    client.written.store(capacity, .monotonic);
    try std.testing.expectError(error.NotificationQueueFull, client.enqueue("Files", "", "title", "body"));
    try std.testing.expect(client.thread == null);
}
