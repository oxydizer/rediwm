//! The Files process's private endpoint (architecture §13, stage S6).
//!
//! One Files process per Wayland display serves a Unix stream socket in the
//! runtime directory. A launch of Files first tries it (`claim`): when a
//! process answers, the launch is handed over as `OpenWindow` and the
//! launcher exits; otherwise the launch becomes that process. The socket name
//! carries a hash of `WAYLAND_DISPLAY`, so a nested session has its own Files,
//! and it stays outside the compositor's `rediwm-*.sock` discovery. A lock
//! file serialises the decision, as for the editor (`editor/instance.zig`).
//!
//! The endpoint thread owns the listening socket and every connection, all
//! non-blocking. It never touches the Manager, a window or the display. An
//! accepted `OpenWindow` goes to the UI thread through a small ring and a
//! wake descriptor (`takeOpen`, `openWakeFd`); the UI thread opens the window.
//! Subscribers (`io_endpoint_subscribers.zig`) read the job table as external
//! consumers of the Service, and `PauseJob`, `ResumeJob` and `CancelJob` go
//! into its external control queue: the Service is all it reaches.
const std = @import("std");
const c = @import("c.zig").api;
const platform = @import("platform");
const wire = @import("io_endpoint_wire.zig");
const io_service = @import("io_service.zig");
const subscribers = @import("io_endpoint_subscribers.zig");

const Allocator = std.mem.Allocator;
const sys = std.posix.system;

/// Connections served at once: launchers come and go, the shell panel stays.
pub const max_connections = 8;
/// Open requests waiting for the UI thread. A burst beyond it is refused with
/// `SERVICE_BUSY`; the launcher then opens a process of its own.
pub const max_pending = 8;
/// Requests read from one connection per pass, so none starves the others.
const requests_per_pass = 8;
/// Unanswered bytes kept for a connection that does not read (a subscriber
/// has its own, larger bound: `subscribers.max_output`).
const max_output = 16 * 1024;
/// A connection that sends no complete request for this long is closed.
const idle_timeout_ms = 10_000;
/// How long a launcher waits for the running process to answer.
const handover_timeout_ms = 2_000;

/// An `OpenWindow` the UI thread turns into a window. Owns its strings.
pub const OpenRequest = struct {
    dir: []u8,
    select: ?[]u8 = null,
    activation_token: ?[]u8 = null,
    job_id: ?u64 = null,
    torrent: ?[]u8 = null,

    pub fn deinit(self: *OpenRequest, allocator: Allocator) void {
        allocator.free(self.dir);
        if (self.torrent) |source| allocator.free(source);
        if (self.select) |path| allocator.free(path);
        if (self.activation_token) |token| allocator.free(token);
        self.* = undefined;
    }

    fn fromWire(allocator: Allocator, open: wire.OpenWindow) !OpenRequest {
        const dir = try allocator.dupe(u8, open.path);
        errdefer allocator.free(dir);
        const select = if (open.select) |path| try allocator.dupe(u8, path) else null;
        errdefer if (select) |path| allocator.free(path);
        const token = if (open.activation_token) |t| try allocator.dupe(u8, t) else null;
        errdefer if (token) |t| allocator.free(t);
        const torrent = if (open.torrent) |source| try allocator.dupe(u8, source) else null;
        return .{ .dir = dir, .select = select, .activation_token = token, .job_id = open.job_id, .torrent = torrent };
    }
};

