//! Greeter mode's model: which accounts and sessions can be chosen, the last
//! choice, and the rediwm-dm conversation. The greeter runs unprivileged as
//! rediwm-dm's greeter user; rediwm-dm owns PAM, credentials and starting the
//! session, so nothing here can grant a login by itself.
const i18n = @import("i18n");
const std = @import("std");
const wl = @import("wayland").server.wl;
const secure = @import("../network/secure_allocator.zig").allocator;
const dm_ipc = @import("dm_ipc.zig");
const ws = @import("wayland_sessions.zig");
const c = @import("c");

extern fn rediwm_secret_clear([*]u8, usize) void;

const log = std.log.scoped(.greeter);

pub const User = struct {
    name: []const u8,
    real: []const u8,
    home: []const u8,
    uid: u32,
};

pub const Session = ws.Session;
pub const sessionLess = ws.sessionLess;

pub const Phase = enum { idle, authenticating, prompting, starting, canceling, done };

pub const Event = union(enum) {
    /// An informational PAM message, or progress.
    status: []const u8,
    /// PAM wants another answer (a second factor, a new password...).
    prompt: struct { text: []const u8, visible: bool },
    /// Wrong credentials. The conversation is being canceled.
    rejected,
    failed: []const u8,
    /// The cancellation is confirmed: the fields can be used again.
    canceled,
    /// rediwm-dm accepted the session; the greeter leaves its login UI.
    started,
    /// After `started`: rediwm-dm closed the connection, so the greeter's
    /// last frame is no longer needed on screen and it may exit.
    released,
    /// The daemon connection is gone. It is inherited, never reopened, so
    /// the greeter exits and rediwm-dm starts a fresh one.
    disconnected,
};

