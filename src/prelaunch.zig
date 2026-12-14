//! Background prelaunch for explicitly selected catalogue entries. Third-party
//! clients never receive the bundled apps' control socket or a recycle request.
//! Bind only a new xdg client of a live launch, never a title or app-id guess.
const std = @import("std");
const wl = @import("wayland").server.wl;
const Server = @import("Server.zig");
const Top = @import("Toplevel.zig");
const Child = @import("session/child.zig");
const apps = @import("start_menu/applications.zig");
const launch = @import("start_menu/launch.zig");
const defaults = @import("config_runtime/default_apps.zig");
const policy = @import("warm_policy.zig");
const warm = @import("warm_apps.zig");
const Sample = @import("warm_sample.zig");
const match = @import("placeholder_match.zig");
const suspendXdg = @import("toplevel/chrome_actions.zig").setXdgSuspended;
const gpa = @import("main.zig").gpa;
const Mode = policy.Mode;
const Self = @This();
const auto_prefix = "automatic:";
const startup_ms = 15000;
const settle_ms = 1200;
const ping_timeout_ms = 3000;
pub const capacity = 64;
const reserve = 512 * policy.mib;

entries: std.ArrayList(*Entry) = .empty,

pub const Choice = struct {
    id: []const u8,
    mode: Mode,

    pub fn parse(value: []const u8) Choice {
        if (std.mem.startsWith(u8, value, auto_prefix)) return .{ .id = value[auto_prefix.len..], .mode = .automatic };
        return .{ .id = value, .mode = .always_ready };
    }

    pub fn encode(choice: Choice, a: std.mem.Allocator) ![]const u8 {
        return if (choice.mode == .automatic)
            std.mem.concat(a, u8, &.{ auto_prefix, choice.id })
        else
            a.dupe(u8, choice.id);
    }
};

pub fn bundled(id: []const u8) bool {
    for (std.enums.values(policy.App)) |app| if (std.mem.eql(u8, app.desktop(), id)) return true;
    return false;
}

pub fn eligible(entry: *const apps.AppEntry) bool {
    if (bundled(entry.id) or entry.terminal or entry.exec.len == 0) return false;
    // Only the main launcher participates. Never prepare a private action.
    var words = std.mem.tokenizeAny(u8, entry.exec, " \t\"'");
    while (words.next()) |word| {
        const option = std.mem.trimStart(u8, word, "-");
        for ([_][]const u8{ "private-window", "private", "private-browsing", "incognito", "inprivate", "guest" }) |name| {
            if (std.ascii.eqlIgnoreCase(option, name)) return false;
        }
    }
    return true;
}

fn identity(entry: *const apps.AppEntry) u64 {
    var hash = std.hash.Wyhash.init(0);
    for ([_][]const u8{ entry.desktop_file_path, entry.exec, entry.path orelse "" }) |value| {
        hash.update(value);
        hash.update("\x00");
    }
    return hash.final();
}