/// The socket a process of this display serves, and its lock file.
pub const Paths = struct {
    socket: [:0]u8,
    lock: [:0]u8,

    pub fn init(allocator: Allocator, runtime: []const u8, display: []const u8) !Paths {
        const socket = try std.fmt.allocPrintSentinel(allocator, "{s}/files-io-{x}.sock", .{ runtime, std.hash.Wyhash.hash(0, display) }, 0);
        errdefer allocator.free(socket);
        if (socket.len >= @sizeOf(@FieldType(c.struct_sockaddr_un, "sun_path"))) return error.PathTooLong;
        const lock = try std.fmt.allocPrintSentinel(allocator, "{s}.lock", .{socket}, 0);
        return .{ .socket = socket, .lock = lock };
    }

    pub fn fromEnviron(allocator: Allocator, environ: std.process.Environ) !Paths {
        const runtime = environ.getPosix("XDG_RUNTIME_DIR") orelse return error.NoRuntimeDirectory;
        if (!privateDirectory(allocator, runtime)) return error.RuntimeDirectoryNotPrivate;
        return init(allocator, runtime, environ.getPosix("WAYLAND_DISPLAY") orelse "wayland-0");
    }

    pub fn deinit(self: *Paths, allocator: Allocator) void {
        allocator.free(self.socket);
        allocator.free(self.lock);
        self.* = undefined;
    }

    fn sockaddr(self: *const Paths) c.struct_sockaddr_un {
        var result: c.struct_sockaddr_un = std.mem.zeroes(c.struct_sockaddr_un);
        result.sun_family = c.AF_UNIX;
        @memcpy(result.sun_path[0..self.socket.len], self.socket);
        return result;
    }
};

fn privateDirectory(allocator: Allocator, path: []const u8) bool {
    const z = allocator.dupeSentinel(u8, path, 0) catch return false;
    defer allocator.free(z);
    var st: c.struct_stat = undefined;
    return c.lstat(z, &st) == 0 and st.st_mode & c.S_IFMT == c.S_IFDIR and
        st.st_uid == c.getuid() and st.st_mode & 0o077 == 0;
}

/// What a launch is after `claim`.
pub const Claim = union(enum) {
    /// The running process took the launch; this one exits.
    handed_over,
    /// This process is the instance: the listening socket to serve.
    instance: std.posix.fd_t,
    /// No endpoint either way (no private runtime directory, or the running
    /// process did not answer): run on its own, without serving.
    standalone,
};

/// Hands `open` to the running process of this display, or becomes it.
/// Blocking, bounded by `handover_timeout_ms`: it runs before any window.
/// A null `open` (`rediwm-files --service`) wants only a process serving:
/// one that answers is enough, and nothing is sent to it.
pub fn claim(allocator: Allocator, paths: *const Paths, open: ?wire.OpenWindow) Claim {
    const lock = c.open(paths.lock, c.O_CREAT | c.O_RDWR | c.O_CLOEXEC | c.O_NOFOLLOW, @as(c_uint, 0o600));
    if (lock < 0) return .standalone;
    defer _ = c.close(lock);
    if (c.flock(lock, c.LOCK_EX) != 0) return .standalone;
    defer _ = c.flock(lock, c.LOCK_UN);

    const fd = c.socket(c.AF_UNIX, c.SOCK_STREAM | c.SOCK_CLOEXEC, 0);
    if (fd < 0) return .standalone;
    var address = paths.sockaddr();
    if (std.c.connect(fd, @ptrCast(&address), @sizeOf(c.struct_sockaddr_un)) == 0) {
        defer _ = c.close(fd);
        const launch = open orelse return .handed_over;
        return if (handOver(allocator, fd, launch)) .handed_over else .standalone;
    }
    const err = std.posix.errno(@as(c_int, -1));
    if (err != .NOENT and err != .CONNREFUSED) {
        _ = c.close(fd);
        return .standalone;
    }
    // Nobody serves: a socket left by a process that died goes.
    _ = c.unlink(paths.socket);
    const old_mask = c.umask(0o177);
    const bound = std.c.bind(fd, @ptrCast(&address), @sizeOf(c.struct_sockaddr_un)) == 0;
    _ = c.umask(old_mask);
    if (!bound or c.listen(fd, max_connections) != 0 or
        c.fcntl(fd, c.F_SETFL, c.fcntl(fd, c.F_GETFL) | c.O_NONBLOCK) != 0)
    {
        _ = c.close(fd);
        return .standalone;
    }
    return .{ .instance = fd };
}

