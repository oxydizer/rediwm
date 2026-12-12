//! Opt-in warm applications. A slot owns one direct child and at most one
//! private toplevel. A window enters the world only for a user launch. A
//! retained app closes its old window normally and creates an entirely new
//! one in the same process, so unmap, capture and focus retain their semantics.
const std = @import("std");
const c = @import("c");
const platform = @import("platform");
const wl = @import("wayland").server.wl;
const Server = @import("Server.zig");
const Top = @import("Toplevel.zig");
const Child = @import("session/child.zig");
const AppEntry = @import("start_menu/applications.zig").AppEntry;
const link = @import("warm_link.zig");
const policy = @import("warm_policy.zig");
const log = std.log.scoped(.warm_apps);
const gpa = @import("main.zig").gpa;
const setSuspended = @import("toplevel/chrome_actions.zig").setXdgSuspended;
const Self = @This();
pub const App = policy.App;
const Mode = policy.Mode;
const launch_delay_ms = 1500;
const quiet_ms = 500;
const ready_timeout_ms = 10000;
const close_timeout_ms = 2000;

slots: [2]Slot = .{ .{ .app = .calculator }, .{ .app = .system_monitor } },
usage: policy.Usage = .{},
timer: ?*wl.EventSource = null,
cooldown_until: i64 = 0,
pressure: ?Pressure = null,
external: @import("prelaunch.zig") = .{},

const Pressure = struct {
    trigger: c_int,
    poll_fd: c_int,
    source: *wl.EventSource,

    fn start(server: *Server) ?Pressure {
        const trigger = @import("system_monitor/proc.zig").memoryPressureFd() orelse return null;
        const poll_fd = platform.wake.watchPriority(trigger) orelse {
            _ = c.close(trigger);
            return null;
        };
        const source = server.wl_server.getEventLoop().addFd(*Server, poll_fd, .{ .readable = true }, wake, server) catch {
            _ = c.close(poll_fd);
            _ = c.close(trigger);
            return null;
        };
        return .{ .trigger = trigger, .poll_fd = poll_fd, .source = source };
    }

    fn stop(watch: Pressure) void {
        watch.source.remove();
        _ = c.close(watch.poll_fd);
        _ = c.close(watch.trigger);
    }

    fn wake(fd: c_int, _: wl.EventMask, server: *Server) c_int {
        const self = &server.warm_apps;
        const signalled = platform.wake.takePriority(fd) orelse {
            if (self.pressure) |watch| watch.stop();
            self.pressure = null;
            return 0;
        };
        if (!signalled) return 0;
        self.cooldown_until = platform.clock.monotonicMs() + policy.recovery_ms;
        // Shed automatic entries first. A second event also sheds explicit
        // selections. Neither selection can evict an open or minimized app.
        for ([_]Mode{ .automatic, .always_ready }) |mode| {
            var retired = false;
            for (&self.slots) |*slot| {
                if (slot.mode != mode or !slot.hidden()) continue;
                slot.retire();
                retired = true;
            }
            if (self.external.release(mode, false) or retired) break;
        }
        return 0;
    }
};