pub const Greeter = struct {
    arena: std.heap.ArenaAllocator,
    io: std.Io,
    loop: *wl.EventLoop,
    users: []User = &.{},
    sessions: []Session = &.{},
    /// user name -> session id, from the state file.
    remembered: []const [2][]const u8 = &.{},
    user: usize = 0,
    session: usize = 0,
    state_path: ?[]const u8 = null,
    remember_thread: ?std.Thread = null,
    client: ?dm_ipc.Client = null,
    source: ?*wl.EventSource = null,
    phase: Phase = .idle,
    ready_sent: bool = false,
    ready_pending: bool = false,
    ready_pointer_required: bool = true,
    /// The first answer, typed before the daemon asks for it.
    pending: [512]u8 = @splat(0),
    pending_len: ?usize = null,
    /// `pending` cannot reach a swap device.
    pending_locked: bool = false,
    /// Where requests are encoded. Null: the stack, as the classic screen has it.
    outbox: ?[]u8 = null,
    /// Given up while an answer was due (`abandon`).
    abandoned: bool = false,
    message: [256]u8 = @splat(0),
    owner: ?*anyopaque = null,
    notify: ?*const fn (owner: ?*anyopaque, event: Event) void = null,

    pub fn create(io: std.Io, loop: *wl.EventLoop, environ: std.process.Environ) !*Greeter {
        const gpa = std.heap.c_allocator;
        const self = try gpa.create(Greeter);
        self.* = .{ .arena = .init(gpa), .io = io, .loop = loop };
        self.pending_locked = c.mlock(&self.pending, self.pending.len) == 0;
        // Clint's login screen does not start then. This one is the only way
        // into the machine, so it says so and goes on, as it always has.
        if (!self.pending_locked) log.warn("the password can be swapped out: mlock failed", .{});
        const a = self.arena.allocator();
        // An explicit administrator choice for keyboard-only seats. Unknown
        // values keep the conservative desktop keyboard + pointer policy.
        if (environ.getPosix("REDIWM_GREETER_READY_INPUT")) |policy|
            self.ready_pointer_required = !std.mem.eql(u8, policy, "keyboard");
        if (environ.getPosix("REDIWM_GREETER_FD")) |fd_str| {
            if (std.fmt.parseInt(c_int, fd_str, 10)) |fd| {
                // Nothing the greeter might spawn inherits the daemon socket.
                _ = c.fcntl(fd, c.F_SETFD, c.FD_CLOEXEC);
                self.client = dm_ipc.Client.fromFd(fd);
                self.watch() catch {
                    self.client.?.close();
                    self.client = null;
                };
            } else |_| {}
        }
        self.users = loadUsers(a, io) catch |err| blk: {
            log.err("cannot list accounts: {}", .{err});
            break :blk &.{};
        };
        const data_dirs = environ.getPosix("XDG_DATA_DIRS") orelse @import("install_paths").data_dirs;
        const search = environ.getPosix("PATH") orelse @import("install_paths").search_path;
        self.sessions = ws.loadSessions(a, io, data_dirs, search) catch |err| blk: {
            log.err("cannot list sessions: {}", .{err});
            break :blk &.{};
        };
        self.state_path = statePath(a, environ) catch null;
        if (self.state_path) |path| self.restore(path);
        return self;
    }

    /// Requests, which may hold an answer, are encoded in locked pages of their
    /// own from now on.
    pub fn lockOutbox(self: *Greeter) !void {
        std.debug.assert(self.outbox == null);
        self.outbox = try secure.alloc(u8, dm_ipc.request_capacity);
        @memset(self.outbox.?, 0);
    }

    pub fn destroy(self: *Greeter) void {
        self.disconnect();
        if (self.outbox) |pages| secure.free(pages);
        self.outbox = null;
        self.clearPending();
        _ = c.munlock(&self.pending, self.pending.len);
        // The accepted login queues one save. Drain it after the loop has
        // stopped, before freeing the path borrowed from this arena.
        if (self.remember_thread) |thread| thread.join();
        self.arena.deinit();
        std.heap.c_allocator.destroy(self);
    }

    pub fn selectedUser(self: *const Greeter) ?User {
        return if (self.users.len == 0) null else self.users[self.user];
    }

    pub fn selectedSession(self: *const Greeter) ?Session {
        return if (self.sessions.len == 0) null else self.sessions[self.session];
    }

    pub fn busy(self: *const Greeter) bool {
        return switch (self.phase) {
            .idle, .prompting => false,
            else => true,
        };
    }

    /// Moves the account selection and brings up that account's last session.
    pub fn cycleUser(self: *Greeter, delta: isize) void {
        if (self.users.len == 0 or self.phase != .idle) return;
        self.user = wrap(self.user, delta, self.users.len);
        self.recallSession();
    }

    pub fn cycleSession(self: *Greeter, delta: isize) void {
        if (self.sessions.len == 0 or self.phase != .idle) return;
        self.session = wrap(self.session, delta, self.sessions.len);
    }

    /// Starts a conversation for the selected account. `answer` is kept only
    /// until the daemon asks its first question.
    pub fn begin(self: *Greeter, first: []const u8) ![]const u8 {
        if (self.phase != .idle) return error.Busy;
        const user = self.selectedUser() orelse return error.NoAccount;
        if (self.selectedSession() == null) return error.NoSession;
        if (self.client == null) return error.NoService;
        if (first.len > self.pending.len) return error.TooLong;
        @memcpy(self.pending[0..first.len], first);
        self.pending_len = first.len;
        self.abandoned = false;
        self.phase = .authenticating;
        self.send(.{ .login = user.name }) catch |err| {
            self.clearPending();
            self.disconnect();
            return err;
        };
        return i18n.tr("Signing in…");
    }

    /// Answers the question the daemon is waiting on.
    pub fn answer(self: *Greeter, response: []const u8) !void {
        if (self.phase != .prompting) return error.Busy;
        self.phase = .authenticating;
        self.send(.{ .answer = response }) catch |err| {
            self.disconnect();
            return err;
        };
    }

    /// Abandons a conversation that is waiting on the user.
    pub fn cancel(self: *Greeter) void {
        if (self.phase != .prompting) return;
        self.phase = .canceling;
        self.send(.cancel) catch self.disconnect();
    }

    /// Gives up a sign-in at any point before the session is asked for. While
    /// the daemon still owes an answer, a cancel now could not be told from it:
    /// "accepted" and "canceled" are both `ok`. It answers each request exactly
    /// once, so the cancel follows that answer, whatever it is, and no session
    /// is asked for. After `start` there is nothing left to cancel.
    pub fn abandon(self: *Greeter) void {
        switch (self.phase) {
            .prompting => self.cancel(),
            .authenticating => {
                self.clearPending();
                self.abandoned = true;
            },
            else => {},
        }
    }

    /// Adopts an already connected daemon peer (tests or manual adoption).
    pub fn adopt(self: *Greeter, fd: c_int) !void {
        self.disconnect();
        self.client = dm_ipc.Client.fromFd(fd);
        try self.watch();
    }

    fn watch(self: *Greeter) !void {
        self.source = try self.loop.addFd(*Greeter, self.client.?.fd, .{ .readable = true }, readable, self);
    }

    fn disconnect(self: *Greeter) void {
        if (self.source) |source| source.remove();
        self.source = null;
        if (self.client) |*client| client.close();
        self.client = null;
        self.abandoned = false;
        if (self.phase != .done) self.phase = .idle;
        self.clearPending();
    }

    /// Called only after presentation and seat readiness, never on a timer.
    pub fn reportReady(self: *Greeter) void {
        if (self.ready_sent or self.phase == .starting or self.phase == .done or self.client == null or
            self.selectedUser() == null or self.selectedSession() == null) return;
        self.send(.ready) catch return self.lost();
        self.ready_sent = true;
        self.ready_pending = true;
    }

    /// One-way after sign-in. A non-overlapping session may already have
    /// closed the connection, and the daemon bounds its wait independently.
    pub fn reportQuiet(self: *Greeter) void {
        if (self.phase != .done or self.client == null) return;
        self.send(.quiet) catch |err| log.debug("cannot report the final greeter frame: {}", .{err});
    }

    fn send(self: *Greeter, request: dm_ipc.Request) !void {
        const client = if (self.client) |*connected| connected else return error.NoService;
        return if (self.outbox) |out| client.sendFrom(out, request) else client.send(request);
    }

    fn clearPending(self: *Greeter) void {
        rediwm_secret_clear(&self.pending, self.pending.len);
        self.pending_len = null;
    }

    fn readable(fd: c_int, mask: wl.EventMask, self: *Greeter) c_int {
        _ = fd;
        _ = mask;
        self.pump();
        return 0;
    }

    /// Handles every complete response the daemon has sent.
    pub fn pump(self: *Greeter) void {
        if (self.client) |*client| client.fill() catch |err| {
            if (err != error.Disconnected) log.warn("dm read failed: {}", .{err});
            return self.lost();
        };
        while (self.client) |*client| {
            // Nothing more can come, not even the rest of a cut one.
            const payload = (client.frame() catch return self.lost()) orelse return if (client.ended) self.lost();
            var parsed = dm_ipc.parse(std.heap.c_allocator, payload) catch |err| {
                log.warn("dm sent an unreadable response: {}", .{err});
                return self.lost();
            };
            defer parsed.deinit();
            client.consume(payload);
            if (self.handle(parsed.response)) |event| self.emit(event);
        }
    }

    fn lost(self: *Greeter) void {
        const done = self.phase == .done;
        self.disconnect();
        self.emit(if (done) .released else .disconnected);
    }

    fn emit(self: *Greeter, event: Event) void {
        if (self.notify) |notify| notify(self.owner, event);
    }

    fn handle(self: *Greeter, response: dm_ipc.Response) ?Event {
        if (response == .ready) {
            if (!self.ready_pending) return self.fail("unsolicited readiness acknowledgment");
            self.ready_pending = false;
            return null;
        }
        if (self.abandoned) {
            self.abandoned = false;
            self.phase = .canceling;
            self.send(.cancel) catch return self.failSend();
            return null;
        }
        switch (self.phase) {
            // Nothing else was due, so nothing else can be meant.
            .canceling => {
                if (response != .ok) return self.failSend();
                self.phase = .idle;
                return .canceled;
            },
            .starting => return switch (response) {
                .ready => unreachable,
                .ok => blk: {
                    self.phase = .done;
                    self.remember();
                    break :blk .started;
                },
                .denied, .failed => |text| self.fail(text),
                .question => self.fail("unexpected question"),
            },
            .authenticating => switch (response) {
                .ready => unreachable,
                .ok => {
                    self.clearPending();
                    return self.start();
                },
                .question => |question| switch (question.kind) {
                    .secret, .visible => {
                        if (self.pending_len) |pending_len| {
                            const sent = self.send(.{ .answer = self.pending[0..pending_len] });
                            self.clearPending();
                            sent catch return self.failSend();
                            return null;
                        }
                        self.phase = .prompting;
                        return .{ .prompt = .{ .text = self.copy(question.text), .visible = question.kind == .visible } };
                    },
                    .info, .@"error" => {
                        const text = self.copy(question.text);
                        self.send(.{ .answer = null }) catch return self.failSend();
                        return .{ .status = text };
                    },
                },
                .denied => {
                    self.clearPending();
                    self.phase = .canceling;
                    self.send(.cancel) catch return self.failSend();
                    return .rejected;
                },
                .failed => |text| return self.fail(text),
            },
            .idle, .prompting, .done => {
                log.warn("dm answered with no request outstanding", .{});
                self.disconnect();
                return .disconnected;
            },
        }
    }

    fn start(self: *Greeter) Event {
        const session = self.selectedSession() orelse return self.fail("no session selected");
        self.phase = .starting;
        self.send(.{ .start = session.id }) catch return self.failSend();
        return .{ .status = i18n.tr("Starting session…") };
    }

    fn fail(self: *Greeter, text: []const u8) Event {
        const message = i18n.fmt(&self.message, i18n.tr("Sign-in failed: {reason}"), .{ .reason = text }) catch i18n.tr("Sign-in failed");
        self.clearPending();
        self.phase = .canceling;
        self.send(.cancel) catch self.disconnect();
        return .{ .failed = message };
    }

    fn failSend(self: *Greeter) Event {
        self.disconnect();
        return .disconnected;
    }

    fn copy(self: *Greeter, text: []const u8) []const u8 {
        return self.setMessage("", text);
    }

    fn setMessage(self: *Greeter, prefix: []const u8, text: []const u8) []const u8 {
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        @memcpy(self.message[0..prefix.len], prefix);
        var end = @min(trimmed.len, self.message.len - prefix.len);
        // Never cut a UTF-8 sequence in half.
        if (end < trimmed.len) while (end > 0 and trimmed[end] & 0xc0 == 0x80) : (end -= 1) {};
        @memcpy(self.message[prefix.len..][0..end], trimmed[0..end]);
        return self.message[0 .. prefix.len + end];
    }

    fn recallSession(self: *Greeter) void {
        const user = self.selectedUser() orelse return;
        for (self.remembered) |pair| {
            if (!std.mem.eql(u8, pair[0], user.name)) continue;
            for (self.sessions, 0..) |session, i| if (std.mem.eql(u8, session.id, pair[1])) {
                self.session = i;
                return;
            };
        }
    }

    fn restore(self: *Greeter, path: []const u8) void {
        const a = self.arena.allocator();
        const bytes = std.Io.Dir.cwd().readFileAlloc(self.io, path, a, .limited(64 * 1024)) catch return;
        var last: ?[]const u8 = null;
        var pairs: std.ArrayList([2][]const u8) = .empty;
        var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            const equals = std.mem.indexOfScalar(u8, line, '=') orelse continue;
            const key = line[0..equals];
            const value = line[equals + 1 ..];
            if (std.mem.eql(u8, key, "user")) {
                last = value;
            } else if (std.mem.startsWith(u8, key, "session.")) {
                pairs.append(a, .{ key["session.".len..], value }) catch return;
            }
        }
        self.remembered = pairs.items;
        if (last) |name| for (self.users, 0..) |user, i| if (std.mem.eql(u8, user.name, name)) {
            self.user = i;
        };
        self.recallSession();
    }

    /// Queue the account and session for the next greeting before fading
    /// out. The worker owns the data; it never accesses the greeter model.
    fn remember(self: *Greeter) void {
        if (self.remember_thread != null) return;
        const path = self.state_path orelse return;
        const user = self.selectedUser() orelse return;
        const session = self.selectedSession() orelse return;
        var out: std.Io.Writer.Allocating = .init(std.heap.c_allocator);
        defer out.deinit();
        out.writer.print("user={s}\nsession.{s}={s}\n", .{ user.name, user.name, session.id }) catch return;
        for (self.remembered) |pair| {
            if (std.mem.eql(u8, pair[0], user.name)) continue;
            out.writer.print("session.{s}={s}\n", .{ pair[0], pair[1] }) catch return;
        }
        const bytes = out.toOwnedSlice() catch return;
        self.remember_thread = std.Thread.spawn(.{}, rememberWorker, .{ self.io, path, bytes }) catch |err| {
            std.heap.c_allocator.free(bytes);
            log.info("cannot queue the last login in {s}: {}", .{ path, err });
            return;
        };
    }
};

