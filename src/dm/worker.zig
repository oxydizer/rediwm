//! The rediwm-dm worker process (`rediwm-dm --worker <fd>`).
//! Runs as root and owns one PAM handle for its whole life: it authenticates,
//! then opens the logind session, forks the greeter or user session child,
//! and closes the PAM session when that child is gone. SIGTERM (from the
//! daemon, or its death through PR_SET_PDEATHSIG) ends the child's process
//! group, escalating to SIGKILL, so no greeter or session outlives its worker.
const std = @import("std");
const linux = std.os.linux;
const proto = @import("proto.zig");

const c = @import("c");
const platform = @import("platform");

pub const pam_handle_t = opaque {};

extern "c" fn rediwm_pam_start(service: [*:0]const u8, user: [*:0]const u8, confdir: ?[*:0]const u8, ctrl_fd: c_int) ?*pam_handle_t;
extern "c" fn rediwm_pam_authenticate(pamh: *pam_handle_t) c_int;
extern "c" fn rediwm_pam_acct_mgmt(pamh: *pam_handle_t) c_int;
extern "c" fn rediwm_pam_setcred(pamh: *pam_handle_t, flags: c_int) c_int;
extern "c" fn rediwm_pam_putenv(pamh: *pam_handle_t, nameval: [*:0]const u8) c_int;
extern "c" fn rediwm_pam_open_session(pamh: *pam_handle_t) c_int;
extern "c" fn rediwm_pam_close_session(pamh: *pam_handle_t) c_int;
extern "c" fn rediwm_pam_end(pamh: *pam_handle_t, status: c_int) c_int;
extern "c" fn rediwm_pam_getenvlist(pamh: *pam_handle_t) ?[*:null]?[*:0]u8;
extern "c" fn rediwm_pam_strerror(pamh: *pam_handle_t, err: c_int) [*:0]const u8;

const VaultRelay = opaque {};
extern "c" fn rediwm_login_capture_pair(fds: *[2]c_int) c_int;
extern "c" fn rediwm_login_relay_start_installed(capture_fd: c_int) ?*VaultRelay;
extern "c" fn rediwm_login_relay_name(relay: ?*VaultRelay) ?[*:0]const u8;
extern "c" fn rediwm_login_relay_fd(relay: ?*VaultRelay) c_int;
extern "c" fn rediwm_login_relay_remaining(relay: ?*VaultRelay) c_int;
extern "c" fn rediwm_login_relay_dispatch(relay: ?*VaultRelay, session: linux.pid_t, uid: u32) c_int;
extern "c" fn rediwm_login_relay_retire(relay: ?*VaultRelay) void;
extern "c" fn rediwm_login_relay_free(relay: ?*VaultRelay) void;

const PAM_SUCCESS: c_int = 0;
const PAM_ESTABLISH_CRED: c_int = 0x0002;
const PAM_DELETE_CRED: c_int = 0x0004;

/// How long a session gets to exit after SIGTERM before SIGKILL.
const stop_grace_ms = 5000;
const default_path = @import("install_paths").search_path;

fn report(fd: c_int, tag: proto.Report, text: []const u8) void {
    proto.writeFrameParts(fd, &.{ &.{@intFromEnum(tag)}, text }) catch {};
}