pub const State = enum { cold, warming, ready, opening, active, retiring };
pub const Slot = struct {
    app: App,
    mode: Mode = .never,
    state: State = .cold,
    server: *Server = undefined,
    child: ?*Child = null,
    top: ?*Top = null,
    reveal_idle: ?*wl.EventSource = null,
    socket: c_int = -1,
    source: ?*wl.EventSource = null,
    timer: ?*wl.EventSource = null,
    generation: u64 = 0,
    confirmed: bool = false,
    silent: bool = false,
    suppressed: bool = false,
    pss: u64 = 0,
    estimate: u64 = policy.reserve,

    fn hidden(slot: *const Slot) bool {
        return slot.state == .warming or slot.state == .ready;
    }

    fn wanted(slot: *const Slot) bool {
        return !slot.suppressed and switch (slot.mode) {
            .never => false,
            .always_ready => true,
            .automatic => slot.server.warm_apps.usage.scores[@backingInt(slot.app)] >= policy.learning_threshold,
        };
    }

    fn closeSocket(slot: *Slot) void {
        if (slot.source) |source| source.remove();
        slot.source = null;
        if (slot.socket >= 0) _ = c.close(slot.socket);
        slot.socket = -1;
    }

    fn disarm(slot: *Slot) void {
        if (slot.timer) |timer| timer.remove();
        slot.timer = null;
    }

    fn cancelReveal(slot: *Slot) void {
        if (slot.reveal_idle) |idle| idle.remove();
        slot.reveal_idle = null;
    }

    fn reveal(slot: *Slot) void {
        slot.reveal_idle = null;
        if (slot.state != .opening) return;
        if (slot.top) |top| if (top.isMapped()) top.handleMapped();
    }

    fn clear(slot: *Slot) void {
        slot.cancelReveal();
        slot.closeSocket();
        slot.disarm();
        if (slot.child) |child| child.detach();
        slot.child = null;
        slot.top = null;
        slot.state = .cold;
        slot.pss = 0;
        slot.confirmed = false;
        slot.generation = 0;
    }

    fn start(slot: *Slot, silent: bool) !void {
        const server = slot.server;
        const loop = server.wl_server.getEventLoop();
        var path: [platform.exe.max_path]u8 = undefined;
        const executable = platform.exe.sibling(&path, slot.app.executable()) orelse return error.NoExecutable;
        var env = try server.environ.createMap(gpa);
        defer env.deinit();
        try server.applyChildEnv(&env);
        var sockets: [2]c_int = undefined;
        if (c.socketpair(c.AF_UNIX, c.SOCK_SEQPACKET | c.SOCK_CLOEXEC, 0, &sockets) != 0) return error.SocketFailed;
        const client: std.Io.File = .{ .handle = sockets[1], .flags = .{ .nonblocking = false } };
        defer client.close(server.io);
        slot.socket = sockets[0];
        errdefer slot.clear();
        slot.source = try loop.addFd(*Slot, slot.socket, .{ .readable = true }, onMessage, slot);
        slot.timer = try loop.addTimer(*Slot, timeout, slot);
        try slot.timer.?.timerUpdate(ready_timeout_ms);
        var child = try std.process.spawn(server.io, .{
            .argv = &.{ executable, link.argument },
            .environ_map = &env,
            .stdin = .{ .file = client },
        });
        errdefer child.kill(server.io);
        const pid = child.id orelse return error.NoChildProcess;
        @import("session/app_scope.zig").place(server, pid, slot.app.executable());
        // This watch is the only reaper. Keep the handle pinned through exit.
        slot.child = try Child.watch(gpa, loop, pid, slot, exited);
        slot.state = if (silent) .warming else .opening;
        slot.silent = silent;
        slot.suppressed = false;
        if (!silent) {
            server.launch_feedback.begin(.{ .pid = pid, .desktop_id = slot.app.desktop() });
            if (server.ipc) |ipc| @import("ipc/events.zig").onLaunchStarted(ipc, slot.app.desktop(), pid, null);
        }
        refresh(server);
    }

    fn exited(owner: ?*anyopaque, child: *Child, status: ?u32) void {
        const slot: *Slot = @ptrCast(@alignCast(owner.?));
        const server = slot.server;
        const retry = slot.state == .opening;
        if (!slot.silent) server.launch_feedback.processExited(child.pid, status != null and status.? == 0);
        // A crash or app-initiated Quit never creates a login restart loop.
        if (slot.state != .retiring) slot.suppressed = true;
        slot.clear();
        if (server.shutting_down) return;
        refresh(server);
        if (retry and policy.canPresent(server)) {
            const snap = server.start_menu_catalog.retainSnapshot();
            defer snap.release();
            const entry = @import("config_runtime/default_apps.zig").find(snap.entries, slot.app.desktop()) orelse return;
            if (slot.app.valid(entry)) @import("start_menu/launch.zig").launchUris(gpa, server, entry, &.{}) catch |err|
                log.warn("normal launch of {s} failed: {}", .{ slot.app.desktop(), err });
        }
        server.warm_apps.schedule(server);
    }

    fn timeout(slot: *Slot) c_int {
        slot.disarm();
        if (slot.state == .retiring) {
            if (slot.child) |child| child.signal(.TERM);
        } else if (slot.state == .warming) {
            slot.suppressed = true;
            slot.retire();
        } else if (slot.state == .opening) {
            // Hand the pending user request to an ordinary launch on exit.
            if (slot.child) |child| child.signal(.TERM);
        }
        return 0;
    }

    fn retire(slot: *Slot) void {
        if (!slot.hidden()) return;
        slot.state = .retiring;
        defer refresh(slot.server);
        if (slot.top) |top| top.backend.xdg.xdg_toplevel.sendClose();
        if (slot.timer == null) slot.timer = slot.server.wl_server.getEventLoop().addTimer(*Slot, timeout, slot) catch null;
        if (slot.timer) |timer| {
            timer.timerUpdate(close_timeout_ms) catch {
                if (slot.child) |child| child.signal(.TERM);
            };
        } else if (slot.child) |child| child.signal(.TERM);
    }

    fn onMessage(fd: c_int, _: wl.EventMask, slot: *Slot) c_int {
        var message: link.Ready = undefined;
        const size = c.recv(fd, &message, @sizeOf(link.Ready), c.MSG_DONTWAIT);
        if (size < 0 and std.posix.errno(size) == .INTR) return 0;
        if (size != @sizeOf(link.Ready)) {
            slot.closeSocket();
            return 0;
        }
        const top = slot.top orelse return 0;
        if (message.generation != slot.generation or !top.isMapped() or slot.confirmed) return 0;
        slot.confirmed = true;
        slot.pss = message.pss;
        slot.estimate = @max(policy.reserve, message.pss);
        if (message.pss == 0 or !std.mem.eql(u8, top.appId(), slot.app.executable())) slot.suppressed = true;
        if (slot.state != .warming) return 0;
        const server = slot.server;
        if (!slot.wanted() or !slot.app.installed(server) or !slot.hasRoom(message.pss) or
            slot.app.busy(server, null))
        {
            slot.retire();
            return 0;
        }
        slot.disarm();
        slot.state = .ready;
        setSuspended(&top.backend.xdg, true);
        refresh(server);
        server.warm_apps.schedule(server);
        return 0;
    }

    fn hasRoom(slot: *Slot, bytes: u64) bool {
        if (bytes == 0) return false;
        var remaining = policy.available(slot.server, slot.mode);
        for (&slot.server.warm_apps.slots) |*other| {
            if (other != slot and other.hidden()) remaining -|= if (other.state == .warming) policy.reserve else other.pss;
        }
        return bytes <= remaining;
    }
};

