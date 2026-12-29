const std = @import("std");

const wlr = @import("wlroots");

const Server = @import("Server.zig");
const icon_theme = @import("icon_theme.zig");
const ui_theme = @import("ui").theme;

/// Debug builds check every allocation: a double free or a free of memory
/// from another allocator panics with both stack traces, and leaks are logged
/// when the compositor exits. Optimized builds (what gets installed) use libc.
pub const gpa = @import("memory").gpa;
pub const CompositorError = Server.CompositorError;

const log = std.log.scoped(.compositor);

// Optional global override. Physical displays otherwise choose their own scale;
// nested/headless outputs default to 1x (host density is not reliably exposed).
const scale_env = "REDIWM_SCALE";

fn isGreeter(argv: []const [*:0]const u8) bool {
    return argv.len >= 2 and std.mem.eql(u8, std.mem.span(argv[1]), "--greeter");
}

pub fn main(init: std.process.Init) void {
    // Every client, helper and autostart item would inherit root. rediwm-dm
    // and rediwm-session run the compositor as the logged-in user; seat
    // access comes from logind, so root is never needed.
    if (std.c.getuid() == 0 or std.c.geteuid() == 0) {
        log.err("refusing to run as root; start rediwm as a regular user", .{});
        std.process.exit(1);
    }
    // Before any thread or child exists (KWin does this first in main): a
    // distribution may set CAP_SYS_NICE ambient, and no child may inherit it.
    // Real time inherited across exec (a restart, a late RTKit grant) has lost
    // the runtime guard's handler: drop it, or guard it, or do not start.
    @import("platform").scheduling.lowerAmbientNiceCapability();
    if (@import("platform").scheduling.supports_elevation) {
        if (@import("scheduling.zig").protectInheritedScheduling(.{})) |inherited| {
            if (inherited == .guarded) log.warn("cannot leave inherited real-time scheduling; running it under the runtime guard", .{});
        } else |_| {
            log.err("cannot safely isolate inherited scheduling; refusing to start", .{});
            std.process.exit(1);
        }
    }
    @import("memory").tuneForLongRunning();

    // Xwayland and other helper clients communicate over sockets. If one
    // dies between readiness and event dispatch, a write must report EPIPE
    // to wlroots instead of terminating the whole compositor with SIGPIPE.
    const ignore_sigpipe: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.PIPE, &ignore_sigpipe, null);

    @import("session/activation.zig").setSessionFdInheritance(init.minimal.environ, false);
    // Unbuffered stderr is four writes a line, and wlroots' debug level is over a
    // thousand lines before a login screen that everything is waiting for.
    wlr.log.init(if (isGreeter(init.minimal.args.vector)) .info else .debug, null);
    // Runs last, on a normal exit only: restarts exec and fatal paths exit.
    defer if (@import("builtin").mode == .debug) {
        if (@import("memory").deinit()) log.err("memory leaks reported above", .{});
    };

    // Remember the installed pathname before an update unlinks this executable.
    const executable = std.process.executablePathAlloc(init.io, gpa) catch |err| {
        log.err("could not resolve restart executable: {}", .{err});
        std.process.exit(1);
    };
    defer gpa.free(executable);
    const args = init.minimal.args.vector;
    const argv = gpa.allocSentinel(?[*:0]const u8, args.len, null) catch {
        std.process.exit(1);
    };
    defer gpa.free(argv);
    for (args, 0..) |arg, i| argv[i] = arg;

    var next: Next = .restart;
    while (true) {
        next = start(init, next) catch |err| {
            log.err("compositor failed to start: {s}", .{@errorName(err)});
            std.process.exit(1);
        };
        restarted = true;
        switch (next) {
            .quit => return,
            .retry_gles, .retry_gles_locked => continue,
            .restart => {},
        }
        // start's defers have released the seat and removed the IPC/Wayland sockets.
        // exec keeps the scheduling policy but not the runtime guard's handler:
        // exec only from verified normal scheduling and with no RTKit request
        // that may still land; otherwise restart in place with the guard kept.
        if (!@import("scheduling.zig").restartMayExec()) {
            log.warn("restarting in place: an RTKit request may still be applied", .{});
            continue;
        }
        @import("platform").scheduling.setNormal() catch {
            log.err("restarting in place: cannot return to normal scheduling before exec", .{});
            continue;
        };
        @import("session/activation.zig").setSessionFdInheritance(init.minimal.environ, true);
        const environ = restartedEnviron(init.minimal.environ);
        const result = std.c.execve(executable.ptr, argv.ptr, environ.slice.ptr);
        @import("session/activation.zig").setSessionFdInheritance(init.minimal.environ, false);
        log.err("restart execve failed ({t}); restoring the current compositor", .{std.posix.errno(result)});
    }
}

/// This process already ran a compositor, so the next one is no login.
var restarted = false;

/// The user has just signed in: not a nested session, nor a compositor that
/// was started again after a crash or an update.
pub fn isFreshLogin(environ: std.process.Environ) bool {
    return !restarted and @import("session/launch_policy.zig").freshLogin(environ);
}