pub fn runWorker(ctrl_fd: c_int, greeter_fd: c_int, confdir: ?[]const u8, is_test: bool) !u8 {
    platform.process.dieWithParent(.TERM);

    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var frame_buf: [proto.max_frame]u8 = undefined;
    const init = try std.json.parseFromSliceLeaky(proto.Init, a, try proto.readFrame(ctrl_fd, &frame_buf), .{ .allocate = .alloc_always });
    const is_greeter = std.mem.eql(u8, init.class, "greeter");
    const user_z = try a.dupeSentinel(u8, init.user, 0);
    const confdir_z: ?[*:0]const u8 = if (confdir) |value| (try a.dupeSentinel(u8, value, 0)).ptr else null;

    const pamh = rediwm_pam_start((try a.dupeSentinel(u8, init.service, 0)).ptr, user_z.ptr, confdir_z, ctrl_fd) orelse {
        report(ctrl_fd, .failed, "pam_start failed");
        return 1;
    };
    var pam_status: c_int = PAM_SUCCESS;
    defer _ = rediwm_pam_end(pamh, pam_status);

    // The optional PAM adapter sees this root-only socket pair. Neither
    // endpoint survives the session fork. Failure never changes login.
    var capture = [2]c_int{ -1, -1 };
    defer for (&capture) |*fd| {
        if (fd.* >= 0) _ = linux.close(fd.*);
    };
    if (!is_test and !is_greeter and std.mem.eql(u8, init.service, "rediwm-dm")) {
        if (rediwm_login_capture_pair(&capture) == 0) {
            var text: [80]u8 = undefined;
            if (std.fmt.bufPrintSentinel(&text, "REDIWM_VAULT_PAM_FD={d}", .{capture[1]}, 0)) |entry| {
                _ = rediwm_pam_putenv(pamh, entry.ptr);
            } else |_| {}
        }
    }

    pam_status = rediwm_pam_authenticate(pamh);
    if (pam_status != PAM_SUCCESS) {
        report(ctrl_fd, .denied, std.mem.span(rediwm_pam_strerror(pamh, pam_status)));
        return 1;
    }
    pam_status = rediwm_pam_acct_mgmt(pamh);
    if (pam_status != PAM_SUCCESS) {
        report(ctrl_fd, .failed, std.mem.span(rediwm_pam_strerror(pamh, pam_status)));
        return 1;
    }
    report(ctrl_fd, .auth_ok, "");

    // The daemon cancels by closing the socket.
    const start_bytes = proto.readFrame(ctrl_fd, &frame_buf) catch return 0;
    const start = try std.json.parseFromSliceLeaky(proto.Start, a, start_bytes, .{ .allocate = .alloc_always });
    const vt = if (start.vt != 0) start.vt else init.vt;

    // pam_systemd reads these when registering the logind session.
    _ = rediwm_pam_putenv(pamh, "XDG_SESSION_TYPE=wayland");
    _ = rediwm_pam_putenv(pamh, if (is_greeter) "XDG_SESSION_CLASS=greeter" else "XDG_SESSION_CLASS=user");
    _ = rediwm_pam_putenv(pamh, "XDG_SEAT=seat0");
    _ = rediwm_pam_putenv(pamh, (try std.fmt.allocPrintSentinel(a, "XDG_VTNR={d}", .{vt}, 0)).ptr);
    if (start.desktop.len > 0) _ = rediwm_pam_putenv(pamh, (try std.fmt.allocPrintSentinel(a, "XDG_SESSION_DESKTOP={s}", .{start.desktop}, 0)).ptr);

    pam_status = rediwm_pam_setcred(pamh, PAM_ESTABLISH_CRED);
    if (pam_status != PAM_SUCCESS) {
        report(ctrl_fd, .session_failed, std.mem.span(rediwm_pam_strerror(pamh, pam_status)));
        return 1;
    }
    defer _ = rediwm_pam_setcred(pamh, PAM_DELETE_CRED);
    pam_status = rediwm_pam_open_session(pamh);
    if (pam_status != PAM_SUCCESS) {
        report(ctrl_fd, .session_failed, std.mem.span(rediwm_pam_strerror(pamh, pam_status)));
        return 1;
    }
    defer _ = rediwm_pam_close_session(pamh);

    // Only the canonical Clint password login can get a rendezvous. The
    // adapter's packet is never passed to the login shell or compositor.
    const acct = account(a, user_z);
    const relay = if (capture[0] >= 0 and acct.found and acct.uid != 0 and
        std.mem.eql(u8, start.desktop, "rediwm-clint-experimental"))
        rediwm_login_relay_start_installed(capture[0])
    else
        null;
    defer rediwm_login_relay_free(relay);
    _ = rediwm_pam_putenv(pamh, "REDIWM_VAULT_PAM_FD");
    for (&capture) |*fd| {
        if (fd.* >= 0) _ = linux.close(fd.*);
        fd.* = -1;
    }

    // From here on, termination signals mean "end the session", read through
    // a signalfd. The child restores an empty mask before exec.
    var mask = linux.sigemptyset();
    for ([_]linux.SIG{ .TERM, .INT, .HUP }) |sig| linux.sigaddset(&mask, sig);
    _ = linux.sigprocmask(linux.SIG.BLOCK, &mask, null);
    const signal_fd = linux.signalfd(-1, &mask, linux.SFD.CLOEXEC);
    if (linux.errno(signal_fd) != .SUCCESS) {
        report(ctrl_fd, .session_failed, "signalfd failed");
        return 1;
    }

    // The session writes one byte here once its first frame is on screen.
    var ready = [2]i32{ -1, -1 };
    if (start.ready and linux.errno(linux.pipe2(&ready, .{ .CLOEXEC = true })) != .SUCCESS) ready = .{ -1, -1 };
    const env = try sessionEnv(a, pamh, init.user, start.desktops, greeter_fd >= 0, start.login_started_ns, ready[1] >= 0, start.splash, rediwm_login_relay_name(relay));
    const fork_rc = linux.fork();
    if (linux.errno(fork_rc) != .SUCCESS) {
        report(ctrl_fd, .session_failed, "fork failed");
        return 1;
    }
    const pid: linux.pid_t = @intCast(fork_rc);
    if (pid == 0) execSession(a, vt, start.exec, user_z, env, greeter_fd, ready[1], is_test, is_greeter);
    if (ready[1] >= 0) _ = linux.close(ready[1]);

    report(ctrl_fd, .session_started, "");
    const status = supervise(pid, @intCast(signal_fd), ctrl_fd, ready[0], relay, acct.uid);
    var buf: [32]u8 = undefined;
    report(ctrl_fd, .session_ended, std.fmt.bufPrint(&buf, "{d}", .{status}) catch "");
    return 0;
}

