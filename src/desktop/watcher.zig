//! Filesystem worker. Only immutable snapshots cross into the Wayland thread.
const i18n = @import("i18n");
const std = @import("std");
const c = @import("c_gfx");
const platform = @import("platform");
const icons = @import("../icon_cache.zig");
const theme = @import("../icon_theme.zig");
const applications = @import("../start_menu/applications.zig");
const associations = @import("../files/associations.zig");
const grid = @import("grid.zig");
const config = @import("config.zig");
const a = std.heap.c_allocator;
/// `untrusted`: a launcher (.desktop file) shown as the plain file it is,
/// which never runs until the user allows it (`trustedLauncher`).
pub const Item = struct { inode: u64 = 0, device: u64 = 0, bytes: i64 = 0, path: []const u8, name: []const u8, icon: ?icons.Entry, exec: []const u8 = "", terminal: bool = false, folder: bool = false, cell: ?grid.Cell = null, builtin: Builtin = .none, untrusted: bool = false };
/// Icons the desktop always shows: they are not files in the desktop folder,
/// so they cannot be renamed, moved to the Trash or dropped onto.
pub const Builtin = enum { none, home, trash };
pub const CreatedFolder = struct { path: []const u8, token: u64 };
pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    items: []Item,
    wallpaper: ?@import("wallpaper.zig").Image = null,
    catalog: []const applications.AppEntry = &.{},
    /// `bottom_exclusion` from the desktop config; null defers to the host.
    bottom: ?i32 = null,
    icon_only: bool = false,
    created_folder: ?CreatedFolder = null,
    pub fn destroy(self: *Snapshot) void {
        if (self.created_folder) |created| a.free(created.path);
        self.arena.deinit();
        a.destroy(self);
    }
};
/// `token` tags a launch so its `Launched` report reaches the request that
/// asked for it; zero launches untracked (the settings file).
pub const OwnedPaths = struct {
    items: [][]const u8,
    len: usize = 0,

    pub fn deinit(self: *OwnedPaths) void {
        for (self.items[0..self.len]) |path| a.free(path);
        a.free(self.items);
        self.* = undefined;
    }
};

pub const OpenWithResult = struct {
    token: u64,
    apps: ?associations.Applications = null,
    error_buf: [96]u8 = undefined,
    error_len: usize = 0,

    pub fn errorText(self: *const OpenWithResult) []const u8 {
        return self.error_buf[0..self.error_len];
    }

    pub fn deinit(self: *OpenWithResult) void {
        if (self.apps) |*apps| apps.deinit();
        self.* = undefined;
    }
};

pub const OpenWithLaunchResult = struct {
    token: u64,
    succeeded: bool = false,
    default_failed: bool = false,
    error_buf: [96]u8 = undefined,
    error_len: usize = 0,

    /// Launch succeeded even if persisting the MIME default subsequently failed.
    pub fn opened(self: *const OpenWithLaunchResult) bool {
        return self.succeeded or self.default_failed;
    }

    pub fn errorText(self: *const OpenWithLaunchResult) []const u8 {
        return self.error_buf[0..self.error_len];
    }
};

