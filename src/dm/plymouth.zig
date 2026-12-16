//! Plymouth hands the screen to the first greeter or autologin session
//! (`plans/greeter-handover.md`, "Boot" and stage 5), the way GDM does it.
//!
//! Plymouth 26 frees its framebuffer with RMFB, which turns the display off
//! while that framebuffer is still on a plane. So it must not quit before the
//! next owner has drawn:
//!
//! 1. `plymouth --ping`: is it running at all? If not, nothing changes.
//!    Running without a graphical splash (no `splash` on the kernel command
//!    line, so details mode over the console): `plymouth quit`, then the old
//!    order. The console's framebuffer must never be inherited.
//! 2. `plymouth deactivate`: it stops drawing and drops DRM master; its frame
//!    stays on screen and its VT stays in graphics mode. The first greeter
//!    (or autologin session) starts with `REDIWM_DM_SPLASH` and fades out of
//!    that frame (`output/inherit.zig`).
//! 3. `plymouth quit --retain-splash` once that owner is on screen
//!    (`greeter_ready`, or an autologin session's `session_ready`). Its RMFB
//!    then hits a framebuffer no plane shows.
//!
//! The daemon never blocks: each command is a child in its `platform.child`
//! set, and a timer bounds every wait. Anything unexpected quits Plymouth and
//! leaves the old order (blanked VT, owner from black).
const std = @import("std");
const linux = std.os.linux;
const platform = @import("platform");

const log = std.log.scoped(.rediwm_dm);

const command_paths = [_][*:0]const u8{ "/usr/bin/plymouth", "/bin/plymouth", "/usr/sbin/plymouth", "/sbin/plymouth" };
/// How long `--ping` may take before the daemon goes on without the splash.
const ping_timeout_ms = 3000;
/// How long `deactivate` may take. Plymouth first lets the theme go idle
/// (two-step finishes its animation), which took over 3 s on the owner's
/// host; GDM waits for it without a bound. The splash stays up meanwhile.
const deactivate_timeout_ms = 10_000;
/// How long the splash may wait for its owner's first frame. Greeter start
/// compiles its shaders uncached, so this is generous.
const owner_timeout_ms = 20_000;

pub const Phase = enum {
    /// Not installed or not running: the daemon behaves as without Plymouth.
    absent,
    probing,
    deactivating,
    /// Deactivated: its frame is on screen and waits for the next owner's.
    held,
    /// Asked to quit.
    gone,
};

/// What the daemon learns once the probe or the deactivation is over.
pub const Settled = enum {
    /// The splash is on screen and nobody draws: start the owner with
    /// `REDIWM_DM_SPLASH`, without blanking the VT.
    held,
    /// No splash to keep: blank the VT and start the owner as before.
    absent,
};

pub const Quit = enum {
    /// The VT stays in graphics mode; the next owner draws over it.
    retain_splash,
    /// The daemon is stopping: Plymouth gives the VT back to the console.
    restore_console,
};

