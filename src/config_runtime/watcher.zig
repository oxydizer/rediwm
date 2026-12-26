// Watches the compositor config file's directory, wired into the Wayland event loop.
const std = @import("std");
const wl = @import("wayland").server.wl;
const platform = @import("platform");

const service_host = @import("../service_host.zig");
const Server = service_host.Server;
const loader = @import("config").loader;

const log = std.log.scoped(.config);

pub const ConfigWatcher = struct {
    watcher: platform.watch.Watcher,
    path: []const u8,
    basename: []const u8,
    source: ?*wl.EventSource = null,

    pub fn deinit(self: *ConfigWatcher, allocator: std.mem.Allocator) void {
        if (self.source) |src| {
            src.remove();
            self.source = null;
        }
        self.watcher.deinit();
        allocator.free(self.path);
    }
};

pub fn init(path: []const u8, server: *Server) !ConfigWatcher {
    const allocator = @import("../main.zig").gpa;
    const owned_path = try allocator.dupe(u8, path);
    errdefer allocator.free(owned_path);

    var watcher = platform.watch.Watcher.init() catch return error.WatchFailed;
    errdefer watcher.deinit();

    // Completed writes and atomic replacements only: a modification can
    // observe an editor's empty or half-written file, and a transient empty
    // config would reset live display scales and placement.
    _ = watcher.add(std.fs.path.dirname(path) orelse ".", .{ .written = true, .moved_to = true }) orelse return error.WatchFailed;

    const event_loop = server.wl_server.getEventLoop();
    const source = event_loop.addFd(
        *Server,
        watcher.fd,
        .{ .readable = true },
        handleFd,
        server,
    ) catch return error.EventLoopFailed;

    return .{
        .watcher = watcher,
        .path = owned_path,
        .basename = std.fs.path.basename(owned_path),
        .source = source,
    };
}

const Pending = struct {
    basename: []const u8,
    reload: bool = false,

    fn event(self: *Pending, ev: platform.watch.Event) void {
        if (ev.name.len != 0 and !std.mem.eql(u8, ev.name, self.basename)) return;
        if (ev.flags.matches(.{ .written = true, .moved_to = true })) self.reload = true;
    }
};

fn handleFd(_: c_int, _: wl.EventMask, server: *Server) c_int {
    const watcher = &(server.config_watcher orelse return 0);
    var pending: Pending = .{ .basename = watcher.basename };
    watcher.watcher.drain(&pending, Pending.event) catch {};
    if (pending.reload) requestFromWatch(server);
    return 0;
}

const Reload = struct {
    arena: std.heap.ArenaAllocator,
    path: []const u8,
    environ: std.process.Environ,
    purpose: enum { explicit, watcher, active_theme },
    reply: ?@import("save_jobs.zig").Reply,
    result: anyerror!loader.Config = error.NotFinished,

    pub fn run(self: *@This(), io: std.Io) void {
        if (self.purpose == .active_theme) {
            // Native app clients compare mtimes. An active theme upgrade does
            // not need to rewrite the identical config or race an editor.
            std.Io.Dir.cwd().setTimestamps(io, self.path, .{ .modify_timestamp = .now }) catch |err|
                log.warn("could not signal an active theme update: {s}", .{@errorName(err)});
        }
        self.result = loader.load(self.path, std.heap.c_allocator, io, self.environ);
    }

    pub fn complete(self: *@This(), server: *Server) void {
        if (self.purpose == .watcher) {
            server.config_watch_inflight = false;
            if (server.config_watch_dirty) {
                server.config_watch_dirty = false;
                requestFromWatch(server);
                return;
            }
        }
        if (self.result) |loaded| {
            self.result = error.Transferred;
            applyLoadedConfig(server, loaded);
        } else |err| reloadFailed(server, err);
        if (self.purpose == .active_theme) {
            @import("theme_pack.zig").configureIcons(server);
            if (service_host.in_settings) return;
            if (server.wallpaper_source) |path| @import("../main.zig").gpa.free(path);
            server.wallpaper_source = null;
            server.reloadWallpaper();
            server.input.reloadCursorTheme();
            @import("theme_refresh.zig").refresh(server, true);
        }
        // The old reload command returned Handled after reporting success
        // or failure through config_loaded; preserve that wire contract.
        if (self.reply) |reply| reply.send(server, {});
    }

    pub fn deinit(self: *@This()) void {
        if (self.result) |*loaded| loaded.deinit() else |_| {}
        self.arena.deinit();
    }
};