pub const Phase = enum { queued, starting, checking, parked, opening, active, released, skipped };
pub const Entry = struct {
    server: *Server,
    id: []const u8,
    mode: Mode,
    score: u8 = 0,
    phase: Phase = .queued,
    launch_key: u64 = 0,
    child: ?*Child = null,
    timer: ?*wl.EventSource = null,
    idle: ?*wl.EventSource = null,
    sample: ?*Sample = null,
    pss: ?u64 = null,
    windows: std.ArrayList(*Top) = .empty,
    waiting_ping: bool = false,
    cancelled: bool = false,
    close_cancelled: bool = false,
    publishing: ?warm.Map = null,

    pub fn hidden(self: *const Entry) bool {
        return switch (self.phase) {
            .starting, .checking, .parked => true,
            else => false,
        };
    }

    fn selected(self: *const Entry) bool {
        return self.mode == .always_ready or
            (self.mode == .automatic and self.score >= policy.learning_threshold);
    }

    fn disarm(self: *Entry) void {
        if (self.timer) |timer| timer.remove();
        if (self.idle) |idle| idle.remove();
        self.timer = null;
        self.idle = null;
    }

    fn destroy(self: *Entry) void {
        self.disarm();
        if (self.child) |child| child.detach();
        if (self.sample) |job| job.deinit();
        self.windows.deinit(gpa);
        gpa.free(self.id);
        gpa.destroy(self);
    }

    fn remember(self: *Entry, top: *Top) void {
        self.windows.append(gpa, top) catch {
            self.publish(.background, false);
            return;
        };
        top.warm_hidden = true;
    }

    fn start(self: *Entry, entry: *const apps.AppEntry) !void {
        const server = self.server;
        const loop = server.wl_server.getEventLoop();
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const argv = try launch.buildLaunchArgv(a, entry, server.environ);
        if (argv.len == 0 or argv[0].len == 0) return error.EmptyCommand;
        var env = try server.environ.createMap(a);
        try server.applyChildEnv(&env);
        // A native connection carries kernel credentials. A client-supplied
        // X11 PID would not establish ownership, so don't prelaunch over X.
        _ = env.swapRemove("DISPLAY");
        _ = env.swapRemove("XAUTHORITY");
        _ = env.swapRemove("WAYLAND_SOCKET");
        self.timer = try loop.addTimer(*Entry, tick, self);
        errdefer self.disarm();
        try self.timer.?.timerUpdate(startup_ms);
        const process = try std.process.spawn(server.io, .{
            .argv = argv,
            .cwd = launch.workingDirectory(entry),
            .environ_map = &env,
        });
        const pid = process.id orelse return error.NoChildProcess;
        @import("session/app_scope.zig").place(server, pid, launch.trimDesktopSuffix(entry.id));
        self.child = Child.watch(gpa, loop, pid, self, exited) catch |err| {
            if (server.services) |services| services.trackChild(pid) catch {};
            return err;
        };
        self.launch_key = identity(entry);
        self.phase = .starting;
        warm.refresh(server);
    }

    fn exited(owner: ?*anyopaque, child: *Child, status: ?u32) void {
        const self: *Entry = @ptrCast(@alignCast(owner.?));
        self.child = null;
        if (self.phase == .active) {
            // Observed foreground launches are reaped by session services.
            self.phase = if (self.mode == .always_ready and (!child.reaps or status == 0)) .queued else .released;
            warm.refresh(self.server);
            self.server.warm_apps.schedule(self.server);
            return;
        }
        const requested = self.phase == .opening and !self.cancelled;
        const had_window = self.hasMapped();
        self.publish(if (requested and policy.canPresent(self.server)) .reveal else .background, false);
        if (!had_window and requested and policy.canPresent(self.server)) self.retry();
    }

    fn retry(self: *Entry) void {
        const snap = self.server.start_menu_catalog.retainSnapshot();
        defer snap.release();
        const entry = defaults.find(snap.entries, self.id) orelse return;
        if (identity(entry) == self.launch_key) launch.launchUris(gpa, self.server, entry, &.{}) catch {};
    }

    fn hasMapped(self: *Entry) bool {
        for (self.windows.items) |top| if (top.isMapped()) return true;
        return false;
    }

    fn tick(self: *Entry) c_int {
        const server = self.server;
        if (self.cancelled) {
            self.publish(.background, self.close_cancelled);
            return 0;
        }
        if (self.phase == .opening and self.hasMapped()) return 0;
        if (self.phase != .checking) {
            self.publish(.background, false);
            return 0;
        }
        // A post-map ping shows the event loop is alive. It cannot prove a
        // browser's UI is usable, so Settings reports only "Prelaunched".
        for (self.windows.items) |top| {
            if (!top.isMapped()) continue;
            if (!self.waiting_ping) top.backend.xdg.xdg_toplevel.base.ping() else if (top.backend.xdg.xdg_toplevel.base.client.ping_serial != 0) {
                self.publish(.background, false);
                return 0;
            }
        }
        if (!self.waiting_ping) {
            self.waiting_ping = true;
            self.timer.?.timerUpdate(ping_timeout_ms) catch self.publish(.background, false);
            const child = self.child orelse return 0;
            self.sample = Sample.start(server.wl_server.getEventLoop(), child.pid, self, sampled) catch null;
            return 0;
        }
        self.park();
        return 0;
    }

    fn sampled(owner: *anyopaque, bytes: ?u64) void {
        const self: *Entry = @ptrCast(@alignCast(owner));
        self.sample = null;
        if (self.mode == .never and !self.hidden() and self.phase != .opening) {
            self.server.warm_apps.reconcile(self.server);
            return;
        }
        if (self.phase == .queued) return self.server.warm_apps.schedule(self.server);
        if (self.phase != .checking and self.phase != .parked) return;
        self.pss = bytes;
        for (self.windows.items) |top| {
            if (top.isMapped() and top.backend.xdg.xdg_toplevel.base.client.ping_serial != 0) return;
        }
        self.park();
    }

    fn park(self: *Entry) void {
        if (!self.hasMapped()) return self.publish(.background, false);
        self.disarm();
        self.phase = .parked;
        for (self.windows.items) |top| if (top.isMapped()) suspendXdg(&top.backend.xdg, true);
        warm.refresh(self.server);
        self.server.warm_apps.schedule(self.server);
    }

    fn request(self: *Entry) bool {
        if (self.cancelled) return false;
        if (self.phase == .opening) return true;
        if (!self.hidden() or !policy.canPresent(self.server)) return false;
        if (self.child) |child| if (child.handle.exited() and !self.hasMapped()) return false;
        if (self.hasMapped()) {
            self.idle = self.server.wl_server.getEventLoop().addIdle(*Entry, reveal, self) catch return false;
        }
        self.phase = .opening;
        return true;
    }

    fn reveal(self: *Entry) void {
        self.idle = null;
        if (self.phase != .opening) return;
        if (self.cancelled) return self.publish(.background, self.close_cancelled);
        if (!policy.canPresent(self.server)) return self.pause();
        self.publish(.reveal, false);
    }

    fn pause(self: *Entry) void {
        if (self.phase != .opening) return;
        if (self.idle) |idle| idle.remove();
        self.idle = null;
        self.phase = if (!self.hasMapped()) .starting else if (self.timer != null) .checking else .parked;
    }

    // A late window from a cancelled launch must not pop up in the
    // foreground. Keep its identity until the map, exit or launch deadline.
    fn cancel(self: *Entry, close: bool) void {
        self.cancelled = true;
        self.close_cancelled = self.close_cancelled or close;
        if (!self.hasMapped() and self.timer != null) return;
        self.publish(.background, self.close_cancelled);
    }

    /// Release ownership before any client callback. A normal close can be
    /// refused. Never signal a third-party process or keep its next window.
    fn publish(self: *Entry, admission: warm.Map, close: bool) void {
        self.disarm();
        const mapped_window = self.hasMapped();
        if (admission == .reveal and mapped_window and self.child != null and self.mode == .always_ready) {
            // Retain only the exit watch. Later windows belong to the user.
            self.phase = .active;
        } else {
            if (self.child) |child| child.detach();
            self.child = null;
            self.phase = if (mapped_window) .released else .skipped;
        }
        self.waiting_ping = false;
        self.pss = null;
        self.publishing = admission;
        while (self.windows.items.len > 0) {
            const top = self.windows.items[0];
            if (top.isMapped()) {
                suspendXdg(&top.backend.xdg, false);
                top.handleMapped();
                if (close) top.sendClose();
            } else top.warm_hidden = false;
            _ = self.windows.orderedRemove(0);
        }
        self.publishing = null;
        warm.refresh(self.server);
        self.server.warm_apps.schedule(self.server);
    }
};

