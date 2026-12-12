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
const note_store = @import("note_store.zig");
const watcher_commands = @import("watcher_commands.zig");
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
    /// Worker-resolved preview; the icon cache owns the pixels.
    new_folder_icon: ?icons.Entry = null,
    new_file_icon: ?icons.Entry = null,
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
    file_cell: ?grid.Cell = null,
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
    pub fn setApp(self: *Launched, value: []const u8) void {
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
    /// Immutable snapshots exchanged separately from the icon directory.
    initial_notes: ?note_store.Snapshot = null,
    pending_notes: ?note_store.Snapshot = null,
    notes_writable: bool = false,
    error_message: [256]u8 = undefined,
    error_len: usize = 0,
    commands: std.ArrayList(Command) = .empty,
    stop: std.atomic.Value(bool) = .init(false),
    refresh: std.atomic.Value(bool) = .init(true),
    thread: ?std.Thread = null,
    drop_done: std.atomic.Value(bool) = .init(false),
    drop_success: std.atomic.Value(bool) = .init(false),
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
        if (self.initial_notes) |*notes| notes.deinit();
        if (self.pending_notes) |*notes| notes.deinit();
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
        _ = c.pthread_mutex_destroy(&self.mutex);
        a.destroy(self);
    }
    pub fn signal(fd: c_int) void {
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

    pub fn enqueueFile(self: *Worker, path: []const u8, cell: grid.Cell) bool {
        return self.enqueueCreation(path, cell, false);
    }

    pub fn enqueueCreation(self: *Worker, path: []const u8, cell: grid.Cell, folder: bool) bool {
        return self.enqueueOwned(.{ .kind = if (folder) .folder else .file, .path = path, .file_cell = cell });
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
    fn failedEnqueue(self: *Worker, cmd: Command) void {
        if (cmd.fd >= 0) _ = c.close(cmd.fd);
        cmd.releasePayload();
        if (cmd.kind == .drop) {
            self.drop_success.store(false, .release);
            self.drop_done.store(true, .release);
        }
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
        // Icon lookup and decoding belong to the worker, never the paint path.
        snap.new_folder_icon = icons.get(self.theme_cfg, self.io, "folder", self.icon_size.load(.acquire));
        snap.new_file_icon = icons.get(self.theme_cfg, self.io, "text-x-generic", self.icon_size.load(.acquire));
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
                const locale = applications.catalogLocale(i18n.resolve("", self.environ));
                const parsed = (applications.readLauncher(mem, self.io, path, locale) catch continue) orelse continue;
                if (parsed.hidden or parsed.no_display) continue;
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
    fn trustedLauncher(self: *Worker, mem: std.mem.Allocator, path: [:0]const u8, file_name: []const u8, parsed: @import("key_file").DesktopEntry) bool {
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
            const locale = applications.catalogLocale(i18n.resolve("", self.environ));
            const installed = (applications.readLauncher(mem, self.io, installed_path, locale) catch continue) orelse return false;
            // The first match is the entry the menus use.
            return sameText(installed.exec, parsed.exec) and sameText(installed.path, parsed.path) and installed.terminal == parsed.terminal;
        }
        return false;
    }
    pub fn takeNotes(self: *Worker) ?note_store.Snapshot {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        const result = self.initial_notes orelse return null;
        self.initial_notes = null;
        self.notes_writable = !result.failed;
        return result;
    }

    /// Only the desktop thread queues saves, after consuming a successful load.
    pub fn saveNotes(self: *Worker, notes: []const note_store.Record) !void {
        if (!self.notes_writable) return error.NotesUnavailable;
        const snapshot = try note_store.Snapshot.capture(notes);
        _ = c.pthread_mutex_lock(&self.mutex);
        var previous = self.pending_notes;
        self.pending_notes = snapshot;
        _ = c.pthread_mutex_unlock(&self.mutex);
        if (previous) |*old| old.deinit();
        signal(self.wake_worker);
    }

    /// Retain a failed write for a final try on shutdown. Only a new snapshot
    /// supersedes it. Unrelated wakeups never retry disk I/O.
    fn flushNotes(self: *Worker, unsaved: *?note_store.Snapshot, final: bool) void {
        _ = c.pthread_mutex_lock(&self.mutex);
        const pending = self.pending_notes;
        self.pending_notes = null;
        _ = c.pthread_mutex_unlock(&self.mutex);
        if (pending) |newest| {
            if (unsaved.*) |*old| old.deinit();
            unsaved.* = newest;
        } else if (!final) return;

        var snapshot = unsaved.* orelse return;
        note_store.save(self.io, self.environ, snapshot.notes) catch |err| {
            if (!final) {
                self.reportError(i18n.tr("save sticky notes"), err);
                return;
            }
            std.log.err("could not save sticky notes on shutdown: {}", .{err});
        };
        snapshot.deinit();
        unsaved.* = null;
    }

    fn run(self: *Worker) void {
        const zdir = a.dupeSentinel(u8, self.dir, 0) catch return;
        defer a.free(zdir);
        const initial = note_store.load(self.io, self.environ) catch |err| failed: {
            std.log.warn("could not load sticky notes: {}", .{err});
            break :failed note_store.Snapshot{ .failed = true };
        };
        _ = c.pthread_mutex_lock(&self.mutex);
        self.initial_notes = initial;
        _ = c.pthread_mutex_unlock(&self.mutex);
        signal(self.wake_main);
        var unsaved: ?note_store.Snapshot = null;
        defer self.flushNotes(&unsaved, true);

        // A missing desktop directory need not prevent saving notes.
        const has_dir = if (std.Io.Dir.cwd().createDirPath(self.io, self.dir)) true else |err| failed: {
            std.log.err("desktop directory: {}", .{err});
            break :failed false;
        };
        // Without file watching `watcher.fd` stays -1 and only commands wake the loop.
        var watcher = if (has_dir) platform.watch.Watcher.init() catch platform.watch.Watcher{} else platform.watch.Watcher{};
        defer watcher.deinit();
        var watch = platform.watch.none;
        while (!self.stop.load(.acquire)) {
            self.flushNotes(&unsaved, false);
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

    pub const launchAssociated = watcher_commands.launchAssociated;
    pub const execute = watcher_commands.execute;
};
fn sameText(x: ?[]const u8, y: ?[]const u8) bool {
    if (x == null or y == null) return x == null and y == null;
    return std.mem.eql(u8, x.?, y.?);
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