/// Waits for the session child. A termination signal ends its process group
/// (SIGTERM, then SIGKILL after `stop_grace_ms`); returns the wait status.
/// Waits for the session, forwarding a stop signal, and reports the bytes it
/// writes on `ready_fd` (or -1): `V` as `session_vt`, `R` as `session_ready`,
/// `L` as `session_leaving`.
fn supervise(pid: linux.pid_t, signal_fd: i32, ctrl_fd: c_int, ready_fd: i32, relay: ?*VaultRelay, uid: u32) u32 {
    var ready = ready_fd;
    defer if (ready >= 0) {
        _ = linux.close(ready);
    };
    if (platform.child.Handle.open(pid)) |process| {
        defer process.close();
        var deadline: ?i64 = null;
        var killed = false;
        while (true) {
            const vault_timeout = rediwm_login_relay_remaining(relay);
            var fds = [_]linux.pollfd{
                .{ .fd = process.fd, .events = linux.POLL.IN, .revents = 0 },
                .{ .fd = signal_fd, .events = linux.POLL.IN, .revents = 0 },
                .{ .fd = ready, .events = linux.POLL.IN, .revents = 0 },
                .{ .fd = rediwm_login_relay_fd(relay), .events = linux.POLL.IN, .revents = 0 },
            };
            const stop_timeout: i32 = if (deadline) |at| @intCast(@max(0, at - monotonicMs())) else -1;
            const timeout: i32 = if (vault_timeout < 0) stop_timeout else if (stop_timeout < 0) vault_timeout else @min(vault_timeout, stop_timeout);
            const result = linux.poll(&fds, fds.len, timeout);
            if (linux.errno(result) == .INTR) continue;
            if (linux.errno(result) != .SUCCESS) break;
            if (fds[0].revents != 0) break;
            if (fds[2].revents != 0) {
                var bytes: [8]u8 = undefined;
                const got = linux.read(ready, &bytes, bytes.len);
                var done = linux.errno(got) != .SUCCESS or got == 0;
                if (!done) for (bytes[0..got]) |byte| switch (byte) {
                    'V' => report(ctrl_fd, .session_vt, ""),
                    'R' => report(ctrl_fd, .session_ready, ""),
                    'L' => {
                        rediwm_login_relay_retire(relay);
                        report(ctrl_fd, .session_leaving, "");
                        done = true;
                    },
                    else => done = true,
                };
                // After `L` (or EOF, or anything else) nothing more is read.
                if (done) {
                    _ = linux.close(ready);
                    ready = -1;
                }
                continue;
            }
            if (fds[1].revents != 0) {
                rediwm_login_relay_retire(relay);
                var info: linux.signalfd_siginfo = undefined;
                _ = linux.read(signal_fd, std.mem.asBytes(&info).ptr, @sizeOf(linux.signalfd_siginfo));
                if (deadline == null) {
                    signalGroup(pid, .TERM);
                    deadline = monotonicMs() + stop_grace_ms;
                }
            } else if (deadline != null and monotonicMs() >= deadline.? and !killed) {
                signalGroup(pid, .KILL);
                killed = true;
                deadline = null;
            } else if (deadline == null and fds[3].revents & linux.POLL.IN != 0) {
                _ = rediwm_login_relay_dispatch(relay, pid, uid);
            }
        }
    } else |_| {}
    var status: u32 = 0;
    while (linux.errno(linux.waitpid(pid, @ptrCast(&status), 0)) == .INTR) {}
    return status;
}

/// The child called setsid, so its pid is also its process group.
fn signalGroup(pid: linux.pid_t, sig: linux.SIG) void {
    _ = linux.kill(-pid, sig);
    _ = linux.kill(pid, sig);
}