pub fn find(self: *const Self, id: []const u8) ?*Entry {
    for (self.entries.items) |entry| if (std.mem.eql(u8, entry.id, id)) return entry;
    return null;
}

pub fn deinit(self: *Self) void {
    for (self.entries.items) |entry| entry.destroy();
    self.entries.deinit(gpa);
    self.* = .{};
}

pub fn reconcile(self: *Self, server: *Server) bool {
    const configured = server.config.compositor.warm_prelaunch_apps;
    if (configured.len == 0 and self.entries.items.len == 0) return false;
    var changed = false;
    for (self.entries.items) |entry| {
        const mode = for (configured) |raw| {
            const choice = Choice.parse(raw);
            if (std.mem.eql(u8, entry.id, choice.id)) break choice.mode;
        } else Mode.never;
        if (mode != entry.mode) {
            if (entry.phase == .active) {
                entry.child.?.detach();
                entry.child = null;
                entry.phase = .released;
            }
            if (entry.phase == .queued and entry.launch_key != 0) entry.phase = .released;
            entry.mode = mode;
            entry.score = 0;
            changed = true;
        }
    }
    for (configured) |raw| {
        const choice = Choice.parse(raw);
        if (choice.id.len == 0 or bundled(choice.id)) continue;
        if (self.find(choice.id) == null) {
            if (self.entries.items.len >= capacity) continue;
            self.entries.ensureUnusedCapacity(gpa, 1) catch continue;
            const id = gpa.dupe(u8, choice.id) catch continue;
            const item = gpa.create(Entry) catch {
                gpa.free(id);
                continue;
            };
            item.* = .{ .server = server, .id = id, .mode = choice.mode };
            self.entries.appendAssumeCapacity(item);
            changed = true;
        }
    }
    for (self.entries.items) |item| if (item.mode == .automatic) {
        server.warm_apps.usage.load(server);
        break;
    };
    const snap = server.start_menu_catalog.retainSnapshot();
    defer snap.release();
    var index: usize = 0;
    while (index < self.entries.items.len) {
        const entry = self.entries.items[index];
        const launcher = defaults.find(snap.entries, entry.id);
        if (entry.hidden() or entry.phase == .opening) {
            if (!entry.selected() or launcher == null or !eligible(launcher.?) or
                identity(launcher.?) != entry.launch_key or policy.available(server, entry.mode) == 0)
                entry.cancel(entry.mode == .never);
        }
        if (entry.mode == .never and entry.sample == null and entry.child == null) {
            _ = self.entries.orderedRemove(index);
            entry.destroy();
            changed = true;
        } else index += 1;
    }
    return changed;
}