pub const Command = struct {
    kind: enum { launch, launch_intent, open_with_discover, save, rename, folder, file, trash, empty_trash, delete, link, copy, move, drop, catalog, settings, send, trust },
    path: []const u8,
    value: []const u8 = "",
    terminal: bool = false,
    folder: bool = false,
    fd: i32 = -1,
    launch_file: bool = false,
    token: u64 = 0,
    /// Explicit operation negotiated by an inbound desktop drop.
    drop_operation: ?@import("transfers.zig").Operation = null,
    /// Ownership transfers to the worker when this command is enqueued.
    launch_intent: ?associations.LaunchIntent = null,
    paths: ?OwnedPaths = null,

    fn releasePayload(self: Command) void {
        if (self.launch_intent) |value| {
            var intent = value;
            intent.deinit();
        }
        if (self.paths) |value| {
            var paths = value;
            paths.deinit();
        }
    }
};
/// A spawned launch. The Wayland thread asks its host whether a window for
/// it has appeared; the worker has no view of the compositor.
pub const Launched = struct {
    token: u64,
    pid: i32,
    app_buf: [128]u8 = undefined,
    app_len: usize = 0,
    pub fn app(self: *const Launched) []const u8 {
        return self.app_buf[0..self.app_len];
    }
    fn setApp(self: *Launched, value: []const u8) void {
        self.app_len = @min(value.len, self.app_buf.len);
        @memcpy(self.app_buf[0..self.app_len], value[0..self.app_len]);
    }
};
/// White glyph from the shell icon set, centred in a transparent square so it
/// sits in the same box as the themed icons. Rasters live for the process,
/// like `icon_cache`'s, because snapshots only borrow their pixels.
const BuiltinIcon = struct { glyph: @import("ui").layout.IconId, entry: icons.Entry, generation: u64 };
var builtin_icons: std.ArrayList(BuiltinIcon) = .empty;
pub fn deinitIcons() void {
    for (builtin_icons.items) |slot| a.free(slot.entry.pixels);
    builtin_icons.deinit(a);
    builtin_icons = .empty;
}
fn builtinIcon(glyph: @import("ui").layout.IconId, size: i32, generation: u64) ?icons.Entry {
    for (builtin_icons.items) |builtin_icon| if (builtin_icon.glyph == glyph and builtin_icon.entry.size == size and builtin_icon.generation == generation) return builtin_icon.entry;
    const inner = @divTrunc(size * 3, 4);
    const mask = @import("ui").shell_icons.getOwned(glyph, inner) orelse return null;
    defer a.free(mask.alpha);
    const edge: usize = @intCast(size);
    const pixels = a.alloc(u32, edge * edge) catch return null;
    @memset(pixels, 0);
    const pad: usize = @intCast(@divTrunc(size - mask.size, 2));
    const mask_size: usize = @intCast(mask.size);
    for (0..mask_size) |y| for (0..mask_size) |x| {
        const alpha: u32 = mask.alpha[y * mask_size + x];
        pixels[(y + pad) * edge + x + pad] = alpha << 24 | alpha << 16 | alpha << 8 | alpha; // premultiplied white
    };
    const entry = icons.Entry{ .pixels = pixels, .size = size };
    builtin_icons.append(a, .{ .glyph = glyph, .entry = entry, .generation = generation }) catch {
        a.free(pixels);
        return null;
    };
    return entry;
}
pub const Worker = struct {
    io: std.Io,
    environ: std.process.Environ,
    child_env: std.process.Environ.Map,
    pending_child_env: ?std.process.Environ.Map = null,
    /// Copies, moves, duplicates and trash, done by the Files I/O service on
    /// a thread of their own (`transfers.zig`).
    transfers: @import("transfers.zig").Transfers = undefined,
    dir: []const u8,
    layout: []const u8,
    theme_cfg: theme.Config,
    pending_theme: ?theme.Config = null,
    theme_owned: bool = false,
    mutex: c.pthread_mutex_t = undefined,
    pending: ?*Snapshot = null,
    error_message: [256]u8 = undefined,
    error_len: usize = 0,
    commands: std.ArrayList(Command) = .empty,
    stop: std.atomic.Value(bool) = .init(false),
    refresh: std.atomic.Value(bool) = .init(true),
    thread: ?std.Thread = null,
    /// The Desktop assigns a nonzero token before each drop or paste.
    /// Completion is guarded by this mutex, not separate atomics that can
    /// describe different transfers.
    drop_mutex: c.pthread_mutex_t = undefined,
    drop_active_token: u64 = 0,
    drop_completed_token: u64 = 0,
    drop_completed_success: bool = false,
    drop_next_token: u64 = 1,
    catalog_arena: std.heap.ArenaAllocator = .init(a),
    catalog: []const applications.AppEntry = &.{},
    icon_size: std.atomic.Value(i32) = .init(56),
    launched: ?Launched = null,
    open_with_result: ?OpenWithResult = null,
    open_with_launch_result: ?OpenWithLaunchResult = null,
    /// Worker-owned until published with the matching directory snapshot.
    created_folder: ?CreatedFolder = null,
    /// Every spawned launch, for the host to give its own systemd scope.
    /// Launches beyond its length between two drains keep the host's cgroup.
    started: [8]Launched = undefined,
    started_len: usize = 0,
    /// Both threads block instead of polling on a clock: the Wayland thread
    /// signals `wake_worker` after queueing work, and the worker signals
    /// `wake_main` after publishing a snapshot, error, launch or drop result.
    wake_worker: c_int = -1,
    wake_main: c_int = -1,
    /// Takes ownership of the host's immutable session environment on success.
    pub fn init(io: std.Io, env: std.process.Environ, child_env: std.process.Environ.Map) !*Worker {
        const self = try a.create(Worker);
        const home = env.getPosix("HOME") orelse return error.NoHome;
        const dir = if (env.getPosix("REDIWM_DESKTOP_DIR")) |value| try a.dupe(u8, value) else try std.fmt.allocPrint(a, "{s}/Desktop", .{home});
        const config_home = env.getPosix("XDG_CONFIG_HOME") orelse try std.fmt.allocPrint(a, "{s}/.config", .{home});
        defer if (env.getPosix("XDG_CONFIG_HOME") == null) a.free(config_home);
        self.* = .{ .io = io, .environ = env, .child_env = child_env, .dir = dir, .layout = try std.fmt.allocPrint(a, "{s}/rediwm-desktop/layout.toml", .{config_home}), .theme_cfg = try theme.resolveConfig(a, env) };
        if (c.pthread_mutex_init(&self.mutex, null) != 0) return error.MutexFailed;
        errdefer _ = c.pthread_mutex_destroy(&self.mutex);
        if (c.pthread_mutex_init(&self.drop_mutex, null) != 0) return error.MutexFailed;
        errdefer _ = c.pthread_mutex_destroy(&self.drop_mutex);
        self.wake_worker = c.eventfd(0, c.EFD_CLOEXEC | c.EFD_NONBLOCK);
        self.wake_main = c.eventfd(0, c.EFD_CLOEXEC | c.EFD_NONBLOCK);
        if (self.wake_worker < 0 or self.wake_main < 0) return error.EventFdFailed;
        try self.transfers.init(self);
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }
    pub fn stopAndJoin(self: *Worker) void {
        self.stop.store(true, .release);
        signal(self.wake_worker);
        if (self.thread) |thread| thread.join();
        self.thread = null;
    }
    pub fn deinit(self: *Worker) void {
        self.stopAndJoin();
        // Before the mutex and environment it borrows.
        self.transfers.deinit();
        for (self.started[0..self.started_len]) |launch| {
            _ = platform.child.reap(launch.pid);
        }
        if (self.wake_worker >= 0) _ = c.close(self.wake_worker);
        if (self.wake_main >= 0) _ = c.close(self.wake_main);
        if (self.pending) |pending| pending.destroy();
        if (self.open_with_result) |result_value| {
            var result = result_value;
            result.deinit();
        }
        if (self.created_folder) |created| a.free(created.path);
        for (self.commands.items) |cmd| {
            a.free(cmd.path);
            a.free(cmd.value);
            if (cmd.fd >= 0) _ = c.close(cmd.fd);
            cmd.releasePayload();
        }
        self.commands.deinit(a);
        self.catalog_arena.deinit();
        if (self.pending_child_env) |*env| env.deinit();
        if (self.pending_theme) |cfg| {
            a.free(cfg.theme_name);
            a.free(cfg.override_root);
        }
        if (self.theme_owned) {
            a.free(self.theme_cfg.theme_name);
            a.free(self.theme_cfg.override_root);
        }
        self.child_env.deinit();
        for (self.theme_cfg.base_dirs) |base_dir| a.free(base_dir);
        a.free(self.theme_cfg.base_dirs);
        a.free(self.dir);
        a.free(self.layout);
        _ = c.pthread_mutex_destroy(&self.drop_mutex);
        _ = c.pthread_mutex_destroy(&self.mutex);
        a.destroy(self);
    }
    fn signal(fd: c_int) void {
        if (fd < 0) return;
        const one: u64 = 1;
        _ = c.write(fd, &one, @sizeOf(u64));
    }
    /// Clears a wake counter after its poll reported it readable.
    pub fn drain(fd: c_int) void {
        var count: u64 = 0;
        _ = c.read(fd, &count, @sizeOf(u64));
    }
    /// Transfers ownership; only the worker replaces the environment it reads.
    pub fn updateChildEnv(self: *Worker, env: std.process.Environ.Map) void {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        if (self.pending_child_env) |*old| old.deinit();
        self.pending_child_env = env;
        signal(self.wake_worker);
    }

    /// Asks the worker to rescan from the Wayland thread.
    pub fn updateTheme(self: *Worker, cfg: theme.Config) void {
        var next = cfg;
        next.theme_name = a.dupe(u8, cfg.theme_name) catch return;
        next.override_root = a.dupe(u8, cfg.override_root) catch {
            a.free(next.theme_name);
            return;
        };
        // The worker's original search roots have process lifetime.
        next.base_dirs = self.theme_cfg.base_dirs;
        _ = c.pthread_mutex_lock(&self.mutex);
        if (self.pending_theme) |old| {
            a.free(old.theme_name);
            a.free(old.override_root);
        }
        self.pending_theme = next;
        _ = c.pthread_mutex_unlock(&self.mutex);
        self.requestRefresh();
    }

    pub fn requestRefresh(self: *Worker) void {
        self.refresh.store(true, .release);
        signal(self.wake_worker);
    }
    pub fn takeError(self: *Worker, out: []u8) usize {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        const length = @min(out.len, self.error_len);
        @memcpy(out[0..length], self.error_message[0..length]);
        self.error_len = 0;
        return length;
    }
    fn reportError(self: *Worker, operation: []const u8, err: anyerror) void {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        const message = i18n.fmt(&self.error_message, i18n.tr("Could not {operation}: {error}"), .{ .operation = operation, .@"error" = @errorName(err) }) catch i18n.tr("File operation failed");
        self.error_len = message.len;
        if (message.ptr != &self.error_message) @memcpy(self.error_message[0..message.len], message);
        signal(self.wake_main);
    }
    /// Launches spawned since the last call, copied into `out`.
    pub fn takeStarted(self: *Worker, out: *[8]Launched) []const Launched {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        const length = self.started_len;
        @memcpy(out[0..length], self.started[0..length]);
        self.started_len = 0;
        return out[0..length];
    }
    /// A process another thread of the desktop started (`transfers.zig`
    /// starting Files): handed to the main loop like a launch.
    pub fn adoptStarted(self: *Worker, pid: i32, app_name: []const u8) !void {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        if (self.started_len == self.started.len) return error.TooManyLaunches;
        var started = Launched{ .token = 0, .pid = pid };
        started.setApp(app_name);
        self.started[self.started_len] = started;
        self.started_len += 1;
        signal(self.wake_main);
    }

    /// The environment children get, copied under the mutex (the worker
    /// swaps it when the session's changes).
    pub fn cloneChildEnv(self: *Worker) !std.process.Environ.Map {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        return self.child_env.clone(a);
    }

    pub fn takeOpenWithResult(self: *Worker) ?OpenWithResult {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        const result = self.open_with_result;
        self.open_with_result = null;
        return result;
    }

    pub fn takeOpenWithLaunchResult(self: *Worker) ?OpenWithLaunchResult {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        const result = self.open_with_launch_result;
        self.open_with_launch_result = null;
        return result;
    }

    pub fn takeLaunched(self: *Worker) ?Launched {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        const result = self.launched;
        self.launched = null;
        return result;
    }
    pub fn take(self: *Worker) ?*Snapshot {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        const result = self.pending;
        self.pending = null;
        return result;
    }
    pub fn enqueue(self: *Worker, cmd: Command) void {
        _ = self.enqueueOwned(cmd);
    }

    fn enqueueOwned(self: *Worker, cmd: Command) bool {
        var owned = cmd;
        owned.path = a.dupe(u8, cmd.path) catch {
            self.failedEnqueue(cmd);
            return false;
        };
        owned.value = a.dupe(u8, cmd.value) catch {
            a.free(owned.path);
            self.failedEnqueue(cmd);
            return false;
        };
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        if (self.stop.load(.acquire)) {
            a.free(owned.path);
            a.free(owned.value);
            self.failedEnqueue(cmd);
            return false;
        }
        self.commands.append(a, owned) catch {
            a.free(owned.path);
            a.free(owned.value);
            self.failedEnqueue(cmd);
            return false;
        };
        signal(self.wake_worker);
        return true;
    }
    /// Transfers an owned picker request to the worker; no GIO launch runs on
    /// the compositor thread.
    pub fn enqueueLaunchIntent(self: *Worker, intent: associations.LaunchIntent, token: u64) bool {
        return self.enqueueOwned(.{ .kind = .launch_intent, .path = "", .launch_intent = intent, .token = token });
    }

    /// Copies selected paths before queueing MIME/application discovery.
    pub fn requestOpenWith(self: *Worker, paths: []const []const u8, token: u64) bool {
        const items = a.alloc([]const u8, paths.len) catch return false;
        var owned: OwnedPaths = .{ .items = items };
        for (paths) |path| {
            const copy = a.dupe(u8, path) catch {
                owned.deinit();
                return false;
            };
            items[owned.len] = copy;
            owned.len += 1;
        }
        return self.enqueueOwned(.{ .kind = .open_with_discover, .path = "", .paths = owned, .token = token });
    }
    /// Main thread: install a fresh token before queueing. Zero is reserved.
    pub fn beginDrop(self: *Worker) u64 {
        _ = c.pthread_mutex_lock(&self.drop_mutex);
        defer _ = c.pthread_mutex_unlock(&self.drop_mutex);
        const token = self.drop_next_token;
        self.drop_next_token +%= 1;
        if (self.drop_next_token == 0) self.drop_next_token = 1;
        self.drop_active_token = token;
        self.drop_completed_token = 0;
        self.drop_completed_success = false;
        return token;
    }

    /// Transfers and worker thread: publish only for the current request.
    pub fn completeDrop(self: *Worker, token: u64, success: bool) void {
        if (token == 0) return;
        _ = c.pthread_mutex_lock(&self.drop_mutex);
        if (self.drop_active_token != token or self.drop_completed_token == token) {
            _ = c.pthread_mutex_unlock(&self.drop_mutex);
            return;
        }
        self.drop_completed_success = success;
        self.drop_completed_token = token;
        _ = c.pthread_mutex_unlock(&self.drop_mutex);
        signal(self.wake_main);
    }

    /// Main thread: a completion cannot finish a different drag or paste.
    pub fn takeDropCompletion(self: *Worker, token: u64) ?bool {
        _ = c.pthread_mutex_lock(&self.drop_mutex);
        defer _ = c.pthread_mutex_unlock(&self.drop_mutex);
        if (token == 0 or self.drop_completed_token != token or self.drop_active_token != token) return null;
        const success = self.drop_completed_success;
        self.drop_active_token = 0;
        self.drop_completed_token = 0;
        return success;
    }

    fn failedEnqueue(self: *Worker, cmd: Command) void {
        if (cmd.fd >= 0) _ = c.close(cmd.fd);
        cmd.releasePayload();
        if (cmd.kind == .drop) self.completeDrop(cmd.token, false);
    }
    /// Home and Trash, listed first. `REDIWM_DESKTOP_BUILTINS=0` omits them.
    fn appendBuiltins(self: *Worker, mem: std.mem.Allocator, list: *std.ArrayList(Item), saved: []const u8) !void {
        if (self.environ.getPosix("REDIWM_DESKTOP_BUILTINS")) |value| if (std.mem.eql(u8, value, "0")) return;
        const home = self.environ.getPosix("HOME") orelse return;
        const data_home = if (self.environ.getPosix("XDG_DATA_HOME")) |value| try mem.dupe(u8, value) else try std.fmt.allocPrint(mem, "{s}/.local/share", .{home});
        const trash_files = try std.fmt.allocPrint(mem, "{s}/Trash/files", .{data_home});
        // Files browses the trash by path; it must exist before the first deletion.
        std.Io.Dir.cwd().createDirPath(self.io, trash_files) catch {};
        const size = self.icon_size.load(.acquire);
        const entries = [_]struct { kind: Builtin, name: []const u8, path: []const u8, glyph: @import("ui").layout.IconId }{
            .{ .kind = .home, .name = i18n.tr("Home"), .path = home, .glyph = .home },
            .{ .kind = .trash, .name = i18n.tr("Trash"), .path = trash_files, .glyph = .trash_can },
        };
        // Only a pack's own artwork replaces the glyph, as in the Files sidebar; an installed theme's user-home is a folder.
        for (entries) |entry| try list.append(mem, .{ .path = try mem.dupe(u8, entry.path), .name = entry.name, .icon = icons.getPack(self.theme_cfg, self.io, if (entry.kind == .home) "user-home" else "user-trash", size) orelse builtinIcon(entry.glyph, size, self.theme_cfg.generation), .folder = true, .cell = config.lookup(mem, saved, entry.path), .builtin = entry.kind });
    }
    fn scan(self: *Worker) !*Snapshot {
        _ = c.pthread_mutex_lock(&self.mutex);
        if (self.pending_theme) |next| {
            if (self.theme_owned) {
                a.free(self.theme_cfg.theme_name);
                a.free(self.theme_cfg.override_root);
            }
            self.theme_cfg = next;
            self.theme_owned = true;
            self.pending_theme = null;
        }
        _ = c.pthread_mutex_unlock(&self.mutex);

        const snap = try a.create(Snapshot);
        snap.* = .{ .arena = std.heap.ArenaAllocator.init(a), .items = &.{} };
        errdefer snap.destroy();
        snap.catalog = self.catalog;
        const mem = snap.arena.allocator();
        var list: std.ArrayList(Item) = .empty;
        const settings_path = try std.fmt.allocPrint(mem, "{s}/config.toml", .{std.fs.path.dirname(self.layout).?});
        const settings = std.Io.Dir.cwd().readFileAlloc(self.io, settings_path, mem, .limited(65536)) catch "";
        var wallpaper_path: []const u8 = "";
        var wallpaper_mode: @import("wallpaper.zig").Mode = .fill;
        var lines = std.mem.splitScalar(u8, settings, '\n');
        while (lines.next()) |line| {
            const equals = std.mem.indexOfScalar(u8, line, '=') orelse continue;
            const key = std.mem.trim(u8, line[0..equals], " \t");
            const value = std.mem.trim(u8, line[equals + 1 ..], " \t\r");
            if (std.mem.eql(u8, key, "wallpaper")) {
                const parsed = std.json.parseFromSlice([]const u8, mem, value, .{ .allocate = .alloc_always }) catch continue;
                wallpaper_path = parsed.value;
            } else if (std.mem.eql(u8, key, "wallpaper_mode")) wallpaper_mode = std.meta.stringToEnum(@import("wallpaper.zig").Mode, std.mem.trim(u8, value, "\"")) orelse .fill else if (std.mem.eql(u8, key, "bottom_exclusion")) snap.bottom = std.math.clamp(std.fmt.parseInt(i32, value, 10) catch 64, 0, 4096) else if (std.mem.eql(u8, key, "icon_only_input")) snap.icon_only = std.mem.eql(u8, value, "true");
        }
        if (wallpaper_path.len > 0) snap.wallpaper = @import("wallpaper.zig").load(mem, self.io, wallpaper_path, wallpaper_mode) catch null;

        const saved = std.Io.Dir.cwd().readFileAlloc(self.io, self.layout, mem, .limited(4 * 1024 * 1024)) catch "";
        try self.appendBuiltins(mem, &list, saved);
        var dir = try std.Io.Dir.cwd().openDir(self.io, self.dir, .{ .iterate = true });
        defer dir.close(self.io);
        var entries = dir.iterate();
        while (try entries.next(self.io)) |entry| {
            if (std.mem.startsWith(u8, entry.name, ".")) continue;
            const path = try std.fmt.allocPrintSentinel(mem, "{s}/{s}", .{ self.dir, entry.name }, 0);
            var stat: c.struct_stat = undefined;
            const folder = c.stat(path, &stat) == 0 and stat.st_mode & c.S_IFMT == c.S_IFDIR;
            var own_stat: c.struct_stat = undefined;
            const has_own_stat = c.lstat(path, &own_stat) == 0;
            var item = Item{ .inode = if (has_own_stat) own_stat.st_ino else 0, .device = if (has_own_stat) own_stat.st_dev else 0, .bytes = if (has_own_stat) own_stat.st_size else 0, .path = path, .name = try mem.dupe(u8, entry.name), .icon = null, .folder = folder, .cell = config.lookup(mem, saved, path) };
            const resolved = if (entry.kind == .sym_link) c.realpath(path, null) else null;
            defer if (resolved != null) c.free(resolved);
            const target_name = if (resolved != null) std.mem.span(resolved) else entry.name;
            var icon_name: []const u8 = if (folder) theme.folderName(mem, self.io, self.environ, path) else mimeIcon(target_name);
            if (!folder and std.mem.endsWith(u8, target_name, ".desktop")) {
                const content = std.Io.Dir.cwd().readFileAlloc(self.io, path, mem, .limited(512 * 1024)) catch continue;
                const parsed = applications.parseDesktopFile(mem, content, applications.Locale.fromEnv(self.environ)) orelse continue;
                if (parsed.hidden or parsed.no_display or !parsed.is_application) continue;
                if (self.trustedLauncher(mem, path, entry.name, parsed)) {
                    item.name = parsed.name orelse entry.name;
                    item.exec = parsed.exec orelse "";
                    item.terminal = parsed.terminal;
                    icon_name = parsed.icon orelse "application-x-executable";
                } else {
                    // Its own Name and Icon could pass it off as a document.
                    item.untrusted = true;
                }
            }
            item.icon = icons.get(self.theme_cfg, self.io, icon_name, self.icon_size.load(.acquire));
            if (item.icon == null and folder) item.icon = icons.get(self.theme_cfg, self.io, "folder", self.icon_size.load(.acquire));
            try list.append(mem, item);
        }
        std.mem.sort(Item, list.items, {}, struct {
            fn less(_: void, left: Item, right: Item) bool {
                if ((left.builtin != .none) != (right.builtin != .none)) return left.builtin != .none;
                if (left.builtin != .none) return @backingInt(left.builtin) < @backingInt(right.builtin);
                return std.ascii.lessThanIgnoreCase(left.name, right.name);
            }
        }.less);
        snap.items = try list.toOwnedSlice(mem);
        return snap;
    }
    /// KDE's rule for launchers outside the menus: an installed entry or a
    /// link to one, a root-owned file, or a file marked executable. Also an
    /// exact copy of an installed entry (what Add Application… makes), which
    /// can only start that installed program. Anything else that lands on the
    /// desktop (a download, an archive, a USB stick) stays a plain file.
    fn trustedLauncher(self: *Worker, mem: std.mem.Allocator, path: [:0]const u8, file_name: []const u8, parsed: applications.ParsedEntry) bool {
        const app_dirs = applications.resolveApplicationDirs(mem, self.environ) catch return false;
        if (c.realpath(path, null)) |real| {
            defer c.free(real);
            const target = std.mem.span(real);
            for (app_dirs) |dir| {
                const zdir = mem.dupeSentinel(u8, dir, 0) catch continue;
                const canonical = c.realpath(zdir, null) orelse continue;
                defer c.free(canonical);
                const prefix = std.mem.span(canonical);
                if (target.len > prefix.len and std.mem.startsWith(u8, target, prefix) and target[prefix.len] == '/') return true;
            }
        }
        var stat: c.struct_stat = undefined;
        if (c.stat(path, &stat) != 0) return false;
        if (stat.st_uid == 0 or c.access(path, c.X_OK) == 0) return true;
        for (app_dirs) |dir| {
            const installed_path = std.fmt.allocPrint(mem, "{s}/{s}", .{ dir, file_name }) catch continue;
            const content = std.Io.Dir.cwd().readFileAlloc(self.io, installed_path, mem, .limited(512 * 1024)) catch continue;
            const installed = applications.parseDesktopFile(mem, content, applications.Locale.fromEnv(self.environ)) orelse return false;
            // The first match is the entry the menus use.
            return sameText(installed.exec, parsed.exec) and sameText(installed.path, parsed.path) and installed.terminal == parsed.terminal;
        }
        return false;
    }
    fn run(self: *Worker) void {
        std.Io.Dir.cwd().createDirPath(self.io, self.dir) catch |err| {
            std.log.err("desktop directory: {}", .{err});
            return;
        };
        const zdir = a.dupeSentinel(u8, self.dir, 0) catch return;
        defer a.free(zdir);
        // Without file watching `watcher.fd` stays -1 and only commands wake the loop.
        var watcher = platform.watch.Watcher.init() catch platform.watch.Watcher{};
        defer watcher.deinit();
        var watch = platform.watch.none;
        while (!self.stop.load(.acquire)) {
            if (watcher.fd >= 0 and watch < 0) {
                _ = c.mkdir(zdir, 0o755);
                watch = watcher.add(self.dir, .listing) orelse platform.watch.none;
            }
            _ = c.pthread_mutex_lock(&self.mutex);
            if (self.pending_child_env) |env| {
                self.child_env.deinit();
                self.child_env = env;
                self.pending_child_env = null;
            }
            const commands = self.commands;
            self.commands = .empty;
            _ = c.pthread_mutex_unlock(&self.mutex);
            var cmds = commands;
            for (cmds.items) |cmd| {
                if (self.stop.load(.acquire)) {
                    self.failedEnqueue(cmd);
                    a.free(cmd.path);
                    a.free(cmd.value);
                    continue;
                }
                self.execute(cmd) catch |err| {
                    std.log.err("desktop {s}: {}", .{ @tagName(cmd.kind), err });
                    self.reportError(@tagName(cmd.kind), err);
                };
                a.free(cmd.path);
                a.free(cmd.value);
                cmd.releasePayload();
                self.refresh.store(true, .release);
            }
            cmds.deinit(a);
            if (self.stop.load(.acquire)) break;
            if (self.refresh.swap(false, .acq_rel)) {
                if (self.scan()) |snap| {
                    _ = c.pthread_mutex_lock(&self.mutex);
                    const old = self.pending;
                    // Preserve an unconsumed result when a file change replaces a snapshot.
                    snap.created_folder = self.created_folder;
                    self.created_folder = null;
                    if (old) |previous| {
                        if (snap.created_folder == null) {
                            snap.created_folder = previous.created_folder;
                            previous.created_folder = null;
                        }
                    }
                    self.pending = snap;
                    _ = c.pthread_mutex_unlock(&self.mutex);
                    signal(self.wake_main);
                    if (old) |previous| previous.destroy();
                } else |err| std.log.warn("desktop scan: {}", .{err});
            }
            var fds = [2]c.struct_pollfd{
                .{ .fd = self.wake_worker, .events = c.POLLIN, .revents = 0 },
                .{ .fd = watcher.fd, .events = c.POLLIN, .revents = 0 },
            };
            // Only a failed watch retry needs a clock; commands and
            // filesystem changes wake the poll directly.
            const timeout: c_int = if (watcher.fd >= 0 and watch < 0) 1000 else -1;
            _ = c.poll(&fds, fds.len, timeout);
            if (fds[0].revents & c.POLLIN != 0) drain(self.wake_worker);
            if (fds[1].revents & c.POLLIN != 0) {
                var events: struct {
                    watch: platform.watch.Watch,
                    fn event(pending_events: *@This(), ev: platform.watch.Event) void {
                        if (ev.flags.lost()) pending_events.watch = platform.watch.none;
                    }
                } = .{ .watch = watch };
                watcher.drain(&events, @TypeOf(events).event) catch {};
                watch = events.watch;
                self.refresh.store(true, .release);
            }
        }
    }
    const AssociationLaunch = struct {
        worker: *Worker,
        token: u64,
        name: []const u8,
        pid: i32 = 0,

        fn observed(_: *anyopaque, pid: c_int, data: ?*anyopaque) callconv(.c) void {
            const launch: *AssociationLaunch = @ptrCast(@alignCast(data orelse return));
            launch.pid = pid;
            // GIO owns the child. A full placement queue must not kill it.
            launch.worker.adoptStarted(pid, launch.name) catch {};
        }
    };

    fn launchAssociated(self: *Worker, cmd: Command, mem: std.mem.Allocator) !void {
        const filename = try mem.dupeSentinel(u8, cmd.path, 0);
        var app = try associations.DefaultApplication.resolve(filename);
        defer app.deinit();
        var launch: AssociationLaunch = .{ .worker = self, .token = cmd.token, .name = app.id() };
        var why: associations.Why = .{};
        app.launchObserved(filename, AssociationLaunch.observed, &launch, &why) catch |err| {
            std.log.warn("Desktop association launch failed for {s} ({s}): {s}", .{ cmd.path, launch.name, why.text() });
            return err;
        };
        if (cmd.token != 0) {
            var result = Launched{ .token = cmd.token, .pid = launch.pid };
            result.setApp(launch.name);
            _ = c.pthread_mutex_lock(&self.mutex);
            self.launched = result;
            _ = c.pthread_mutex_unlock(&self.mutex);
            signal(self.wake_main);
        }
    }

    fn execute(self: *Worker, cmd: Command) !void {
        switch (cmd.kind) {
            .open_with_discover => {
                const selected = cmd.paths orelse return error.MissingOpenWithPaths;
                var result = OpenWithResult{ .token = cmd.token };
                result.apps = associations.Applications.init(a, selected.items, "") catch |err| {
                    const message = @errorName(err);
                    result.error_len = @min(message.len, result.error_buf.len);
                    @memcpy(result.error_buf[0..result.error_len], message[0..result.error_len]);
                    _ = c.pthread_mutex_lock(&self.mutex);
                    if (self.open_with_result) |old_result| {
                        var previous = old_result;
                        previous.deinit();
                    }
                    self.open_with_result = result;
                    _ = c.pthread_mutex_unlock(&self.mutex);
                    signal(self.wake_main);
                    return;
                };
                _ = c.pthread_mutex_lock(&self.mutex);
                if (self.open_with_result) |old_result| {
                    var previous = old_result;
                    previous.deinit();
                }
                self.open_with_result = result;
                _ = c.pthread_mutex_unlock(&self.mutex);
                signal(self.wake_main);
            },
            .launch_intent => {
                const intent = cmd.launch_intent orelse return error.MissingLaunchIntent;
                var launch: AssociationLaunch = .{ .worker = self, .token = cmd.token, .name = intent.appId() };
                var why: associations.Why = .{};
                var result = OpenWithLaunchResult{ .token = cmd.token };
                intent.executeObserved(AssociationLaunch.observed, &launch, &why) catch |err| {
                    result.default_failed = err == error.DefaultFailed;
                    const message = if (why.text().len > 0) why.text() else @errorName(err);
                    result.error_len = @min(message.len, result.error_buf.len);
                    @memcpy(result.error_buf[0..result.error_len], message[0..result.error_len]);
                    _ = c.pthread_mutex_lock(&self.mutex);
                    if (launch.pid > 0 and cmd.token != 0) {
                        var launched = Launched{ .token = cmd.token, .pid = launch.pid };
                        launched.setApp(launch.name);
                        self.launched = launched;
                    }
                    self.open_with_launch_result = result;
                    _ = c.pthread_mutex_unlock(&self.mutex);
                    signal(self.wake_main);
                    return;
                };
                result.succeeded = true;
                _ = c.pthread_mutex_lock(&self.mutex);
                if (cmd.token != 0) {
                    var launched = Launched{ .token = cmd.token, .pid = launch.pid };
                    launched.setApp(launch.name);
                    self.launched = launched;
                }
                self.open_with_launch_result = result;
                _ = c.pthread_mutex_unlock(&self.mutex);
                signal(self.wake_main);
            },
            .send => {
                defer _ = c.close(cmd.fd);
                _ = c.fcntl(cmd.fd, c.F_SETFL, @as(c_int, c.O_NONBLOCK));
                var offset: usize = 0;
                while (offset < cmd.value.len) {
                    var waiting = c.struct_pollfd{ .fd = cmd.fd, .events = c.POLLOUT, .revents = 0 };
                    if (c.poll(&waiting, 1, 1000) <= 0) return error.TransferTimeout;
                    const written = c.write(cmd.fd, cmd.value.ptr + offset, cmd.value.len - offset);
                    if (written <= 0) return error.TransferFailed;
                    offset += @intCast(written);
                }
            },
            .catalog => {
                if (self.catalog.len == 0) {
                    const entries = (try applications.scanAll(self.catalog_arena.allocator(), self.io, self.environ)).entries;
                    std.mem.sort(applications.AppEntry, entries, {}, struct {
                        fn less(_: void, lhs: applications.AppEntry, rhs: applications.AppEntry) bool {
                            return std.ascii.lessThanIgnoreCase(lhs.name, rhs.name);
                        }
                    }.less);
                    self.catalog = entries;
                }
            },
            .settings => {
                const path = try std.fmt.allocPrint(a, "{s}/config.toml", .{std.fs.path.dirname(self.layout).?});
                defer a.free(path);
                try std.Io.Dir.cwd().createDirPath(self.io, std.fs.path.dirname(path).?);
                if (std.Io.Dir.cwd().readFileAlloc(self.io, path, a, .limited(65536))) |existing| {
                    a.free(existing);
                } else |_| {
                    try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = "# RediWM desktop (~/.config/rediwm-desktop): choose Refresh after editing\nwallpaper = \"\"\nwallpaper_mode = \"fill\"\nbottom_exclusion = 64\nicon_only_input = false\n" });
                }
                try self.execute(.{ .kind = .launch, .path = path });
            },
            .drop => {
                defer _ = c.close(cmd.fd);
                errdefer self.completeDrop(cmd.token, false);
                var arena = std.heap.ArenaAllocator.init(a);
                defer arena.deinit();
                const mem = arena.allocator();
                const data = try readDropPayload(mem, cmd.fd, &self.stop);
                // Only explicit drag actions and clipboard paste are supported.
                const is_cut = std.mem.startsWith(u8, data, "cut\n") or
                    std.mem.startsWith(u8, data, "cut\r\n");
                const operation: @import("transfers.zig").Operation = cmd.drop_operation orelse
                    if (std.mem.eql(u8, cmd.value, "paste"))
                        (if (is_cut) .move else .copy)
                    else
                        return error.UnsupportedDropOperation;
                var sources: std.ArrayList([]const u8) = .empty;
                defer {
                    for (sources.items) |source| a.free(source);
                    sources.deinit(a);
                }
                var lines = std.mem.splitScalar(u8, data, '\n');
                while (lines.next()) |raw| {
                    const uri = std.mem.trim(u8, raw, " \t\r");
                    if (uri.len == 0 or uri[0] == '#') continue;
                    if (cmd.drop_operation == null and
                        (std.mem.eql(u8, uri, "copy") or std.mem.eql(u8, uri, "cut"))) continue;
                    const path = try @import("dnd.zig").localPath(mem, uri);
                    const owned = try a.dupe(u8, path);
                    sources.append(a, owned) catch |err| {
                        a.free(owned);
                        return err;
                    };
                }
                {
                    if (sources.items.len == 0) return error.EmptyTransfer;
                    if (self.stop.load(.acquire)) return error.TransferCancelled;
                    const list = try sources.toOwnedSlice(a);
                    const destination: ?[]const u8 = if (operation == .trash) null else a.dupe(u8, cmd.path) catch |err| {
                        for (list) |source| a.free(source);
                        a.free(list);
                        return err;
                    };
                    // Submitted: the transfer thread owns them now.
                    self.transfers.submit(.{
                        .operation = operation,
                        .sources = list,
                        .destination = destination,
                        .tracked_drop = true,
                        .drop_token = cmd.token,
                    });
                }
            },
            .save => {
                try std.Io.Dir.cwd().createDirPath(self.io, std.fs.path.dirname(self.layout).?);
                const temp = try std.fmt.allocPrint(a, "{s}.tmp", .{self.layout});
                defer a.free(temp);
                try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = temp, .data = cmd.value });
                try std.Io.Dir.renameAbsolute(temp, self.layout, self.io);
            },
            .launch => {
                var arena = std.heap.ArenaAllocator.init(a);
                defer arena.deinit();
                const mem = arena.allocator();
                const policy = @import("../files/opening_policy.zig");
                const bundled: ?[]const u8 = if (cmd.folder or cmd.value.len != 0)
                    null
                else if (policy.prefersEditor(cmd.path))
                    "rediwm-editor"
                else if (policy.prefersPdf(cmd.path))
                    "rediwm-pdf"
                else
                    null;
                if (!cmd.folder and cmd.value.len == 0 and bundled == null) return self.launchAssociated(cmd, mem);
                var sibling: [platform.exe.max_path]u8 = undefined;
                var args: std.ArrayList([]const u8) = .empty;
                const defaults = @import("../config_runtime/default_apps.zig");
                const preferences = defaults.load(mem, self.io, self.environ);
                const entries = if ((cmd.folder and preferences.file_manager.len > 0) or (cmd.terminal and preferences.terminal.len > 0))
                    (try applications.scanAll(mem, self.io, self.environ)).entries
                else
                    &.{};
                var cwd: std.process.Child.Cwd = .inherit;
                if (bundled) |program| {
                    try args.appendSlice(mem, &.{ platform.exe.siblingOrName(&sibling, program), "--", cmd.path });
                } else if (cmd.value.len > 0) {
                    if (cmd.terminal) try args.appendSlice(mem, try defaults.terminalPrefix(mem, defaults.find(entries, preferences.terminal), self.environ));
                    const parsed = try @import("../start_menu/launch.zig").parseExec(mem, cmd.value, null);
                    try args.appendSlice(mem, parsed);
                    if (cmd.launch_file) try args.append(mem, cmd.path);
                } else if (if (cmd.folder) defaults.find(entries, preferences.file_manager) else null) |entry| {
                    if (entry.terminal) try args.appendSlice(mem, try defaults.terminalPrefix(mem, defaults.find(entries, preferences.terminal), self.environ));
                    const uris = try @import("dnd.zig").uriList(mem, &.{cmd.path});
                    const uri = std.mem.trimEnd(u8, uris, "\r\n");
                    const parsed = if (entry.exec.len == 0 and entry.dbus_activatable)
                        try mem.dupe([]const u8, &.{ "gio", "launch", entry.desktop_file_path, uri })
                    else
                        try @import("../start_menu/launch.zig").parseExecUris(mem, entry.exec, entry, &.{uri});
                    try args.appendSlice(mem, parsed);
                    // Entries without file field codes still need the requested folder.
                    const without = try @import("../start_menu/launch.zig").parseExec(mem, entry.exec, entry);
                    if (without.len == parsed.len) try args.append(mem, cmd.path);
                    if (entry.path) |path| {
                        if (path.len > 0) cwd = .{ .path = path };
                    }
                } else {
                    try args.appendSlice(mem, &.{ if (cmd.folder and executable(self.environ, "rediwm-files")) "rediwm-files" else "xdg-open", cmd.path });
                }
                if (args.items.len == 0) return error.EmptyCommand;
                var themed: []const []const u8 = args.items;
                if (std.mem.eql(u8, std.fs.path.basename(args.items[0]), "foot")) {
                    const cfg_path = @import("config").path.resolvePath(self.environ, mem) catch "";
                    if (@import("config").loader.load(cfg_path, mem, self.io, self.environ)) |loaded| {
                        var cfg = loaded;
                        defer cfg.deinit();
                        themed = try @import("config").terminal_theme.wrap(mem, self.io, args.items, cfg.theme, cfg.compositor.terminal_opacity);
                    } else |_| {}
                }
                var child = try std.process.spawn(self.io, .{ .argv = themed, .cwd = cwd, .environ_map = &self.child_env });
                var launched = Launched{ .token = cmd.token, .pid = child.id orelse 0 };
                launched.setApp(std.fs.path.stem(std.fs.path.basename(cmd.path)));
                // A launcher names its scope; an opened file names it after the program.
                var started = launched;
                if (!std.mem.endsWith(u8, cmd.path, ".desktop")) started.setApp(std.fs.path.basename(args.items[0]));
                _ = c.pthread_mutex_lock(&self.mutex);
                // Ownership must reach the main loop even for launches without
                // feedback tokens. Never leave an untracked child on overflow.
                if (self.started_len == self.started.len) {
                    _ = c.pthread_mutex_unlock(&self.mutex);
                    child.kill(self.io);
                    return error.TooManyLaunches;
                }
                if (cmd.token != 0) self.launched = launched;
                self.started[self.started_len] = started;
                self.started_len += 1;
                _ = c.pthread_mutex_unlock(&self.mutex);
                signal(self.wake_main);
            },
            .folder => {
                var suffix: usize = 1;
                while (true) : (suffix += 1) {
                    const path = if (suffix == 1) try a.dupeSentinel(u8, cmd.path, 0) else try std.fmt.allocPrintSentinel(a, "{s} ({d})", .{ cmd.path, suffix }, 0);
                    const result = c.mkdir(path, 0o755);
                    if (result == 0) {
                        if (self.created_folder) |previous| a.free(previous.path);
                        self.created_folder = .{ .path = path, .token = cmd.token };
                        break;
                    }
                    const err = std.posix.errno(result);
                    a.free(path);
                    if (err != .EXIST) return error.CreateFailed;
                }
            },
            .trust => { // Allow Launching: the user's own `chmod u+x`.
                const path_z = try a.dupeSentinel(u8, cmd.path, 0);
                defer a.free(path_z);
                var stat: c.struct_stat = undefined;
                if (c.stat(path_z, &stat) != 0 or stat.st_mode & c.S_IFMT != c.S_IFREG or stat.st_uid != c.getuid()) return error.NotYourFile;
                if (c.chmod(path_z, @intCast((stat.st_mode & 0o7777) | c.S_IXUSR)) != 0) return error.PermissionChangeFailed;
            },
            .file => {
                const path_z = try a.dupeSentinel(u8, cmd.path, 0);
                defer a.free(path_z);
                const fd = c.open(path_z, c.O_WRONLY | c.O_CREAT | c.O_EXCL | c.O_CLOEXEC, @as(c_uint, 0o644));
                if (fd < 0) return error.CreateFailed;
                _ = c.close(fd);
            },
            .rename, .move => { // No overwriting another desktop item.
                const from = try a.dupeSentinel(u8, cmd.path, 0);
                defer a.free(from);
                const to = try a.dupeSentinel(u8, cmd.value, 0);
                defer a.free(to);
                platform.fs.renameNoReplace(from.ptr, to.ptr) catch return error.RenameFailed;
            },
            .link => {
                const from = try a.dupeSentinel(u8, cmd.path, 0);
                defer a.free(from);
                const to = try a.dupeSentinel(u8, cmd.value, 0);
                defer a.free(to);
                if (c.symlink(from, to) != 0) return error.LinkFailed;
            },
            .delete => try @import("../files/ops.zig").deleteItems(self.io, &.{cmd.path}),
            .trash, .empty_trash, .copy => {
                const args: []const []const u8 = switch (cmd.kind) {
                    .trash => &.{ "gio", "trash", "--", cmd.path },
                    .empty_trash => &.{ "gio", "trash", "--empty" },
                    else => &.{ "cp", "-R", "-n", "--", cmd.path, cmd.value },
                };
                var child = try std.process.spawn(self.io, .{ .argv = args, .environ_map = &self.child_env });
                const result = try child.wait(self.io);
                if (result != .exited or result.exited != 0) return error.FileOperationFailed;
            },
        }
    }
};
fn sameText(x: ?[]const u8, y: ?[]const u8) bool {
    if (x == null or y == null) return x == null and y == null;
    return std.mem.eql(u8, x.?, y.?);
}
fn executable(env: std.process.Environ, name: []const u8) bool {
    var paths = std.mem.splitScalar(u8, env.getPosix("PATH") orelse "", ':');
    while (paths.next()) |path| {
        var buf: [4096]u8 = undefined;
        const path_z = std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ path, name }, 0) catch continue;
        if (c.access(path_z, c.X_OK) == 0) return true;
    }
    return false;
}
fn mimeIcon(name: []const u8) []const u8 {
    const ext = std.fs.path.extension(name);
    if (std.ascii.eqlIgnoreCase(ext, ".png") or std.ascii.eqlIgnoreCase(ext, ".jpg") or std.ascii.eqlIgnoreCase(ext, ".svg")) return "image-x-generic";
    if (std.ascii.eqlIgnoreCase(ext, ".pdf")) return "application-pdf";
    if (std.ascii.eqlIgnoreCase(ext, ".mp3") or std.ascii.eqlIgnoreCase(ext, ".flac")) return "audio-x-generic";
    if (std.ascii.eqlIgnoreCase(ext, ".mp4")) return "video-x-generic";
    if (std.ascii.eqlIgnoreCase(ext, ".zip") or std.ascii.eqlIgnoreCase(ext, ".gz")) return "package-x-generic";
    return "text-x-generic";
}


