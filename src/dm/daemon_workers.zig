//! Launching the greeter and login workers.

const std = @import("std");
const linux = std.os.linux;
const proto = @import("proto.zig");
const dm_ipc = @import("dm_ipc");
const platform = @import("platform");
const c = @import("c");
const monotonicMs = platform.clock.monotonicMs;
const daemon_mod = @import("daemon.zig");
const Daemon = daemon_mod.Daemon;
const Worker = daemon_mod.Worker;
const WorkerKind = daemon_mod.WorkerKind;
const check = daemon_mod.check;

pub fn startWorker(self: *Daemon, kind: WorkerKind, user: []const u8) !void {
    // [0] stays here, [1] goes to the worker.
    var fds = [4]i32{ -1, -1, -1, -1 };
    errdefer for (fds) |fd| if (fd >= 0) {
        _ = linux.close(fd);
    };
    _ = try check(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, fds[0..2]));
    if (kind == .greeter) _ = try check(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, fds[2..4]));
    const client: ?*dm_ipc.Client = if (kind == .greeter) try self.gpa.create(dm_ipc.Client) else null;
    errdefer if (client) |created| self.gpa.destroy(created);

    const pid: linux.pid_t = @intCast(try check(linux.fork()));
    if (pid == 0) self.execWorker(fds[1], fds[3]);
    var reaped = false;
    errdefer if (!reaped) {
        _ = linux.kill(pid, .KILL);
    };
    for ([_]usize{ 1, 3 }) |i| if (fds[i] >= 0) {
        _ = linux.close(fds[i]);
        fds[i] = -1;
    };

    self.children.add(self.gpa, pid) catch |err| {
        _ = linux.kill(pid, .KILL);
        var status: u32 = 0;
        while (linux.errno(linux.wait4(pid, @ptrCast(&status), 0, null)) == .INTR) {}
        reaped = true;
        return err;
    };
    const worker: Worker = .{ .pid = pid, .ctrl = fds[0] };
    var buf: [1024]u8 = undefined;
    try proto.writeJson(worker.ctrl, &buf, proto.Init{
        .service = switch (kind) {
            .greeter => "rediwm-greeter",
            .login => "rediwm-dm",
            .autologin => "rediwm-dm-autologin",
        },
        .user = user,
        .vt = self.config.vt,
        .class = if (kind == .greeter) "greeter" else "user",
    });
    const conn = fds[2];
    fds = .{ -1, -1, -1, -1 };

    switch (kind) {
        .greeter => {
            const created = client.?;
            created.* = .fromFd(conn);
            _ = c.mlock(&created.buf, created.buf.len);
            self.greeter = worker;
            self.greeter_conn = created;
            self.relay.greeter_fd = conn;
            self.greeter_started_at = monotonicMs();
        },
        .login, .autologin => {
            self.user = worker;
            self.user_autologin = kind == .autologin;
            self.relay.worker_fd = worker.ctrl;
        },
    }
}

/// The forked child: becomes `rediwm-dm --worker`. Only the fds passed on
/// the command line survive the exec.
pub fn execWorker(self: *Daemon, ctrl_fd: i32, greeter_fd: i32) noreturn {
    const empty = linux.sigemptyset();
    _ = linux.sigprocmask(linux.SIG.SETMASK, &empty, null);
    _ = linux.fcntl(ctrl_fd, linux.F.SETFD, 0);
    if (greeter_fd >= 0) _ = linux.fcntl(greeter_fd, linux.F.SETFD, 0);

    var ctrl_buf: [16]u8 = undefined;
    var greeter_buf: [16]u8 = undefined;
    var confdir_buf: [std.fs.max_path_bytes:0]u8 = undefined;
    var args: [8:null]?[*:0]const u8 = @splat(null);
    var count: usize = 0;
    for ([_]?[*:0]const u8{
        "rediwm-dm",
        "--worker",
        (std.fmt.bufPrintSentinel(&ctrl_buf, "{d}", .{ctrl_fd}, 0) catch linux.exit_group(1)).ptr,
    }) |arg| {
        args[count] = arg;
        count += 1;
    }
    if (greeter_fd >= 0) {
        args[count] = "--greeter-fd";
        args[count + 1] = (std.fmt.bufPrintSentinel(&greeter_buf, "{d}", .{greeter_fd}, 0) catch linux.exit_group(1)).ptr;
        count += 2;
    }
    if (self.confdir) |dir| {
        args[count] = "--confdir";
        args[count + 1] = (std.fmt.bufPrintSentinel(&confdir_buf, "{s}", .{dir}, 0) catch linux.exit_group(1)).ptr;
        count += 2;
    }
    if (self.is_test) args[count] = "--test";
    platform.exe.execSelf(&args, @ptrCast(std.c.environ));
    linux.exit_group(127);
}