/// For exec, which must work even without memory for the marker.
fn restartedEnviron(environ: std.process.Environ) std.process.Environ.Block {
    var map = environ.createMap(std.heap.c_allocator) catch return environ.block;
    map.put(@import("session/launch_policy.zig").restarted_env, "1") catch return environ.block;
    return map.createPosixBlock(std.heap.c_allocator, .{}) catch environ.block;
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

const Next = enum { quit, restart, retry_gles, retry_gles_locked };

fn start(init: std.process.Init, mode: Next) !Next {
    @import("startup.zig").initOrigin(init.minimal.environ);
    const theme_path = ui_theme.resolvePath(init.minimal.environ);
    const argv = init.minimal.args.vector;
    // `rediwm --greeter` is rediwm-dm's greeter: no IPC, no autostart, no
    // command, and the lock screen stays up until rediwm-dm starts a session.
    const greeter = isGreeter(argv);
    // The greeter writes nothing under $HOME, and GLES2 drivers keep a shader
    // cache in ~/.cache. So every program it builds is a full compile on each
    // start (tens of ms): it builds only those it draws with (server/setup.zig).
    if (greeter and setenv("MESA_SHADER_CACHE_DISABLE", "true", 0) != 0) return error.OutOfMemory;
    // glvnd would otherwise load the NVIDIA EGL stack on every machine, GPU or
    // not. Must run before the backend (and so EGL) starts.
    @import("gl_vendor.zig").skipAbsentNvidia(init.io, init.minimal.environ);

    var server: Server = undefined;
    try server.init(
        readScale(init.minimal.environ),
        // Never freed: icon service workers read it until the process exits.
        // libc rather than `gpa`, so Debug leak reports leave it out.
        try icon_theme.resolveConfig(std.heap.c_allocator, init.minimal.environ),
        init.io,
        init.minimal.environ,
        theme_path,
        init.minimal.args.vector,
        greeter,
        mode == .retry_gles or mode == .retry_gles_locked,
    );
    // Process-lifetime caches, emptied after the scene has dropped its buffers.
    defer @import("ui").text.deinit();
    defer @import("panel_buffer.zig").PanelBuffer.drainPool();
    defer @import("ui").shell_icons.deinitPack();
    defer @import("desktop/watcher.zig").deinitIcons();
    defer @import("icon_cache.zig").deinit();
    defer @import("chrome_plate.zig").deinit();
    defer @import("app_key.zig").deinit();
    defer server.deinit();
    if (!greeter) server.desktop_state_writes.start(server.io) catch |err|
        log.warn("start desktop state writer: {s}", .{@errorName(err)});
    if (!greeter or server.config_watcher != null) server.config_disk = @import("config_runtime/disk.zig").Disk.create(&server) catch |err| blk: {
        log.warn("start config disk worker: {s}", .{@errorName(err)});
        break :blk null;
    };
    if (!greeter) @import("audio/sounds.zig").start(&server) catch |err|
        log.warn("event sounds are off: {s}", .{@errorName(err)});
    if (!greeter) server.layout_jobs = @import("config_runtime/layout_jobs.zig").Worker.start(&server) catch |err| blk: {
        log.warn("start named-layout worker: {s}", .{@errorName(err)});
        break :blk null;
    };
    server.initMedia();

    var buf: [11]u8 = undefined;
    const socket = server.wl_server.addSocketAuto(&buf) catch return error.SocketCreateFailed;
    @import("startup.zig").markSocketReady();

    if (!greeter) {
        server.initIpc(socket) catch |err| {
            log.err("failed to initialize IPC server: {}", .{err});
        };
        if (server.ipc != null) @import("startup.zig").markIpcReady();
    }
    defer server.deinitIpc();

    if (greeter) {
        @import("session/lock.zig").Lock.startGreeter(&server) catch |err| {
            log.err("cannot start the greeter: {}", .{err});
            return error.GreeterStartFailed;
        };
    } else if (mode == .retry_gles_locked or @import("session/activation.zig").takeLockRequest(init.minimal.environ)) {
        // rediwm-session restarts a compositor that crashed while locked this
        // way: locked before the first frame, or not at all.
        _ = @import("session/lock.zig").Lock.create(&server, .builtin) catch |err| {
            log.err("cannot restore the lock after a crash: {}", .{err});
            return error.LockRestoreFailed;
        };
        log.info("restarted after a crash while locked; the session stays locked", .{});
    }
    if (!server.greeter_mode and @import("session/activation.zig").takeRequest(init.minimal.environ, "renderer-fallback"))
        server.renderer_fallback = true;
    server.reveal.arm(&server);
    try server.startup_tasks.start(&server);
    try server.session_startup.start(&server);
    if (server.session_startup.failure) |err| return err;

    // After startup work, so its bursts never meet the real-time limit; runs
    // before `server.deinit` (defers unwind in reverse).
    const elevation = @import("scheduling.zig").Elevation.start(gpa, server.wl_server.getEventLoop(), init.minimal.environ, greeter) catch null;
    defer if (elevation) |state| state.destroy();

    log.info("Running compositor on WAYLAND_DISPLAY={s}", .{socket});
    if (!server.renderer_device_lost) server.wl_server.run();
    if (server.session_startup.retry_gles)
        return if (server.locker != null) .retry_gles_locked else .retry_gles;
    if (server.renderer_device_lost) return error.RendererDeviceLost;
    if (server.startup_tasks.failure) |err| return err;
    if (server.session_startup.failure) |err| return err;
    return if (server.restart_requested) .restart else .quit;
}

fn readScale(environ: std.process.Environ) ?f32 {
    const text = environ.getPosix(scale_env) orelse return null;
    if (std.mem.eql(u8, text, "auto")) return null;
    const value = std.fmt.parseFloat(f32, text) catch {
        log.err("readScale: ignoring " ++ scale_env ++ "={s}: not a number", .{text});
        return null;
    };
    if (!(value > 0) or value > 16) {
        log.err("readScale: ignoring " ++ scale_env ++ "={s}: out of range", .{text});
        return null;
    }
    log.info("rendering outputs at scale {d}", .{value});
    return value;
}