test "desktop worker: stale drop completion cannot finish a later transfer" {
    var worker: Worker = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.pthread_mutex_init(&worker.drop_mutex, null));
    defer _ = c.pthread_mutex_destroy(&worker.drop_mutex);
    worker.drop_active_token = 0;
    worker.drop_completed_token = 0;
    worker.drop_completed_success = false;
    worker.drop_next_token = 1;
    worker.wake_main = -1;
    const first = worker.beginDrop();
    worker.completeDrop(first, true);
    const second = worker.beginDrop();
    try std.testing.expect(worker.takeDropCompletion(second) == null);
    worker.completeDrop(first, true);
    try std.testing.expect(worker.takeDropCompletion(second) == null);
    worker.completeDrop(second, false);
    try std.testing.expectEqual(false, worker.takeDropCompletion(second).?);
    try std.testing.expect(worker.takeDropCompletion(second) == null);
}

test "desktop worker: failed enqueue completes only its own transfer" {
    var worker: Worker = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.pthread_mutex_init(&worker.drop_mutex, null));
    defer _ = c.pthread_mutex_destroy(&worker.drop_mutex);
    worker.drop_active_token = 0;
    worker.drop_completed_token = 0;
    worker.drop_completed_success = false;
    worker.drop_next_token = 1;
    worker.wake_main = -1;
    const old = worker.beginDrop();
    const current = worker.beginDrop();
    worker.failedEnqueue(.{ .kind = .drop, .path = "", .token = old });
    try std.testing.expect(worker.takeDropCompletion(current) == null);
    worker.failedEnqueue(.{ .kind = .drop, .path = "", .token = current });
    try std.testing.expectEqual(false, worker.takeDropCompletion(current).?);
}

