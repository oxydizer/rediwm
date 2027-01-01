//! One short-lived, unprivileged inventory request. The compositor owns the
//! live session facts. Blocking discovery and optional benchmarks run elsewhere.
const std = @import("std");
const c = @import("c");
const wl = @import("wayland").server.wl;
const settings = @import("../../ipc/protocol_settings.zig");
const platform = @import("platform");
const build_info = @import("build_info");
const Child = @import("../../session/child.zig");
const panel = @import("../panel.zig");
const a = std.heap.c_allocator;
const protocol = @import("../../system_info/protocol.zig");
pub const Tab = protocol.Tab;
pub const Action = protocol.Action;
pub const Group = protocol.Group;
pub const Reply = protocol.Reply;
const Display = protocol.Display;

fn request(cc: *panel.ControlCenter, action: Action, choice: usize, session: settings.State) ![]u8 {
    const state = &cc.system_info;
    const facts = session.diagnostics orelse settings.Diagnostics{};
    const displays = try a.alloc(Display, session.outputs.len);
    defer a.free(displays);
    for (session.outputs, displays) |output, *display| {
        display.* = .{
            .width = output.width,
            .height = output.height,
            .refresh = output.refresh_mhz,
            .scale = output.scale,
            .enabled = output.enabled,
            .vrr = if (std.mem.eql(u8, facts.backend, "native")) null else output.adaptive_sync_supported,
            .adaptive = output.adaptive_sync_active,
            .allowed = output.scanout_allowed,
            .scanout = output.direct_scanout,
            .backend = if (output.backend.len > 0) output.backend else facts.backend,
        };
    }
    const battery = session.power;
    var buffer: [16384]u8 = undefined;
    const memory = @import("../../system_monitor/proc.zig").memoryTotals(&buffer);
    return std.json.Stringify.valueAlloc(a, protocol.Request{
        .tab = state.tab,
        .action = action,
        .choice = choice,
        .format = state.format,
        .benchmarks = state.benchmarks,
        .version = build_info.version,
        .commit = build_info.commit,
        .date = build_info.date,
        .zig = @import("builtin").zig_version_string,
        .renderer = facts.renderer,
        .fallback = session.renderer_fallback,
        .backend = facts.backend,
        .displays = displays,
        .gl_renderer = facts.gl_renderer,
        .gl_version = facts.gl_version,
        .gtk_colors = cc.server.config.compositor.follow_app_colors,
        .qt_colors = facts.qt_colors,
        .xwayland = facts.xwayland,
        .drm = facts.drm,
        .dmabuf = facts.dmabuf,
        .battery = battery.battery,
        .charge = battery.percent,
        .health = battery.health,
        .uptime = @divTrunc(platform.clock.bootMs(), 1000),
        .ram = if (memory) |value| value.total else null,
        .cpu_frame = .{ .avg_ms = facts.cpu_ms, .samples = facts.cpu_samples },
        .gpu_elapsed = .{ .avg_ms = facts.gpu_ms, .samples = facts.gpu_samples },
        .timing = .{ .frame_time_ms = facts.interval_ms, .missed_frames = facts.missed },
    }, .{});
}

// Called only for our own unreaped child spawned with pgid = 0. Settings
// may destroy its event loop before the exit watch can clean up descendants.
fn killProbeGroup(pid: platform.child.Pid) void {
    if (pid > 1 and c.getpgid(pid) == pid) platform.child.signalGroup(pid, .KILL);
}