pub fn refresh(server: *Server) void {
    if (server.input.open_control_center) |cc| if (cc.showingPage(.general)) cc.refresh();
}

/// A lock or VT switch cancels any deferred focus, including a user click
/// received after spawn but before the client attached its first buffer.
pub fn pause(self: *Self) void {
    self.external.pause();
    if (self.timer) |timer| timer.remove();
    self.timer = null;
    for (&self.slots) |*slot| {
        if (slot.state != .opening) continue;
        if (!slot.silent) slot.server.launch_feedback.processExited(slot.child.?.pid, false);
        slot.silent = true;
        slot.cancelReveal();
        slot.state = if (slot.confirmed) .ready else .warming;
    }
}

pub fn releaseHidden(self: *Self) void {
    _ = self.external.release(null, true);
    for (&self.slots) |*slot| {
        if (!slot.hidden()) continue;
        slot.suppressed = true;
        slot.retire();
    }
}

pub fn deinit(self: *Self) void {
    self.external.deinit();
    if (self.pressure) |watch| watch.stop();
    self.pressure = null;
    if (self.timer) |timer| timer.remove();
    self.timer = null;
    for (&self.slots) |*slot| slot.clear();
}

/// After login, reload, a catalogue change or the existing minute tick.
pub fn reconcile(self: *Self, server: *Server) void {
    if (server.greeter_mode or server.shutting_down) return;
    var changed = self.external.reconcile(server);
    for (&self.slots) |*slot| {
        slot.server = server;
        const mode = slot.app.mode(server);
        if (slot.mode != mode) {
            if (slot.mode == .automatic) self.usage.scores[@backingInt(slot.app)] = 0;
            slot.mode = mode;
            slot.suppressed = false;
            changed = true;
        }
        if (mode == .automatic) self.usage.load(server);
        if (slot.hidden() and (!slot.wanted() or !slot.app.installed(server))) slot.retire();
    }
    // Reclaim lower-priority slots before reconsidering an explicit choice.
    for ([_]Mode{ .automatic, .always_ready }) |mode| {
        for (&self.slots) |*slot| {
            if (slot.mode != mode or !slot.hidden()) continue;
            if (!slot.hasRoom(if (slot.state == .ready) slot.pss else slot.estimate)) slot.retire();
        }
    }
    if (changed) {
        self.usage.save(server);
        if (self.slots[0].mode == .never and self.slots[1].mode == .never and self.external.entries.items.len == 0) {
            if (self.pressure) |watch| watch.stop();
            self.pressure = null;
        } else if (self.pressure == null) self.pressure = Pressure.start(server);
    }
    self.schedule(server);
}