const monotonicMs = platform.clock.monotonicMs;

const Account = struct { home: [:0]const u8, shell: [:0]const u8, uid: u32, gid: u32, found: bool };

fn account(a: std.mem.Allocator, user_z: [:0]const u8) Account {
    var buf: [16384]u8 = undefined;
    var passwd: c.struct_passwd = undefined;
    var res: ?*c.struct_passwd = null;
    if (c.getpwnam_r(user_z.ptr, &passwd, &buf, buf.len, &res) != 0 or res == null)
        return .{ .home = "/", .shell = "/bin/sh", .uid = 0, .gid = 0, .found = false };
    const home = if (passwd.pw_dir) |pw_dir| std.mem.span(pw_dir) else "/";
    const shell = if (passwd.pw_shell) |pw_shell| std.mem.span(pw_shell) else "";
    return .{
        .home = a.dupeSentinel(u8, home, 0) catch "/",
        .shell = a.dupeSentinel(u8, if (shell.len > 0) shell else "/bin/sh", 0) catch "/bin/sh",
        .uid = passwd.pw_uid,
        .gid = passwd.pw_gid,
        .found = true,
    };
}

/// The child's environment: PAM's (XDG_RUNTIME_DIR, XDG_SESSION_ID...) plus
/// the account's identity. Keys we set ourselves are never taken from PAM.
fn sessionEnv(a: std.mem.Allocator, pamh: *pam_handle_t, user: []const u8, desktops: []const u8, greeter: bool, login_started_ns: u64, ready: bool, splash: bool, rendezvous: ?[*:0]const u8) ![:null]?[*:0]const u8 {
    const user_z = try a.dupeSentinel(u8, user, 0);
    const acct = account(a, user_z);
    const owned = [_][]const u8{ "HOME", "USER", "LOGNAME", "SHELL", "XDG_CURRENT_DESKTOP", "REDIWM_GREETER_FD", "REDIWM_LOGIN_STARTED_NS", "REDIWM_DM_READY_FD", "REDIWM_DM_SPLASH", "REDIWM_VAULT_PAM_FD", "REDIWM_VAULT_LOGIN_RENDEZVOUS" };
    var list: std.ArrayList(?[*:0]const u8) = .empty;
    var has_path = false;
    if (rediwm_pam_getenvlist(pamh)) |pam_env| {
        var i: usize = 0;
        while (pam_env[i]) |entry| : (i += 1) {
            const text = std.mem.span(entry);
            const key = text[0 .. std.mem.indexOfScalar(u8, text, '=') orelse text.len];
            var skip = false;
            for (owned) |k| skip = skip or std.mem.eql(u8, key, k);
            if (skip) continue;
            has_path = has_path or std.mem.eql(u8, key, "PATH");
            try list.append(a, entry);
        }
    }
    try list.append(a, try std.fmt.allocPrintSentinel(a, "HOME={s}", .{acct.home}, 0));
    try list.append(a, try std.fmt.allocPrintSentinel(a, "USER={s}", .{user}, 0));
    try list.append(a, try std.fmt.allocPrintSentinel(a, "LOGNAME={s}", .{user}, 0));
    try list.append(a, try std.fmt.allocPrintSentinel(a, "SHELL={s}", .{acct.shell}, 0));
    if (!has_path) try list.append(a, "PATH=" ++ default_path);
    if (desktops.len > 0) try list.append(a, try std.fmt.allocPrintSentinel(a, "XDG_CURRENT_DESKTOP={s}", .{desktops}, 0));
    if (greeter) try list.append(a, "REDIWM_GREETER_FD=3");
    // The greeter's connection holds fd 3.
    if (ready) try list.append(a, if (greeter) "REDIWM_DM_READY_FD=4" else "REDIWM_DM_READY_FD=3");
    if (splash) try list.append(a, "REDIWM_DM_SPLASH=1");
    if (!greeter and login_started_ns != 0) try list.append(a, try std.fmt.allocPrintSentinel(a, "REDIWM_LOGIN_STARTED_NS={d}", .{login_started_ns}, 0));
    // This is a non-secret random socket name. Allocation failure leaves
    // the worker locked; ordinary session startup must still succeed.
    if (rendezvous) |name| {
        if (std.fmt.allocPrintSentinel(a, "REDIWM_VAULT_LOGIN_RENDEZVOUS={s}", .{std.mem.span(name)}, 0)) |entry| {
            list.append(a, entry.ptr) catch {};
        } else |_| {}
    }
    return list.toOwnedSliceSentinel(a, null);
}