/// Sends the launch and waits for the answer.
fn handOver(allocator: Allocator, fd: std.posix.fd_t, open: wire.OpenWindow) bool {
    const same_user = if (platform.peer.of(fd)) |peer| peer.uid == c.getuid() else false;
    if (!same_user) return false;
    const id = "launch";
    const line = wire.formatOpenWindow(allocator, id, open) catch return false;
    defer allocator.free(line);
    const deadline = nowMs() + handover_timeout_ms;
    var sent: usize = 0;
    while (sent < line.len) {
        if (!waitFor(fd, c.POLLOUT, deadline)) return false;
        const n = c.send(fd, line[sent..].ptr, line.len - sent, c.MSG_NOSIGNAL);
        if (n <= 0) return false;
        sent += @intCast(n);
    }
    var lines: wire.Lines = .{};
    var out: [wire.max_line]u8 = undefined;
    while (true) {
        if (lines.next(&out) catch return false) |response| return wire.isOk(allocator, response, id);
        if (!waitFor(fd, c.POLLIN, deadline)) return false;
        const room = lines.free();
        const n = c.recv(fd, room.ptr, room.len, 0);
        if (n <= 0) return false;
        lines.commit(@intCast(n));
    }
}

fn waitFor(fd: std.posix.fd_t, events: c_int, deadline: i64) bool {
    while (true) {
        const left = deadline - nowMs();
        if (left <= 0) return false;
        var pfd = [_]c.struct_pollfd{.{ .fd = fd, .events = @intCast(events), .revents = 0 }};
        const rc = c.poll(&pfd, 1, @intCast(left));
        if (rc > 0) return pfd[0].revents & (events | c.POLLHUP | c.POLLERR) != 0;
        if (rc == 0) return false;
        if (std.posix.errno(rc) != .INTR) return false;
    }
}

const nowMs = platform.clock.monotonicMs;

const Connection = struct {
    fd: std.posix.fd_t = -1,
    lines: wire.RequestLines = .{},
    output: std.ArrayList(u8) = .empty,
    last_request_ms: i64 = 0,
    /// When the client last took output, or had none waiting.
    last_drain_ms: i64 = 0,
    /// The connection's external consumer slot, taken by its first
    /// `Subscribe` or `SubmitJob`. Its id is the origin of the jobs it
    /// submits; closing the connection detaches it and touches no job.
    consumer: ?io_service.ExternalHandle = null,
    /// Set once it subscribed: it then stays, without a request timeout.
    subscriber: ?subscribers.Subscriber = null,
    /// Whether its peer may change files (`SubmitJob`): looked up once.
    trust: enum { unknown, local, refused } = .unknown,
    /// It has submitted a job: counted in `Endpoint.submitters` until it
    /// closes.
    submitted: bool = false,
    pending_submit: ?PendingSubmit = null,

    fn active(self: *const Connection) bool {
        return self.fd >= 0;
    }

    fn outputLimit(self: *const Connection) usize {
        return if (self.subscriber != null) subscribers.max_output else max_output;
    }
};

const PendingSubmit = struct {
    id: []u8,
    activation: ?[]u8,

    fn deinit(self: PendingSubmit, allocator: Allocator) void {
        allocator.free(self.id);
        if (self.activation) |token| allocator.free(token);
    }
};