pub fn schedule(self: *Self, server: *Server) void {
    if (self.timer != null) return;
    for (&self.slots) |*slot| if (slot.state == .warming) return;
    var pending = self.external.pending();
    for (&self.slots) |*slot| {
        if (slot.state == .cold and slot.wanted()) pending = true;
    }
    if (!pending or !policy.canPresent(server)) return;
    self.timer = server.wl_server.getEventLoop().addTimer(*Server, launchNext, server) catch return;
    self.timer.?.timerUpdate(launch_delay_ms) catch {
        self.timer.?.remove();
        self.timer = null;
    };
}

fn launchNext(server: *Server) c_int {
    const self = &server.warm_apps;
    self.timer.?.remove();
    self.timer = null;
    if (!policy.canPresent(server)) return 0;
    if (server.idle) |idle| {
        const elapsed_ms = idle.clock.nowMs() - idle.last_activity_ms;
        if (elapsed_ms >= 0 and elapsed_ms < quiet_ms) {
            self.schedule(server);
            return 0;
        }
    }
    for ([_]Mode{ .always_ready, .automatic }) |mode| {
        for (&self.slots) |*slot| {
            if (slot.mode != mode or slot.state != .cold or !slot.wanted() or
                !slot.app.installed(server) or slot.app.busy(server, null) or !slot.hasRoom(slot.estimate)) continue;
            slot.start(true) catch |err| {
                slot.suppressed = true;
                log.warn("could not prepare {s}: {}", .{ slot.app.desktop(), err });
                continue;
            };
            self.cooldown_until = 0;
            return 0;
        }
    }
    self.external.next(server);
    return 0;
}

/// Plain shell launch only. URI opens, IPC launches and explicit new windows
/// use the unmodified launch path. A click during startup joins that child.
pub fn open(self: *Self, server: *Server, entry: *const AppEntry) bool {
    if (self.external.open(entry)) return true;
    for (&self.slots) |*slot| {
        if (slot.mode == .never or !slot.app.valid(entry)) continue;
        if (!policy.canPresent(server)) return false;
        switch (slot.state) {
            .cold => {
                if (slot.app.busy(server, null) or !slot.app.installed(server)) return false;
                slot.start(false) catch return false;
            },
            .warming, .ready => {
                if (slot.child.?.handle.exited() or !slot.app.installed(server)) return false;
                // Complete input dispatch first. A desktop press would take
                // focus back and a Start result may rebuild its own menu.
                if (slot.top) |top| {
                    if (top.isMapped()) slot.reveal_idle = server.wl_server.getEventLoop().addIdle(*Slot, Slot.reveal, slot) catch return false;
                }
                slot.state = .opening;
            },
            .opening => {},
            .active, .retiring => return false,
        }
        return true;
    }
    return false;
}