/// The forked child: becomes the session and never returns. Everything it
/// needs was allocated before fork.
fn execSession(
    a: std.mem.Allocator,
    vt: u32,
    exec: []const u8,
    user_z: [:0]const u8,
    env: [:null]?[*:0]const u8,
    greeter_fd: c_int,
    ready_fd: i32,
    is_test: bool,
    is_greeter: bool,
) noreturn {
    // Default dispositions and an empty mask, whatever systemd (SIGPIPE
    // ignored) or the worker (termination signals blocked) had.
    const default: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.DFL }, .mask = linux.sigemptyset(), .flags = 0 };
    var sig: u32 = 1;
    while (sig < 65) : (sig += 1) switch (@as(linux.SIG, @enumFromInt(sig))) {
        .KILL, .STOP => {},
        else => |signal| _ = linux.sigaction(signal, &default, null),
    };
    const empty = linux.sigemptyset();
    _ = linux.sigprocmask(linux.SIG.SETMASK, &empty, null);
    _ = linux.setsid();

    const acct = account(a, user_z);
    if (!is_test) {
        const tty = std.fmt.allocPrintSentinel(a, "/dev/tty{d}", .{vt}, 0) catch linux.exit_group(1);
        const tty_rc = linux.open(tty.ptr, .{ .ACCMODE = .RDWR }, 0);
        const tty_fd: c_int = if (linux.errno(tty_rc) == .SUCCESS) @intCast(tty_rc) else -1;
        if (tty_fd >= 0) {
            _ = c.ioctl(tty_fd, c.TIOCSCTTY, @as(c_int, 0));
            // The greeter keeps the worker's stdout/stderr (rediwm-dm's
            // journal); nothing on a graphical VT would ever be seen.
            for (0..@as(usize, if (is_greeter) 1 else 3)) |fd| _ = c.dup2(tty_fd, @intCast(fd));
            if (tty_fd > 2) _ = c.close(tty_fd);
        }
        if (!acct.found) linux.exit_group(1);
        if (!is_greeter) @import("appearance.zig").provision(acct.uid, acct.gid) catch |err| {
            std.log.warn("cannot prepare login appearance: {s}", .{@errorName(err)});
        };
        if (c.initgroups(user_z.ptr, acct.gid) != 0) linux.exit_group(1);
        if (c.setgid(acct.gid) != 0 or c.setuid(acct.uid) != 0) linux.exit_group(1);
        if (c.getuid() != acct.uid or c.geteuid() != acct.uid or c.getgid() != acct.gid or c.getegid() != acct.gid) linux.exit_group(1);
    }
    _ = c.chdir(acct.home.ptr);

    // Beyond stdio a session inherits only these, in this order: the
    // greeter's daemon socket, then the ready pipe (a login session's, or a
    // greeter's started beside a leaving session).
    // Both are copied above the slots before either is placed, so placing
    // one never closes the other.
    var high = [2]c_int{ -1, -1 };
    for ([_]c_int{ greeter_fd, ready_fd }, &high) |kept, *copy| {
        if (kept < 0) continue;
        copy.* = c.fcntl(kept, c.F_DUPFD, @as(c_int, 16));
        if (copy.* < 0) linux.exit_group(1);
    }
    var next: c_int = 3;
    for (high) |copy| {
        if (copy < 0) continue;
        _ = c.dup2(copy, next);
        _ = linux.fcntl(next, linux.F.SETFD, 0);
        next += 1;
    }
    _ = linux.close_range(@intCast(next), std.math.maxInt(linux.fd_t), .{ .UNSHARE = false, .CLOEXEC = false });

    if (is_greeter) {
        // Nothing the greeter runs needs to gain privileges (power actions
        // ask logind over D-Bus), so no setuid/file-capability exec may.
        // User sessions keep them for sudo and pkexec.
        platform.process.noNewPrivileges() catch linux.exit_group(1);
        const cmd = a.dupeSentinel(u8, exec, 0) catch linux.exit_group(1);
        const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", cmd.ptr };
        _ = linux.execve("/bin/sh", &argv, env.ptr);
    } else {
        // A login shell reads the profile, and interprets Exec's quoting.
        const cmd = std.fmt.allocPrintSentinel(a, "exec {s}", .{exec}, 0) catch linux.exit_group(1);
        const argv = [_:null]?[*:0]const u8{ acct.shell.ptr, "-l", "-c", cmd.ptr };
        _ = linux.execve(acct.shell.ptr, &argv, env.ptr);
    }
    linux.exit_group(127);
}