pub const Client = struct {
    child: ?*Child = null,
    source: ?*wl.EventSource = null,
    timer: ?*wl.EventSource = null,
    fd: c_int = -1,
    bytes: std.ArrayList(u8) = .empty,
    failed: bool = false,
    action: Action = .load,
    choice: usize = 0,
    query: ?i64 = null,

    pub fn busy(self: *const Client) bool {
        return self.query != null or self.child != null;
    }

    pub fn cancel(self: *Client) void {
        if (self.source) |source| source.remove();
        if (self.timer) |timer| timer.remove();
        if (self.fd >= 0) _ = c.close(self.fd);
        if (self.child) |child| {
            killProbeGroup(child.pid);
            child.signal(.KILL);
            child.detach();
        }
        self.bytes.deinit(a);
        self.* = .{};
    }

    pub fn start(self: *Client, cc: *panel.ControlCenter, action: Action, choice: usize) !void {
        if (cc.server.locker != null) return error.Locked;
        self.action = action;
        self.choice = choice;
        const link = &cc.server.link;
        if (!link.connected()) return self.spawn(cc, .{});
        // Older compositors may not understand the optional diagnostics.
        // A late answer cannot restart a canceled job or replace another tab.
        errdefer self.cancel();
        self.timer = try cc.server.wl_server.getEventLoop().addTimer(*panel.ControlCenter, stateTimeout, cc);
        try self.timer.?.timerUpdate(1500);
        self.query = try link.requestDiagnostics();
    }

    fn stateTimeout(cc: *panel.ControlCenter) c_int {
        cc.system_info.client.received(cc, cc.server.state);
        return 0;
    }

    pub fn received(self: *Client, cc: *panel.ControlCenter, session: settings.State) void {
        if (self.timer) |timer| timer.remove();
        self.timer = null;
        self.query = null;
        self.spawn(cc, session) catch {
            self.cancel();
            cc.system_info.message = @import("i18n").tr("Could not start rediwm-system-info.");
            cc.refresh();
        };
    }

    fn spawn(self: *Client, cc: *panel.ControlCenter, session: settings.State) !void {
        if (cc.server.locker != null) return error.Locked;
        const io = cc.server.io;
        const loop = cc.server.wl_server.getEventLoop();
        var path: [platform.exe.max_path]u8 = undefined;
        const helper = platform.exe.sibling(&path, "rediwm-system-info") orelse return error.MissingHelper;
        const input = try request(cc, self.action, self.choice, session);
        defer a.free(input);
        var child = try std.process.spawn(io, .{
            .argv = &.{ helper, input },
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .ignore,
            .pgid = 0,
        });
        errdefer {
            killProbeGroup(child.id.?);
            child.kill(io);
        }
        errdefer self.cancel();
        self.fd = child.stdout.?.handle;
        child.stdout = null;
        const flags = c.fcntl(self.fd, c.F_GETFL);
        if (flags < 0 or c.fcntl(self.fd, c.F_SETFL, flags | c.O_NONBLOCK) < 0) return error.PipeFailed;
        self.source = try loop.addFd(*Client, self.fd, .{ .readable = true }, readable, self);
        self.timer = try loop.addTimer(*Client, timeout, self);
        try self.timer.?.timerUpdate(protocol.timeoutMs(self.action));
        self.child = try Child.watch(a, loop, child.id.?, cc, exited);
        self.child.?.kill_group = true;
        child.id = null;
    }

    fn drain(self: *Client) !void {
        var buffer: [16384]u8 = undefined;
        while (true) {
            const got = c.read(self.fd, &buffer, buffer.len);
            if (got < 0 and std.posix.errno(got) == .INTR) continue;
            if (got < 0 and std.posix.errno(got) == .AGAIN) return;
            if (got < 0) return error.ReadFailed;
            if (got == 0) {
                if (self.source) |source| source.remove();
                self.source = null;
                return;
            }
            const count: usize = @intCast(got);
            if (self.bytes.items.len + count > 4 << 20) return error.ReplyTooLarge;
            try self.bytes.appendSlice(a, buffer[0..count]);
        }
    }

    fn readable(_: c_int, _: wl.EventMask, self: *Client) c_int {
        self.drain() catch return timeout(self);
        return 0;
    }

    fn timeout(self: *Client) c_int {
        self.failed = true;
        if (self.source) |source| source.remove();
        self.source = null;
        if (self.child) |child| child.signal(.KILL);
        return 0;
    }

    fn exited(raw: ?*anyopaque, _: *Child, status: ?u32) void {
        const cc: *panel.ControlCenter = @ptrCast(@alignCast(raw.?));
        const self = &cc.system_info.client;
        self.child = null;
        defer self.cancel();
        self.drain() catch {
            self.failed = true;
        };
        const reply = if (!self.failed and status == 0)
            std.json.parseFromSlice(Reply, a, self.bytes.items, .{ .allocate = .alloc_always, .max_value_len = 65536 }) catch null
        else
            null;
        cc.system_info.completed(cc, self.action, reply);
    }
};