/// The endpoint thread and what it hands the UI thread.
pub const Endpoint = struct {
    allocator: Allocator,
    /// Null in tests of the launch handover alone: no subscribing, no control.
    service: ?*io_service.Service = null,
    listen_fd: std.posix.fd_t = -1,
    /// Removed again when the endpoint stops; null when not ours to remove.
    socket_path: ?[:0]u8 = null,
    stop_fd: std.posix.fd_t = -1,
    open_wake_fd: std.posix.fd_t = -1,
    /// Open connections that have submitted jobs. A windowless process
    /// stays while any is open, so a submitter gets its jobs' final records
    /// (and results) before the process ends; it closes when done.
    /// Written by the endpoint thread, read by the UI thread.
    submitters: std.atomic.Value(u32) = .init(0),
    thread: ?std.Thread = null,
    connections: [max_connections]Connection = @splat(.{}),

    /// Single producer (the endpoint thread), single consumer (the UI thread).
    ring: [max_pending]OpenRequest = undefined,
    head: std.atomic.Value(usize) = .init(0),
    tail: std.atomic.Value(usize) = .init(0),

    /// Serves `listen_fd` (from `claim`), which it now owns. `socket_path`
    /// is unlinked on `stop`.
    pub fn start(self: *Endpoint, allocator: Allocator, listen_fd: std.posix.fd_t, socket_path: []const u8, service: ?*io_service.Service) !void {
        self.* = .{ .allocator = allocator, .listen_fd = listen_fd, .service = service };
        errdefer {
            _ = sys.close(listen_fd);
            self.listen_fd = -1;
        }
        self.socket_path = try allocator.dupeSentinel(u8, socket_path, 0);
        errdefer {
            allocator.free(self.socket_path.?);
            self.socket_path = null;
        }
        self.stop_fd = platform.wake.create() orelse return error.WakeDescriptorCreateFailed;
        errdefer _ = sys.close(self.stop_fd);
        self.open_wake_fd = platform.wake.create() orelse return error.WakeDescriptorCreateFailed;
        errdefer _ = sys.close(self.open_wake_fd);
        self.thread = try std.Thread.spawn(.{}, threadMain, .{self});
    }

    /// Stops serving: the socket goes first, so a launch from now on starts
    /// a process of its own, then the thread and every connection. Idempotent.
    pub fn stop(self: *Endpoint) void {
        const thread = self.thread orelse return;
        if (self.socket_path) |path| {
            _ = c.unlink(path);
            self.allocator.free(path);
            self.socket_path = null;
        }
        signal(self.stop_fd);
        thread.join();
        self.thread = null;
        for (&self.connections) |*conn| if (conn.active()) self.closeConnection(conn);
        _ = sys.close(self.listen_fd);
        self.listen_fd = -1;
    }

    /// After `stop`: frees requests nobody took and the wake descriptors.
    /// Requests accepted before `stop` are still there for `takeOpen` until
    /// then: their launchers were told yes.
    pub fn deinit(self: *Endpoint) void {
        self.stop();
        while (self.takeOpen()) |request| {
            var owned = request;
            owned.deinit(self.allocator);
        }
        if (self.stop_fd >= 0) _ = sys.close(self.stop_fd);
        if (self.open_wake_fd >= 0) _ = sys.close(self.open_wake_fd);
        self.stop_fd = -1;
        self.open_wake_fd = -1;
    }

    /// Whether a connection that submitted jobs is still open. UI thread.
    pub fn holdsSubmitters(self: *const Endpoint) bool {
        return self.submitters.load(.acquire) != 0;
    }

    pub fn serving(self: *const Endpoint) bool {
        return self.thread != null;
    }

    /// Readable while open requests wait (UI thread polls it).
    pub fn openWakeFd(self: *const Endpoint) std.posix.fd_t {
        return self.open_wake_fd;
    }

    /// The next open request, owned by the caller. UI thread; never blocks.
    pub fn takeOpen(self: *Endpoint) ?OpenRequest {
        const tail = self.tail.load(.monotonic);
        if (tail == self.head.load(.acquire)) {
            drain(self.open_wake_fd);
            // A push between the check and the drain must not be lost.
            if (tail == self.head.load(.acquire)) return null;
        }
        const request = self.ring[tail % max_pending];
        self.tail.store(tail + 1, .release);
        return request;
    }

    fn push(self: *Endpoint, request: OpenRequest) bool {
        const head = self.head.load(.monotonic);
        if (head - self.tail.load(.acquire) >= max_pending) return false;
        self.ring[head % max_pending] = request;
        self.head.store(head + 1, .release);
        signal(self.open_wake_fd);
        return true;
    }

    fn threadMain(self: *Endpoint) void {
        var fds: [3 + max_connections]c.struct_pollfd = undefined;
        while (true) {
            fds[0] = .{ .fd = self.stop_fd, .events = c.POLLIN, .revents = 0 };
            fds[1] = .{ .fd = self.listen_fd, .events = c.POLLIN, .revents = 0 };
            // Table changes matter only while someone subscribes.
            const subscribed = for (&self.connections) |*conn| {
                if (conn.active() and (conn.subscriber != null or conn.pending_submit != null)) break true;
            } else false;
            const table_fd = if (self.service) |service| (if (subscribed) service.externalWakeFd() else -1) else -1;
            fds[2] = .{ .fd = table_fd, .events = c.POLLIN, .revents = 0 };
            const now = nowMs();
            var timeout: c_int = -1;
            for (&self.connections, 0..) |*conn, i| {
                fds[3 + i] = .{ .fd = conn.fd, .events = 0, .revents = 0 };
                if (!conn.active()) continue;
                fds[3 + i].events = @intCast(c.POLLIN | @as(c_int, if (conn.output.items.len > 0) c.POLLOUT else 0));
                if (self.deadline(conn)) |at| {
                    const left: c_int = @intCast(std.math.clamp(at - now, 0, std.math.maxInt(c_int)));
                    timeout = if (timeout < 0) left else @min(timeout, left);
                }
            }
            const rc = c.poll(&fds, fds.len, timeout);
            if (rc < 0 and std.posix.errno(rc) != .INTR) return;
            if (fds[0].revents != 0) return;
            if (fds[1].revents & c.POLLIN != 0) self.accept();
            const table_changed = fds[2].revents & c.POLLIN != 0;
            if (table_changed) _ = self.service.?.drainExternalWake();
            const after = nowMs();
            for (&self.connections, 0..) |*conn, i| {
                if (!conn.active()) continue;
                const revents = fds[3 + i].revents;
                if (revents & c.POLLOUT != 0) self.flush(conn, after);
                if (conn.active() and revents & (c.POLLIN | c.POLLHUP | c.POLLERR) != 0) self.serve(conn, after);
                if (conn.active() and table_changed and conn.pending_submit != null) self.pumpPreflight(conn);
                // After a change, or once output drained below the low water.
                if (conn.active() and conn.subscriber != null and (table_changed or revents & c.POLLOUT != 0)) self.pumpSubscriber(conn, after);
                if (conn.active()) if (self.deadline(conn)) |at| if (after >= at) self.closeConnection(conn);
            }
        }
    }

    /// When the connection is closed if nothing happens: a request client
    /// that sends nothing complete, a subscriber that takes no output.
    fn deadline(self: *Endpoint, conn: *const Connection) ?i64 {
        _ = self;
        if (conn.subscriber == null) return conn.last_request_ms + idle_timeout_ms;
        if (conn.output.items.len == 0) return null;
        return conn.last_drain_ms + subscribers.stall_ms;
    }

    fn accept(self: *Endpoint) void {
        while (true) {
            const fd = std.c.accept4(self.listen_fd, null, null, c.SOCK_NONBLOCK | c.SOCK_CLOEXEC);
            if (fd < 0) return;
            const same_user = if (platform.peer.of(fd)) |peer| peer.uid == c.getuid() else false;
            const slot = for (&self.connections) |*conn| {
                if (!conn.active()) break conn;
            } else null;
            if (!same_user or slot == null) {
                _ = sys.close(fd);
                continue;
            }
            const now = nowMs();
            slot.?.* = .{ .fd = fd, .last_request_ms = now, .last_drain_ms = now };
        }
    }

    /// Reads what arrived and answers up to `requests_per_pass` requests.
    fn serve(self: *Endpoint, conn: *Connection, now: i64) void {
        const room = conn.lines.free(self.allocator) catch return self.closeConnection(conn);
        if (room.len > 0) {
            const n = c.recv(conn.fd, room.ptr, room.len, 0);
            if (n == 0) return self.closeConnection(conn);
            if (n < 0) {
                const err = std.posix.errno(n);
                if (err != .AGAIN and err != .INTR) return self.closeConnection(conn);
            } else conn.lines.commit(@intCast(n));
        }
        var served: usize = 0;
        while (served < requests_per_pass) : (served += 1) {
            const line = conn.lines.next() catch {
                // No framing past an overlong line: answer and hang up.
                self.reply(conn, "", .INVALID_REQUEST, "Request too long");
                self.flush(conn, now);
                return self.closeConnection(conn);
            } orelse break;
            conn.last_request_ms = now;
            self.handle(conn, line, now);
            if (!conn.active()) return;
        }
        self.flush(conn, now);
    }

    fn handle(self: *Endpoint, conn: *Connection, line: []const u8, now: i64) void {
        var result = wire.parse(self.allocator, line) catch
            return self.reply(conn, "", .INTERNAL_ERROR, "Out of memory");
        switch (result) {
            .rejected => |*rejection| self.reply(conn, rejection.id(), rejection.code, rejection.message),
            .request => |*parsed| {
                defer parsed.deinit();
                switch (parsed.request) {
                    .open_window => |open| {
                        var request = OpenRequest.fromWire(self.allocator, open) catch
                            return self.reply(conn, parsed.id, .INTERNAL_ERROR, "Out of memory");
                        if (!self.push(request)) {
                            request.deinit(self.allocator);
                            return self.reply(conn, parsed.id, .SERVICE_BUSY, "Too many windows are being opened");
                        }
                        self.replyOk(conn, parsed.id);
                    },
                    .hello => {
                        const line_out = wire.formatHello(self.allocator, parsed.id) catch return self.closeConnection(conn);
                        defer self.allocator.free(line_out);
                        self.queue(conn, line_out);
                    },
                    .submit => |submit| self.submitJob(conn, parsed.id, submit),
                    .subscribe => |scope| {
                        if (self.service == null)
                            return self.reply(conn, parsed.id, .INTERNAL_ERROR, "No job service");
                        if (conn.subscriber != null)
                            return self.reply(conn, parsed.id, .INVALID_STATE, "Already subscribed");
                        const consumer = self.ensureConsumer(conn, parsed.id) orelse return;
                        conn.subscriber = subscribers.Subscriber.init(consumer, scope);
                        // The answer first, then the snapshot.
                        self.replyOk(conn, parsed.id);
                        if (conn.active()) self.pumpSubscriber(conn, now);
                    },
                    .control => |control| {
                        const service = self.service orelse
                            return self.reply(conn, parsed.id, .INTERNAL_ERROR, "No job service");
                        service.sendControl(control.control, control.job_id) catch |err| return switch (err) {
                            error.JobNotFound => self.reply(conn, parsed.id, .JOB_NOT_FOUND, "No such job"),
                            error.InvalidState => self.reply(conn, parsed.id, .INVALID_STATE, "The job has ended"),
                            error.QueueFull, error.ServiceStopping => self.reply(conn, parsed.id, .SERVICE_BUSY, "Try again"),
                        };
                        self.replyOk(conn, parsed.id);
                    },
                    .torrent_control => |control| {
                        const service = self.service orelse
                            return self.reply(conn, parsed.id, .INTERNAL_ERROR, "No job service");
                        service.sendTorrentControl(control.control, control.job_id) catch |err| return switch (err) {
                            error.JobNotFound => self.reply(conn, parsed.id, .JOB_NOT_FOUND, "No such job"),
                            error.InvalidJobKind => self.reply(conn, parsed.id, .INVALID_ARGUMENT, "Job is not a torrent download"),
                            error.QueueFull, error.ServiceStopping => self.reply(conn, parsed.id, .SERVICE_BUSY, "Try again"),
                        };
                        self.replyOk(conn, parsed.id);
                    },
                }
            },
        }
    }

    /// The connection's consumer slot, registered on first use. Null after
    /// answering the request with why there is none.
    fn ensureConsumer(self: *Endpoint, conn: *Connection, id: []const u8) ?io_service.ExternalHandle {
        if (conn.consumer) |existing| return existing;
        const service = self.service orelse {
            self.reply(conn, id, .INTERNAL_ERROR, "No job service");
            return null;
        };
        conn.consumer = service.registerExternal() catch |err| {
            switch (err) {
                error.TooManyConsumers => self.reply(conn, id, .RESOURCE_LIMIT, "Too many clients"),
                else => self.reply(conn, id, .SERVICE_BUSY, "The job service is stopping"),
            }
            return null;
        };
        return conn.consumer;
    }

    /// `SubmitJob`: an owned payload for the Service, admitted with an id
    /// that is the answer. Nothing here touches the filesystem: the planner
    /// checks the paths when the job runs.
    fn submitJob(self: *Endpoint, conn: *Connection, id: []const u8, submit: wire.Submit) void {
        if (conn.trust == .unknown) {
            const sandboxed = platform.peer.sandboxed(conn.fd) catch true;
            conn.trust = if (sandboxed) .refused else .local;
        }
        if (conn.trust == .refused) return self.reply(conn, id, .NOT_ALLOWED, "Sandboxed apps cannot change files through Files");
        const consumer = self.ensureConsumer(conn, id) orelse return;
        const payload = buildPayload(self.allocator, submit) catch
            return self.reply(conn, id, .INTERNAL_ERROR, "Out of memory");
        var command: io_service.Command = .{ .kind = .submit_job, .payload = payload };
        defer command.deinitPayload();
        if (consumer.service.preflight_enabled) {
            self.beginPreflight(conn, consumer, id, submit.activation_token, &command) catch |err| self.replyPreflightError(conn, id, err);
            return;
        }
        const job_id = consumer.submit(&command) catch |err| return switch (err) {
            error.TooManyJobs => self.reply(conn, id, .RESOURCE_LIMIT, "Too many jobs at once"),
            error.QueueFull, error.ServiceStopping, error.ConsumerClosed => self.reply(conn, id, .SERVICE_BUSY, "Try again"),
            error.NotASubmit => self.reply(conn, id, .INTERNAL_ERROR, "Not a submit"),
        };
        self.sendSubmitted(conn, id, submit.activation_token, job_id);
    }

    fn beginPreflight(self: *Endpoint, conn: *Connection, consumer: io_service.ExternalHandle, id: []const u8, activation: ?[]const u8, command: *io_service.Command) !void {
        if (conn.pending_submit != null) return error.QueueFull;
        const request_id = try self.allocator.dupe(u8, id);
        errdefer self.allocator.free(request_id);
        const token = if (activation) |value| try self.allocator.dupe(u8, value) else null;
        errdefer if (token) |value| self.allocator.free(value);
        try consumer.beginPreflight(command);
        conn.pending_submit = .{ .id = request_id, .activation = token };
        _ = self.submitters.fetchAdd(1, .acq_rel);
    }

    fn pumpPreflight(self: *Endpoint, conn: *Connection) void {
        const result = conn.consumer.?.takePreflight() orelse return;
        const pending = conn.pending_submit.?;
        conn.pending_submit = null;
        defer pending.deinit(self.allocator);
        defer {
            _ = self.submitters.fetchSub(1, .acq_rel);
            signal(self.open_wake_fd);
        }
        if (result) |id| self.sendSubmitted(conn, pending.id, pending.activation, id) else |err| self.replyPreflightError(conn, pending.id, err);
    }

    fn replyPreflightError(self: *Endpoint, conn: *Connection, id: []const u8, err: anyerror) void {
        switch (err) {
            error.QueueFull, error.ServiceBusy, error.ServiceStopping, error.ConsumerClosed => self.reply(conn, id, .SERVICE_BUSY, "Try again"),
            error.TooManyJobs, error.ReservationCapacity, error.OutOfMemory => self.reply(conn, id, .RESOURCE_LIMIT, "Too many jobs at once"),
            else => self.reply(conn, id, .NOT_ALLOWED, @errorName(err)),
        }
    }

    fn sendSubmitted(self: *Endpoint, conn: *Connection, id: []const u8, activation: ?[]const u8, job_id: io_service.JobId) void {
        if (activation) |token| if (self.service) |service| service.setHostActivation(token);
        if (!conn.submitted) {
            conn.submitted = true;
            _ = self.submitters.fetchAdd(1, .acq_rel);
        }
        const line = wire.formatSubmitted(self.allocator, id, job_id) catch return self.closeConnection(conn);
        defer self.allocator.free(line);
        self.queue(conn, line);
    }

    fn pumpSubscriber(self: *Endpoint, conn: *Connection, now: i64) void {
        if (!conn.subscriber.?.pump(self.allocator, &conn.output)) return self.closeConnection(conn);
        self.flush(conn, now);
    }

    fn replyOk(self: *Endpoint, conn: *Connection, id: []const u8) void {
        const line = wire.formatOk(self.allocator, id) catch return self.closeConnection(conn);
        defer self.allocator.free(line);
        self.queue(conn, line);
    }

    fn reply(self: *Endpoint, conn: *Connection, id: []const u8, code: wire.ErrorCode, message: []const u8) void {
        const line = wire.formatError(self.allocator, id, code, message) catch return self.closeConnection(conn);
        defer self.allocator.free(line);
        self.queue(conn, line);
    }

    /// Appends an answer; a client that lets its output pile up is dropped
    /// (contract §9.3), never waited for.
    fn queue(self: *Endpoint, conn: *Connection, line: []const u8) void {
        if (conn.output.items.len + line.len > conn.outputLimit()) return self.closeConnection(conn);
        conn.output.appendSlice(self.allocator, line) catch return self.closeConnection(conn);
    }

    fn flush(self: *Endpoint, conn: *Connection, now: i64) void {
        if (conn.output.items.len == 0) {
            conn.last_drain_ms = now;
            return;
        }
        while (conn.output.items.len > 0) {
            const n = c.send(conn.fd, conn.output.items.ptr, conn.output.items.len, c.MSG_NOSIGNAL | c.MSG_DONTWAIT);
            if (n < 0) {
                const err = std.posix.errno(n);
                if (err == .AGAIN or err == .INTR) return;
                return self.closeConnection(conn);
            }
            if (n == 0) return;
            conn.output.replaceRangeAssumeCapacity(0, @intCast(n), &.{});
            conn.last_drain_ms = now;
        }
    }

    fn closeConnection(self: *Endpoint, conn: *Connection) void {
        if (conn.subscriber) |*subscriber| subscriber.deinit(self.allocator);
        if (conn.consumer) |*consumer| consumer.close();
        if (conn.pending_submit) |pending| {
            pending.deinit(self.allocator);
            _ = self.submitters.fetchSub(1, .acq_rel);
            signal(self.open_wake_fd);
        }
        if (conn.submitted) {
            _ = self.submitters.fetchSub(1, .acq_rel);
            // A windowless process may be waiting on its last submitter.
            signal(self.open_wake_fd);
        }
        conn.lines.deinit(self.allocator);
        conn.output.deinit(self.allocator);
        _ = sys.close(conn.fd);
        conn.* = .{};
    }
};