/// The desktop host has already checked trust. Require the same exact
/// launcher ID and Exec as the live menu entry before sharing a launch.
pub fn desktopOpen(self: *Self, server: *Server, id: []const u8, exec: []const u8) bool {
    if (self.external.find(id) != null) {
        const snap = server.start_menu_catalog.retainSnapshot();
        defer snap.release();
        const entry = @import("config_runtime/default_apps.zig").find(snap.entries, id) orelse return false;
        if (!std.mem.eql(u8, entry.exec, exec)) return false;
        self.external.opened(id);
        return self.external.open(entry);
    }
    for (&self.slots) |*slot| {
        if (slot.mode == .never or !std.mem.eql(u8, slot.app.desktop(), id)) continue;
        const snap = server.start_menu_catalog.retainSnapshot();
        defer snap.release();
        const entry = @import("config_runtime/default_apps.zig").find(snap.entries, id) orelse return false;
        return std.mem.eql(u8, entry.exec, exec) and self.open(server, entry);
    }
    return false;
}

pub fn monitorShortcut(self: *Self, server: *Server) bool {
    if (server.config.compositor.warm_system_monitor == .never) return false;
    const snap = server.start_menu_catalog.retainSnapshot();
    defer snap.release();
    const entry = @import("config_runtime/default_apps.zig").find(snap.entries, App.system_monitor.desktop()) orelse return false;
    return self.open(server, entry);
}

/// Bind on creation, before initial configure, including title/app-id events.
/// The credential belongs to the exact, still-live direct child we launched.
pub fn created(self: *Self, top: *Top) void {
    self.external.created(top);
    if (top.warm_hidden) return;
    for (&self.slots) |*slot| {
        const child = slot.child orelse continue;
        if (top.clientPid() != child.pid or child.handle.exited()) continue;
        if (slot.top != null) return;
        slot.top = top;
        slot.generation += 1;
        slot.confirmed = false;
        top.warm_hidden = slot.state != .active;
        if (slot.state == .retiring) top.backend.xdg.xdg_toplevel.sendClose();
        return;
    }
}

pub fn forget(self: *Self, top: *Top) void {
    if (top.warm_hidden) self.external.forget(top);
    for (&self.slots) |*slot| {
        if (slot.top != top) continue;
        slot.top = null;
        if (slot.hidden()) {
            slot.suppressed = true;
            slot.retire();
        }
    }
}

pub const Map = enum { normal, hold, reveal, background };
pub fn mapped(self: *Self, top: *Top) Map {
    if (!top.warm_hidden) return .normal;
    if (self.external.mapped(top)) |admission| return admission;
    for (&self.slots) |*slot| {
        if (slot.top != top) continue;
        if (slot.state != .opening) return .hold;
        if (!policy.canPresent(slot.server)) {
            slot.state = if (slot.confirmed) .ready else .warming;
            return .hold;
        }
        slot.disarm();
        slot.state = .active;
        top.warm_hidden = false;
        if (slot.confirmed) setSuspended(&top.backend.xdg, false);
        self.usage.opened(slot.server, slot.app);
        self.schedule(slot.server);
        refresh(slot.server);
        return if (slot.silent) .reveal else .normal;
    }
    return .hold;
}

/// The visible window is always really closed. Offer a fresh hidden window
/// only to a cooperating app that acknowledged this generation and can reset.
pub fn closing(self: *Self, top: *Top) void {
    for (&self.slots) |*slot| {
        if (slot.top != top or slot.state != .active or !slot.confirmed or slot.socket < 0) continue;
        const server = slot.server;
        if (!policy.canPresent(server) or !slot.wanted() or !slot.app.installed(server) or
            slot.app.busy(server, top) or !slot.hasRoom(slot.pss)) return;
        const timer = server.wl_server.getEventLoop().addTimer(*Slot, Slot.timeout, slot) catch return;
        timer.timerUpdate(ready_timeout_ms) catch {
            timer.remove();
            return;
        };
        if (c.send(slot.socket, link.recycle.ptr, link.recycle.len, c.MSG_NOSIGNAL | c.MSG_DONTWAIT) != link.recycle.len) {
            timer.remove();
            return;
        }
        slot.timer = timer;
        slot.top = null;
        slot.state = .warming;
        slot.confirmed = false;
        slot.silent = true;
        refresh(server);
        return;
    }
}