fn rememberWorker(io: std.Io, path: []const u8, bytes: []u8) void {
    defer std.heap.c_allocator.free(bytes);
    writeRemembered(io, path, bytes) catch |err|
        log.info("cannot remember the last login in {s}: {}", .{ path, err });
}

fn writeRemembered(io: std.Io, path: []const u8, bytes: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |dir| _ = try cwd.createDirPathStatus(io, dir, .fromMode(0o700));
    var file = try cwd.createFileAtomic(io, path, .{ .permissions = .fromMode(0o600), .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.replace(io);
}

test "greeter takes the last answer of a daemon that closes at once" {
    const Seen = struct {
        events: [4]std.meta.Tag(Event) = undefined,
        count: usize = 0,

        fn note(owner: ?*anyopaque, event: Event) void {
            const self: *@This() = @ptrCast(@alignCast(owner.?));
            self.events[self.count] = event;
            self.count += 1;
        }
    };
    const t = std.testing;
    const display = try wl.Server.create();
    defer display.destroy();
    var out: [64]u8 = undefined;
    const ok = try dm_ipc.encodeResponse(&out, .ok);
    const Case = struct { phase: Phase, bytes: []const []const u8, events: []const std.meta.Tag(Event), last: Phase };
    for ([_]Case{
        .{ .phase = .starting, .bytes = &.{ok}, .events = &.{ .started, .released }, .last = .done },
        // Whatever follows cannot take the session back.
        .{ .phase = .starting, .bytes = &.{ ok, ok[0..6] }, .events = &.{ .started, .released }, .last = .done },
        .{ .phase = .starting, .bytes = &.{ok[0..6]}, .events = &.{.disconnected}, .last = .idle },
        .{ .phase = .starting, .bytes = &.{"\x04\x00\x00\x00nope"}, .events = &.{.disconnected}, .last = .idle },
        .{ .phase = .starting, .bytes = &.{"\xff\xff\xff\xff"}, .events = &.{.disconnected}, .last = .idle },
        .{ .phase = .starting, .bytes = &.{}, .events = &.{.disconnected}, .last = .idle },
    }) |case| {
        var seen: Seen = .{};
        var greeter: Greeter = .{ .arena = .init(std.heap.c_allocator), .io = t.io, .loop = display.getEventLoop(), .owner = &seen, .notify = Seen.note };
        defer greeter.arena.deinit();
        var fds: [2]c_int = undefined;
        try t.expectEqual(@as(c_int, 0), c.socketpair(c.AF_UNIX, c.SOCK_STREAM | c.SOCK_CLOEXEC, 0, &fds));
        try greeter.adopt(fds[0]);
        greeter.phase = case.phase;
        @memcpy(greeter.pending[0..6], "secret");
        greeter.pending_len = 6;
        for (case.bytes) |bytes| _ = c.write(fds[1], bytes.ptr, bytes.len);
        _ = c.close(fds[1]);
        greeter.pump();
        try t.expectEqualSlices(std.meta.Tag(Event), case.events, seen.events[0..seen.count]);
        try t.expectEqual(case.last, greeter.phase);
        try t.expect(greeter.client == null and greeter.pending_len == null);
        try t.expect(std.mem.allEqual(u8, &greeter.pending, 0));
    }
}

test "greeter requests leave nothing in their own pages, sent or not" {
    const t = std.testing;
    const display = try wl.Server.create();
    defer display.destroy();
    const secret = "correct horse \"battery\"";
    for ([_]enum { sent, hung_up, cut, too_long, too_small }{ .sent, .hung_up, .cut, .too_long, .too_small }) |case| {
        const greeter = try std.heap.c_allocator.create(Greeter);
        greeter.* = .{ .arena = .init(std.heap.c_allocator), .io = t.io, .loop = display.getEventLoop() };
        defer greeter.destroy();
        try greeter.lockOutbox();
        const pages = greeter.outbox.?;
        defer greeter.outbox = pages;
        var fds: [2]c_int = undefined;
        try t.expectEqual(@as(c_int, 0), c.socketpair(c.AF_UNIX, c.SOCK_STREAM | c.SOCK_CLOEXEC, 0, &fds));
        try greeter.adopt(fds[0]);
        defer _ = c.close(fds[1]);
        var answer: []const u8 = secret;
        const long: [dm_ipc.request_capacity]u8 = @splat('x');
        switch (case) {
            .sent => {},
            .hung_up => _ = c.shutdown(fds[1], c.SHUT_RDWR),
            // Nobody reads, so that one of them is taken only in part.
            .cut => {
                const size: c_int = 1;
                _ = c.setsockopt(fds[0], c.SOL_SOCKET, c.SO_SNDBUF, &size, @sizeOf(c_int));
                _ = c.fcntl(fds[0], c.F_SETFL, @as(c_int, c.O_NONBLOCK));
                answer = long[0 .. long.len / 2];
                while (true) {
                    greeter.phase = .prompting;
                    greeter.send(.{ .answer = answer }) catch break;
                    try t.expect(std.mem.allEqual(u8, pages, 0));
                }
            },
            .too_long => answer = &long,
            // These pages it is, and not the stack.
            .too_small => greeter.outbox = pages[0..16],
        }
        greeter.phase = .prompting;
        const result = greeter.answer(answer);
        try t.expect(std.mem.allEqual(u8, pages, 0));
        if (case == .sent) {
            try result;
            var got: [128]u8 = undefined;
            const size = c.read(fds[1], &got, got.len);
            try t.expectEqualStrings("{\"type\":\"answer\",\"response\":\"correct horse \\\"battery\\\"\"}", got[4..@intCast(size)]);
        } else {
            try t.expect(std.meta.isError(result));
            // Nobody is asked again over a connection in an unknown state.
            try t.expect(greeter.client == null and greeter.phase == .idle);
        }
    }
}

test "greeter drains the accepted login on teardown" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const path = try std.fs.path.join(a, &.{ dir, "rediwm", "greeter.state" });
    defer a.free(path);
    var users = [_]User{.{ .name = "tester", .real = "User", .home = "", .uid = 1000 }};
    var sessions = [_]Session{.{ .id = "wayland", .name = "Wayland", .exec = "rediwm", .desktops = "" }};
    const greeter = try std.heap.c_allocator.create(Greeter);
    greeter.* = .{
        .arena = .init(std.heap.c_allocator),
        .io = io,
        .loop = undefined, // No daemon connection or event source in this fixture.
        .users = &users,
        .sessions = &sessions,
        .state_path = path,
        .remembered = &.{.{ "other", "console" }},
    };
    greeter.remember();
    greeter.destroy();
    const saved = try tmp.dir.readFileAlloc(io, "rediwm/greeter.state", a, .limited(1024));
    defer a.free(saved);
    try std.testing.expectEqualStrings("user=tester\nsession.tester=wayland\nsession.other=console\n", saved);
}

fn wrap(index: usize, delta: isize, len: usize) usize {
    const count: isize = @intCast(len);
    return @intCast(@mod(@as(isize, @intCast(index)) + delta, count));
}

fn statePath(a: std.mem.Allocator, environ: std.process.Environ) ![]const u8 {
    if (environ.getPosix("XDG_STATE_HOME")) |dir| if (dir.len > 0) return std.fs.path.join(a, &.{ dir, "rediwm", "greeter.state" });
    const home = environ.getPosix("HOME") orelse return error.NoHome;
    return std.fs.path.join(a, &.{ home, ".local/state/rediwm/greeter.state" });
}

fn loadUsers(a: std.mem.Allocator, io: std.Io) ![]User {
    var range: ws.UidRange = .{};
    if (std.Io.Dir.cwd().readFileAlloc(io, "/etc/login.defs", a, .limited(256 * 1024))) |bytes| {
        range = ws.parseLoginDefs(bytes);
    } else |_| {}
    var users: std.ArrayList(User) = .empty;
    // NSS, not /etc/passwd, so systemd-homed and directory accounts appear.
    c.setpwent();
    defer c.endpwent();
    while (c.getpwent()) |entry| {
        const shell = if (entry.*.pw_shell) |value| std.mem.span(value) else "";
        if (!ws.loginAccount(range, entry.*.pw_uid, shell)) continue;
        const gecos = if (entry.*.pw_gecos) |value| std.mem.span(value) else "";
        const name = try a.dupe(u8, std.mem.span(entry.*.pw_name));
        var duplicate = false;
        for (users.items) |user| duplicate = duplicate or std.mem.eql(u8, user.name, name);
        if (duplicate) continue;
        try users.append(a, .{
            .name = name,
            .real = try a.dupe(u8, gecos[0 .. std.mem.indexOfScalar(u8, gecos, ',') orelse gecos.len]),
            .home = try a.dupe(u8, if (entry.*.pw_dir) |value| std.mem.span(value) else ""),
            .uid = entry.*.pw_uid,
        });
    }
    std.mem.sort(User, users.items, {}, struct {
        fn less(_: void, x: User, y: User) bool {
            return x.uid < y.uid;
        }
    }.less);
    return users.items;
}