/// The engine request a `SubmitJob` stands for (contract §3.4).
fn buildPayload(allocator: Allocator, submit: wire.Submit) !*io_service.OwnedPayload {
    const payload = switch (submit.operation) {
        .copy, .move => try io_service.OwnedPayload.createTransfer(allocator, if (submit.operation == .move) .move else .copy, submit.destination.?, submit.sources),
        // A copy into the sources' own folder gets free names: a duplicate.
        .duplicate => try io_service.OwnedPayload.createTransfer(allocator, .copy, std.fs.path.dirname(submit.sources[0]).?, submit.sources),
        .trash, .delete => try io_service.OwnedPayload.createDeletion(allocator, if (submit.operation == .trash) .trash else .delete, submit.sources, null),
    };
    switch (payload.data) {
        .transfer => |*transfer| transfer.conflict_policy = submit.conflicts,
        else => {},
    }
    if (submit.tag) |tag| payload.setClientTag(tag) catch unreachable; // checked by the parser
    payload.report_results = true;
    return payload;
}

fn signal(fd: std.posix.fd_t) void {
    const one: u64 = 1;
    _ = sys.write(fd, std.mem.asBytes(&one), @sizeOf(u64));
}

fn drain(fd: std.posix.fd_t) void {
    var value: u64 = 0;
    _ = sys.read(fd, std.mem.asBytes(&value), @sizeOf(u64));
}