const drop_payload_limit = 1024 * 1024;
const drop_deadline_ms = 5000;
const drop_poll_ms = 100;

fn dropNowMs() !i64 {
    var ts: c.struct_timespec = undefined;
    if (c.clock_gettime(c.CLOCK_MONOTONIC, &ts) != 0) return error.TransferClockFailed;
    return @as(i64, ts.tv_sec) * 1000 + @divTrunc(@as(i64, ts.tv_nsec), 1_000_000);
}

fn readDropPayload(mem: std.mem.Allocator, fd: c_int, stop: *const std.atomic.Value(bool)) ![]const u8 {
    if (stop.load(.acquire)) return error.TransferCancelled;
    return readDropPayloadUntil(mem, fd, stop, try dropNowMs() + drop_deadline_ms);
}

fn readDropPayloadUntil(mem: std.mem.Allocator, fd: c_int, stop: *const std.atomic.Value(bool), deadline: i64) ![]const u8 {
    const flags = c.fcntl(fd, c.F_GETFL);
    if (flags < 0 or c.fcntl(fd, c.F_SETFL, flags | @as(c_int, c.O_NONBLOCK)) < 0)
        return error.TransferFailed;
    var data: std.ArrayList(u8) = .empty;
    errdefer data.deinit(mem);
    while (true) {
        if (stop.load(.acquire)) return error.TransferCancelled;
        const remaining = deadline - try dropNowMs();
        if (remaining <= 0) return error.TransferTimeout;
        var waiting = c.struct_pollfd{ .fd = fd, .events = c.POLLIN, .revents = 0 };
        const ready = c.poll(&waiting, 1, @intCast(@min(remaining, drop_poll_ms)));
        if (ready < 0) {
            if (std.posix.errno(ready) == .INTR) continue;
            return error.TransferFailed;
        }
        if (ready == 0) continue;
        if (stop.load(.acquire)) return error.TransferCancelled;
        if (try dropNowMs() >= deadline) return error.TransferTimeout;
        var buf: [4096]u8 = undefined;
        const got = c.read(fd, &buf, buf.len);
        if (got == 0) return try data.toOwnedSlice(mem);
        if (got < 0) {
            const err = std.posix.errno(got);
            if (err == .INTR or err == .AGAIN) continue;
            return error.TransferFailed;
        }
        const count: usize = @intCast(got);
        if (count >= drop_payload_limit - data.items.len) return error.TransferTooLarge;
        try data.appendSlice(mem, buf[0..count]);
    }
}