fn reloadFailed(server: *Server, err: anyerror) void {
    if (service_host.in_settings) return log.warn("could not read the config: {s}", .{@errorName(err)});
    server.config_reload_error = @errorName(err);
    @import("../ipc/events.zig").onConfigLoaded(server);
    log.warn("reload failed ({s}); keeping previous config", .{@errorName(err)});
}

fn requestFromWatch(server: *Server) void {
    if (server.config_watch_inflight) {
        server.config_watch_dirty = true;
        return;
    }
    requestReload(server, .watcher, null) catch |err| {
        reloadFailed(server, err);
        return;
    };
    server.config_watch_inflight = true;
}

pub fn reloadConfig(server: *Server) void {
    requestReload(server, .explicit, null) catch |err| reloadFailed(server, err);
}

pub fn reloadActiveTheme(server: *Server) void {
    requestReload(server, .active_theme, null) catch |err| reloadFailed(server, err);
}

pub fn reloadForClient(server: *Server, reply: @import("save_jobs.zig").Reply) !void {
    try requestReload(server, .explicit, reply);
}

fn requestReload(server: *Server, purpose: @FieldType(Reload, "purpose"), reply: ?@import("save_jobs.zig").Reply) !void {
    const disk = server.config_disk orelse return error.ConfigDiskUnavailable;
    if (server.config.path.len == 0) return error.NoConfigPath;
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    try disk.submit(Reload, .{
        .arena = arena,
        .path = try a.dupe(u8, server.config.path),
        .environ = server.environ,
        .purpose = purpose,
        .reply = if (reply) |found| try @import("save_jobs.zig").ownReply(a, found) else null,
    });
}

/// Transfer ownership of a fully loaded configuration, including theme overlays.
/// Display settings prepare this before committing so publication needs no fallible reload.
pub fn applyLoadedConfig(server: *Server, loaded: loader.Config) void {
    if (service_host.in_settings) return server.applyConfig(loaded);
    var new_cfg = loaded;
    const persisted_mode = new_cfg.compositor.desktop_mode;
    // Unrelated configuration writes must not end a temporary mode.
    // An explicit change to the persisted mode still takes effect.
    if (persisted_mode == server.persisted_desktop_mode) {
        new_cfg.compositor.desktop_mode = server.config.compositor.desktop_mode;
    }
    server.persisted_desktop_mode = persisted_mode;

    var old = server.config;
    server.config = new_cfg;
    @import("apply.zig").applyDiff(server, old, new_cfg);
    old.deinit();
    server.config_generation += 1;
    server.config_reload_error = null;
    @import("../ipc/events.zig").onConfigLoaded(server);
}

/// Shows config text nobody saved (`settings_action`'s preview). Any real
/// reload replaces it.
pub fn previewConfig(server: *Server, text: []const u8) !void {
    const Preview = struct {
        arena: std.heap.ArenaAllocator,
        text: []const u8,
        path: []const u8,
        environ: std.process.Environ,
        result: anyerror!loader.Config = error.NotFinished,

        pub fn run(self: *@This(), io: std.Io) void {
            self.result = loader.loadFromBytes(std.heap.c_allocator, self.text, self.path, self.environ, io);
        }
        pub fn complete(self: *@This(), owner: *Server) void {
            // Ended, or its client left, while this was being read.
            if (owner.settings_preview == null) return;
            const loaded = self.result catch |err| return log.warn("preview: {s}", .{@errorName(err)});
            self.result = error.Transferred;
            applyLoadedConfig(owner, loaded);
        }
        pub fn deinit(self: *@This()) void {
            if (self.result) |*loaded| loaded.deinit() else |_| {}
            self.arena.deinit();
        }
    };
    const disk = server.config_disk orelse return error.ConfigDiskUnavailable;
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    try disk.submit(Preview, .{ .arena = arena, .text = try a.dupe(u8, text), .path = try a.dupe(u8, server.config.path), .environ = server.environ });
}