pub fn pending(self: *const Self) bool {
    var queued = false;
    for (self.entries.items) |entry| {
        if (entry.phase == .starting or entry.phase == .checking) return false;
        if (entry.phase == .queued and entry.selected()) queued = true;
    }
    return queued;
}

pub fn next(self: *Self, server: *Server) void {
    if (!self.pending()) return;
    const snap = server.start_menu_catalog.retainSnapshot();
    defer snap.release();
    if (snap.provisional or snap.loading) return;
    var total: u64 = 0;
    for (self.entries.items) |entry| {
        if (entry.hidden()) total +|= entry.pss orelse return;
    }
    for ([_]Mode{ .always_ready, .automatic }) |mode| {
        if (policy.available(server, mode) == 0) continue;
        var buf: [8192]u8 = undefined;
        const mem = @import("system_monitor/proc.zig").memoryTotals(&buf) orelse return;
        if (total +| reserve > mem.total / 8 or mem.available < reserve + mem.total / 10) return;
        for (self.entries.items) |item| {
            if (item.mode != mode or item.phase != .queued or !item.selected()) continue;
            const entry = defaults.find(snap.entries, item.id) orelse continue;
            if (item.sample != null or !eligible(entry)) continue;
            if (item.launch_key != 0 and item.launch_key != identity(entry)) {
                item.phase = .skipped;
                continue;
            }
            if (busy(server, entry)) {
                item.phase = .skipped;
                continue;
            }
            item.start(entry) catch |err| {
                std.log.scoped(.warm_apps).warn("could not prelaunch {s}: {}", .{ entry.id, err });
                item.phase = .skipped;
                continue;
            };
            break;
        } else continue;
        break;
    }
}