test "desktop worker: cancelled URI observation does not read" {
    var stop = std.atomic.Value(bool).init(true);
    // Cancellation must win even if the descriptor is invalid.
    try std.testing.expectError(error.TransferCancelled, readDropPayload(std.testing.allocator, -1, &stop));
}

test "desktop worker: stopped queue rejects drop and closes descriptor" {
    var worker: Worker = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.pthread_mutex_init(&worker.mutex, null));
    defer _ = c.pthread_mutex_destroy(&worker.mutex);
    try std.testing.expectEqual(@as(c_int, 0), c.pthread_mutex_init(&worker.drop_mutex, null));
    defer _ = c.pthread_mutex_destroy(&worker.drop_mutex);
    worker.drop_active_token = 0;
    worker.drop_completed_token = 0;
    worker.drop_completed_success = false;
    worker.drop_next_token = 1;
    worker.wake_main = -1;
    worker.wake_worker = -1;
    worker.stop = std.atomic.Value(bool).init(true);
    worker.commands = .empty;
    defer worker.commands.deinit(a);
    var fds: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe2(&fds, .{ .CLOEXEC = true }));
    defer _ = c.close(fds[1]);
    const token = worker.beginDrop();
    try std.testing.expect(!worker.enqueueOwned(.{ .kind = .drop, .path = "", .fd = fds[0], .token = token }));
    try std.testing.expectEqual(@as(c_int, -1), c.fcntl(fds[0], c.F_GETFL));
    try std.testing.expectEqual(@as(usize, 0), worker.commands.items.len);
    try std.testing.expectEqual(false, worker.takeDropCompletion(token).?);
}

test "desktop worker: URI reception accepts EOF and rejects expired deadline" {
    var stop = std.atomic.Value(bool).init(false);
    var fds: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe2(&fds, .{ .CLOEXEC = true }));
    defer _ = c.close(fds[0]);
    const payload = "file:///tmp/example\n";
    const written = c.write(fds[1], payload.ptr, payload.len);
    _ = c.close(fds[1]);
    try std.testing.expectEqual(@as(isize, payload.len), written);
    try std.testing.expectError(error.TransferTimeout, readDropPayloadUntil(std.testing.allocator, fds[0], &stop, try dropNowMs()));
    const data = try readDropPayload(std.testing.allocator, fds[0], &stop);
    defer std.testing.allocator.free(data);
    try std.testing.expectEqualStrings(payload, data);
}
