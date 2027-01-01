//! Vulkan capability checking must not initialize or destroy a second renderer
//! in the running GLES compositor. The helper checks the same GPU but owns
//! all driver state and buffers. Its exit status is the only reply.
const std = @import("std");
const builtin = @import("builtin");
const wl = @import("wayland").server.wl;
const platform = @import("platform");
const Child = @import("../session/child.zig");
const Server = @import("../Server.zig");
const log = std.log.scoped(.renderer_probe);
const allocator = std.heap.c_allocator;

extern fn rediwm_vulkan_built() bool;
extern fn rediwm_vulkan_probe_node(c_int, *u64) ?[*:0]u8;
extern fn rediwm_vulkan_probe_run([*:0]const u8, u64) c_int;

// Pending is not evidence of support; an inconclusive check isn't evidence
// of its absence either. Startup retains its verified renderer/fallback path.
pub const Availability = enum { supported, unsupported, pending, unknown };
const timeout_ms = 5000;

pub const Probe = struct {
    attempted: bool = false,
    timed_out: bool = false,
    child: ?*Child = null,
    timer: ?*wl.EventSource = null,

    pub fn available(self: *Probe, server: *Server) Availability {
        if (server.vulkan_available) |known| return if (known) .supported else .unsupported;
        if (!rediwm_vulkan_built() or server.renderer.getDrmFd() < 0) {
            server.vulkan_available = false;
            return .unsupported;
        }
        if (self.child != null and !self.timed_out) return .pending;
        if (self.attempted) return .unknown;
        self.attempted = true;
        self.start(server) catch |err| {
            log.warn("isolated Vulkan capability check could not start: {s}", .{@errorName(err)});
            return .unknown;
        };
        return .pending;
    }

    fn start(self: *Probe, server: *Server) !void {
        // Only metadata from the live renderer's fd is read. A fresh open of
        // its actual render node and a new allocator happen after exec.
        var identity: u64 = undefined;
        const node = rediwm_vulkan_probe_node(server.renderer.getDrmFd(), &identity) orelse return error.NoRenderNode;
        defer std.c.free(node);
        var device_text: [32]u8 = undefined;
        const device = try std.fmt.bufPrint(&device_text, "{d}", .{identity});
        var parent_text: [32]u8 = undefined;
        const parent = try std.fmt.bufPrint(&parent_text, "{d}", .{std.c.getpid()});
        // Resolve the running executable, not PATH or an installed pathname
        // which may now name a binary replaced by a package update.
        const executable: []const u8 = switch (builtin.os.tag) {
            .linux => "/proc/self/exe",
            .freebsd => "/proc/curproc/file",
            else => return error.Unsupported,
        };
        var original = try server.environ.createMap(allocator);
        defer original.deinit();
        var env = std.process.Environ.Map.init(allocator);
        defer env.deinit();
        var entries = original.iterator();
        while (entries.next()) |entry| {
            if (graphicsEnvironment(entry.key_ptr.*))
                try env.put(entry.key_ptr.*, entry.value_ptr.*);
        }

        const loop = server.wl_server.getEventLoop();
        const timer = try loop.addTimer(*Server, timeout, server);
        errdefer timer.remove();
        try timer.timerUpdate(timeout_ms);
        const spawned = try std.process.spawn(server.io, .{
            .argv = &.{ executable, "--internal-vulkan-probe", std.mem.span(node), device, parent },
            .environ_map = &env,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        const pid = spawned.id orelse return error.NoChild;
        const child = Child.watch(allocator, loop, pid, server, completed) catch |err| {
            // No watch was installed; nobody else can collect this child.
            // This is the existing failure path used for untracked children.
            platform.child.killAndReap(pid);
            return err;
        };
        self.timer = timer;
        self.child = child;
        log.info("checking Vulkan support in isolated process {d}", .{pid});
    }

    fn clearTimer(self: *Probe) void {
        if (self.timer) |timer| timer.remove();
        self.timer = null;
    }

    pub fn deinit(self: *Probe) void {
        self.clearTimer();
        if (self.child) |child| {
            self.child = null;
            child.detach();
            child.signal(.KILL);
            // One bounded drain on shutdown; the usual child exit callback
            // reaps asynchronous exits. Never block indefinitely in a GPU
            // driver or call a callback into the Server during teardown.
            var fds = [_]std.c.pollfd{.{ .fd = child.handle.fd, .events = std.c.POLL.IN, .revents = 0 }};
            _ = std.c.poll(&fds, 1, 250);
            if (!child.dispatch()) log.warn("Vulkan capability helper still exiting after bounded drain", .{});
        }
    }
};

fn refresh(server: *Server) void {
    if (server.shutting_down or server.locker != null) return;
    if (server.input.open_control_center) |cc| cc.refresh();
}

fn timeout(server: *Server) c_int {
    const self = &server.vulkan_probe;
    self.clearTimer();
    self.timed_out = true;
    if (self.child) |child| child.signal(.KILL);
    log.warn("isolated Vulkan capability check timed out", .{});
    refresh(server);
    return 0;
}

fn completed(owner: ?*anyopaque, child: *Child, status: ?u32) void {
    const server: *Server = @ptrCast(@alignCast(owner.?));
    const self = &server.vulkan_probe;
    if (self.child != child) return;
    self.child = null;
    self.clearTimer();
    if (self.timed_out) return;
    server.vulkan_available = decodeStatus(status);
    if (server.vulkan_available) |supported| {
        log.info("isolated Vulkan capability check: {s}", .{if (supported) "available" else "unavailable"});
    } else log.warn("isolated Vulkan capability check inconclusive", .{});
    refresh(server);
}

fn decodeStatus(status: ?u32) ?bool {
    const value = status orelse return null;
    if (!std.posix.W.IFEXITED(value)) return null;
    return switch (std.posix.W.EXITSTATUS(value)) {
        0 => true,
        1 => false,
        else => null,
    };
}

// Retain the user's driver/ICD configuration and discovery paths. Do not
// propagate session-bus addresses, compositor sockets, credentials, activation
// or supervisor fds, or unrelated environment. The helper never initializes
// a desktop or connects to a user session.
fn graphicsEnvironment(key: []const u8) bool {
    for ([_][]const u8{
        "HOME", "XDG_CONFIG_HOME", "XDG_CONFIG_DIRS", "XDG_CACHE_HOME",
        "XDG_DATA_HOME", "XDG_DATA_DIRS", "LD_LIBRARY_PATH", "DRI_PRIME",
        "EGL_PLATFORM", "WLR_RENDERER_ALLOW_SOFTWARE", "WLR_RENDERER_FORCE_SOFTWARE",
    }) |name| if (std.mem.eql(u8, key, name)) return true;
    for ([_][]const u8{
        "VK_", "__VK_", "MESA_", "RADV_", "AMD_", "INTEL_", "NVIDIA_", "__NV_",
        "NOUVEAU_", "GALLIUM_", "RUSTICL_", "ZINK_",
        "__GL_", "__GLX_", "__EGL_", "GBM_", "LIBGL_",
    }) |prefix| if (std.mem.startsWith(u8, key, prefix)) return true;
    return false;
}

pub fn maybeRunHelper(args: []const [*:0]const u8) void {
    if (args.len < 2 or !std.mem.eql(u8, std.mem.span(args[1]), "--internal-vulkan-probe")) return;
    // main already rejects root and drops ambient nice capability. A helper
    // must not inherit the compositor's real-time scheduling or gain privilege.
    if (args.len != 5) std.process.exit(2);
    platform.scheduling.setNormal() catch std.process.exit(2);
    platform.process.noNewPrivileges() catch std.process.exit(2);
    const identity = std.fmt.parseInt(u64, std.mem.span(args[3]), 10) catch std.process.exit(2);
    const parent = std.fmt.parseInt(std.posix.pid_t, std.mem.span(args[4]), 10) catch std.process.exit(2);
    platform.process.dieWithParent(.KILL);
    if (parent <= 1 or std.c.getppid() != parent) std.process.exit(2);
    // The C entry point closes inherited non-stdio fds before opening the
    // fresh render node (and the helper has only ignored stdio).
    std.process.exit(@intCast(rediwm_vulkan_probe_run(args[2], identity)));
}

test "isolated probe exit status does not confuse failure to probe with unsupported" {
    try std.testing.expectEqual(@as(?bool, true), decodeStatus(0));
    try std.testing.expectEqual(@as(?bool, false), decodeStatus(1 << 8));
    try std.testing.expectEqual(@as(?bool, null), decodeStatus(2 << 8));
    try std.testing.expectEqual(@as(?bool, null), decodeStatus(9));
    try std.testing.expectEqual(@as(?bool, null), decodeStatus(null));
}

test "isolated probe environment carries graphics configuration only" {
    for ([_][]const u8{ "VK_DRIVER_FILES", "VK_ICD_FILENAMES", "VK_LOADER_DRIVERS_SELECT", "MESA_VK_DEVICE_SELECT", "DRI_PRIME", "__NV_PRIME_RENDER_OFFLOAD", "GBM_BACKEND" }) |key|
        try std.testing.expect(graphicsEnvironment(key));
    for ([_][]const u8{ "WAYLAND_DISPLAY", "DISPLAY", "DBUS_SESSION_BUS_ADDRESS", "XDG_RUNTIME_DIR", "REDIWM_DM_READY_FD", "REDIWM_GREETER_FD", "SSH_AUTH_SOCK", "LD_PRELOAD" }) |key|
        try std.testing.expect(!graphicsEnvironment(key));
}