fn busy(server: *Server, entry: *const apps.AppEntry) bool {
    if (server.launch_feedback.pendingDesktop(entry.id)) return true;
    for (server.config.autostart) |cmd| {
        if (std.mem.indexOf(u8, cmd, launch.trimDesktopSuffix(entry.id)) != null) return true;
    }
    var iterator = server.world.toplevels.iterator(.forward);
    while (iterator.next()) |top| {
        if (top.in_world and match.matchesAppId(top.appId(), entry.startup_wm_class, entry.id)) return true;
    }
    return false;
}

pub fn opened(self: *Self, id: []const u8) void {
    const item = self.find(id) orelse return;
    if (item.mode != .automatic) return;
    item.score = policy.earned(item.score);
    item.server.warm_apps.usage.save(item.server);
}

pub fn open(self: *Self, entry: *const apps.AppEntry) bool {
    const item = self.find(entry.id) orelse return false;
    if (item.phase == .queued and item.mode != .always_ready) item.phase = .released;
    if (item.mode == .never or !eligible(entry) or identity(entry) != item.launch_key) return false;
    return item.request();
}

/// A foreground launch can beat the delayed prelaunch. Observe its exit
/// without changing launch feedback, environment or child reaping.
pub fn launched(self: *Self, entry: *const apps.AppEntry, pid: i32) void {
    const item = self.find(entry.id) orelse return;
    if (item.phase != .queued or item.mode != .always_ready or !eligible(entry)) return;
    item.child = Child.observe(gpa, item.server.wl_server.getEventLoop(), pid, item, Entry.exited) catch return;
    item.launch_key = identity(entry);
    item.phase = .active;
    warm.refresh(item.server);
}

pub fn created(self: *Self, top: *Top) void {
    for (self.entries.items) |item| {
        if (item.phase == .active) continue;
        const child = item.child orelse continue;
        const pid = top.clientPid() orelse return;
        if (child.handle.exited() or !match.matchesPidChain(pid, child.pid)) continue;
        if (item.phase == .parked) {
            item.publish(.background, false);
            return;
        }
        item.remember(top);
        return;
    }
}

pub fn mapped(self: *Self, top: *Top) ?warm.Map {
    for (self.entries.items) |item| {
        if (std.mem.indexOfScalar(*Top, item.windows.items, top) == null) continue;
        if (item.publishing) |admission| {
            top.warm_hidden = false;
            return admission;
        }
        if ((item.phase == .opening or item.cancelled) and item.idle == null) {
            item.phase = .opening;
            item.idle = top.server.wl_server.getEventLoop().addIdle(*Entry, Entry.reveal, item) catch {
                self.forget(top);
                top.warm_hidden = false;
                return .background;
            };
        }
        if (item.phase == .starting) {
            item.phase = .checking;
            item.timer.?.timerUpdate(settle_ms) catch {};
        }
        return .hold;
    }
    return null;
}

pub fn forget(self: *Self, top: *Top) void {
    for (self.entries.items) |entry| {
        const index = std.mem.indexOfScalar(*Top, entry.windows.items, top) orelse continue;
        _ = entry.windows.orderedRemove(index);
        top.warm_hidden = false;
        if (entry.windows.items.len == 0 and entry.phase == .parked) entry.publish(.background, false);
        return;
    }
}

pub fn activate(self: *Self, surface: *@import("wlroots").Surface) bool {
    for (self.entries.items) |item| {
        for (item.windows.items) |top| if (top.surface() == surface) return item.request();
    }
    return false;
}

pub fn pause(self: *Self) void {
    for (self.entries.items) |item| item.pause();
}

pub fn release(self: *Self, mode: ?Mode, close: bool) bool {
    var any = false;
    for (self.entries.items) |item| {
        if (!item.hidden() or mode != null and mode.? != item.mode) continue;
        item.cancel(close);
        any = true;
    }
    return any;
}