pub const Plymouth = struct {
    phase: Phase = .absent,
    path: ?[*:0]const u8 = null,
    /// The `--ping` or `deactivate` command while it runs.
    pending: ?linux.pid_t = null,
    /// Bounds the current wait; -1 until `start` finds Plymouth.
    timer_fd: i32 = -1,
    deactivate_started_ms: i64 = 0,
    /// The kernel command line to judge the splash by; null reads
    /// `/proc/cmdline` (tests set it).
    cmdline: ?[]const u8 = null,

    /// Before the first greeter or autologin. True: wait for `exited` or
    /// `expired` to return `Settled`. False: no Plymouth, go on at once.
    pub fn start(self: *Plymouth, children: *platform.child.Set, gpa: std.mem.Allocator) bool {
        const path = for (command_paths) |path| {
            if (linux.errno(linux.access(path, linux.X_OK)) == .SUCCESS) break path;
        } else return false;
        return self.startWith(path, children, gpa);
    }

    /// `start` with the `plymouth` binary at `path`.
    pub fn startWith(self: *Plymouth, path: [*:0]const u8, children: *platform.child.Set, gpa: std.mem.Allocator) bool {
        self.path = path;
        const timer = linux.timerfd_create(.MONOTONIC, .{ .CLOEXEC = true, .NONBLOCK = true });
        if (linux.errno(timer) != .SUCCESS) return false;
        self.timer_fd = @intCast(timer);
        self.pending = self.spawn(children, gpa, &.{"--ping"}) orelse return false;
        self.phase = .probing;
        self.arm(ping_timeout_ms);
        return true;
    }

    pub fn deinit(self: *Plymouth) void {
        if (self.timer_fd >= 0) _ = linux.close(self.timer_fd);
        self.timer_fd = -1;
    }

    /// The splash is on screen, deactivated, waiting for its owner.
    pub fn held(self: *const Plymouth) bool {
        return self.phase == .held;
    }

    /// A child of the daemon exited. Non-null once the probe or the
    /// deactivation is over.
    pub fn exited(self: *Plymouth, children: *platform.child.Set, gpa: std.mem.Allocator, exit: platform.child.Set.Exit) ?Settled {
        const pid = self.pending orelse return null;
        if (pid != exit.pid) return null;
        self.pending = null;
        const ok = if (exit.status) |status| linux.W.IFEXITED(status) and linux.W.EXITSTATUS(status) == 0 else false;
        switch (self.phase) {
            .probing => {
                if (!ok) {
                    self.phase = .absent;
                    self.arm(0);
                    return .absent;
                }
                // Running without a graphical splash (details mode): its
                // renderers were never loaded, so the console's framebuffer
                // is on screen, and nobody else quits it (the unit conflicts
                // with plymouth-quit.service).
                if (!self.graphical()) {
                    log.info("plymouth runs without a graphical splash; it quits and the VT is blanked", .{});
                    self.quit(children, gpa, .restore_console);
                    return .absent;
                }
                self.pending = self.spawn(children, gpa, &.{"deactivate"}) orelse {
                    self.quit(children, gpa, .retain_splash);
                    return .absent;
                };
                self.phase = .deactivating;
                self.deactivate_started_ms = platform.clock.monotonicMs();
                self.arm(deactivate_timeout_ms);
                return null;
            },
            .deactivating => {
                // GDM does not check this either: a failed deactivate still
                // leaves the splash, and the owner takes master or fails.
                if (!ok) log.warn("plymouth deactivate failed; starting over the splash anyway", .{});
                log.info("plymouth is deactivated after {d} ms; its frame stays up for the first greeter", .{platform.clock.monotonicMs() - self.deactivate_started_ms});
                self.phase = .held;
                self.arm(owner_timeout_ms);
                return .held;
            },
            .absent, .held, .gone => return null,
        }
    }

    /// The timer fired. Non-null when a probe or deactivation ran out.
    pub fn expired(self: *Plymouth, children: *platform.child.Set, gpa: std.mem.Allocator) ?Settled {
        var expirations: u64 = 0;
        _ = linux.read(self.timer_fd, std.mem.asBytes(&expirations).ptr, 8);
        switch (self.phase) {
            .probing, .deactivating => {
                log.warn("plymouth did not answer {t} in {d} ms; going on without the splash", .{ self.phase, @as(u32, if (self.phase == .probing) ping_timeout_ms else deactivate_timeout_ms) });
                self.pending = null;
                self.quit(children, gpa, .retain_splash);
                return .absent;
            },
            .held => {
                log.warn("nothing reported its first frame over the splash within {d} ms; plymouth quits", .{owner_timeout_ms});
                self.quit(children, gpa, .retain_splash);
                return null;
            },
            .absent, .gone => return null,
        }
    }

    /// Asks Plymouth to quit, unless it is absent or already asked. The
    /// command is reaped like any other child; nobody waits for it.
    pub fn quit(self: *Plymouth, children: *platform.child.Set, gpa: std.mem.Allocator, how: Quit) void {
        if (self.phase == .absent or self.phase == .gone) return;
        if (self.phase == .held) log.info("plymouth quits ({t})", .{how});
        self.phase = .gone;
        self.pending = null;
        self.arm(0);
        const args: []const [*:0]const u8 = switch (how) {
            .retain_splash => &.{ "quit", "--retain-splash" },
            .restore_console => &.{"quit"},
        };
        _ = self.spawn(children, gpa, args);
    }

    fn graphical(self: *const Plymouth) bool {
        if (self.cmdline) |text| return graphicalSplash(text);
        var buf: [4096]u8 = undefined;
        const fd = linux.open("/proc/cmdline", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        if (linux.errno(fd) != .SUCCESS) return true;
        defer _ = linux.close(@intCast(fd));
        const len = linux.read(@intCast(fd), &buf, buf.len);
        if (linux.errno(len) != .SUCCESS) return true;
        return graphicalSplash(buf[0..len]);
    }

    fn spawn(self: *Plymouth, children: *platform.child.Set, gpa: std.mem.Allocator, args: []const [*:0]const u8) ?linux.pid_t {
        const path = self.path orelse return null;
        var argv: [4:null]?[*:0]const u8 = @splat(null);
        argv[0] = path;
        for (args, 1..) |arg, i| argv[i] = arg;
        const result = linux.fork();
        if (linux.errno(result) != .SUCCESS) {
            log.warn("cannot start plymouth {s}", .{args[0]});
            return null;
        }
        const pid: linux.pid_t = @intCast(result);
        if (pid == 0) {
            // The daemon blocks SIGTERM and SIGINT for its signalfd.
            const empty = linux.sigemptyset();
            _ = linux.sigprocmask(linux.SIG.SETMASK, &empty, null);
            _ = linux.execve(path, &argv, @ptrCast(std.c.environ));
            linux.exit_group(127);
        }
        children.add(gpa, pid) catch {
            platform.child.killAndReap(pid);
            return null;
        };
        return pid;
    }

    fn arm(self: *Plymouth, ms: u32) void {
        if (self.timer_fd < 0) return;
        const spec: linux.itimerspec = .{
            .it_interval = .{ .sec = 0, .nsec = 0 },
            .it_value = .{ .sec = @intCast(ms / 1000), .nsec = @intCast(@as(u64, ms % 1000) * std.time.ns_per_ms) },
        };
        _ = linux.timerfd_settime(self.timer_fd, .{}, &spec, null);
    }
};

/// Whether Plymouth shows its graphical splash for this kernel command line,
/// as its `plymouth_should_show_default_splash` decides: single-user and
/// `splash=verbose` mean details; `rhgb`, `splash`, `splash=silent` or
/// `plymouth.graphical` mean the theme. Without one, Plymouth skips its
/// renderers and the console stays on screen.
pub fn graphicalSplash(cmdline: []const u8) bool {
    const has = struct {
        fn arg(text: []const u8, name: []const u8) bool {
            var words = std.mem.tokenizeAny(u8, text, " \t\n");
            while (words.next()) |word| if (std.mem.eql(u8, word, name)) return true;
            return false;
        }
    }.arg;
    for ([_][]const u8{ "single", "1", "s", "S", "-S", "splash=verbose" }) |name|
        if (has(cmdline, name)) return false;
    for ([_][]const u8{ "rhgb", "splash", "splash=silent", "plymouth.graphical" }) |name|
        if (has(cmdline, name)) return true;
    return false;
}

test graphicalSplash {
    try std.testing.expect(graphicalSplash("initrd=x quiet splash amdgpu.seamless=1 plymouth.hdr\n"));
    try std.testing.expect(graphicalSplash("rhgb quiet"));
    try std.testing.expect(!graphicalSplash("quiet amdgpu.seamless=1\n"));
    try std.testing.expect(!graphicalSplash("quiet splash single"));
    try std.testing.expect(!graphicalSplash("quiet splash=verbose"));
    try std.testing.expect(!graphicalSplash("quiet nosplash"));
}
