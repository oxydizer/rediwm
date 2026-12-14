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
const trash = @import("../files/trash.zig");
const trash_watch = @import("trash_monitor.zig");
const mounted_volumes = @import("mounted_volumes.zig");
const a = std.heap.c_allocator;
/// `untrusted`: a launcher (.desktop file) shown as the plain file it is,
/// which never runs until the user allows it (`trustedLauncher`).
pub const Item = struct {
    inode: u64 = 0,
    device: u64 = 0,
    bytes: i64 = 0,
    path: []const u8,
    name: []const u8,
    icon: ?icons.Entry,
    exec: []const u8 = "",
    terminal: bool = false,
    folder: bool = false,
    cell: ?grid.Cell = null,
    builtin: Builtin = .none,
    volume: ?mounted_volumes.Entry = null,
    untrusted: bool = false,

    pub fn isFile(self: Item) bool {
        return self.builtin == .none and self.volume == null;
    }
};
/// Icons the desktop always shows: they are not files in the desktop folder,
/// so they cannot be renamed, moved to the Trash or dropped onto.
pub const Builtin = config.Builtin;
pub const CreatedFolder = struct { path: []const u8, token: u64 };
pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    items: []Item,
    theme_generation: u64 = 0,
    trash_state: trash_watch.State = .{},
    volume_revision: u64 = 0,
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

pub const VolumeCapacityResult = struct {
    token: u64,
    target: mounted_volumes.Target,
    capacity: ?@import("volume_capacity.zig").Capacity = null,
    failure: ?@import("volume_capacity.zig").Error = null,
    filesystem: [64]u8 = @splat(0),
    filesystem_len: usize = 0,

    pub fn filesystemType(self: *const VolumeCapacityResult) []const u8 {
        return self.filesystem[0..self.filesystem_len];
    }
};

pub const Command = struct {
    kind: enum { launch, launch_intent, open_with_discover, volume_capacity, volume_eject, save, rename, folder, file, trash, empty_trash, delete, link, copy, move, drop, volume_drop, catalog, settings, send, trust },
    path: []const u8,
    value: []const u8 = "",
    terminal: bool = false,
    folder: bool = false,
    fd: i32 = -1,
    launch_file: bool = false,
    prepare_trash: bool = false,
    volume: ?mounted_volumes.Target = null,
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
    fn setApp(self: *Launched, value: []const u8) void {
        self.app_len = @min(value.len, self.app_buf.len);
        @memcpy(self.app_buf[0..self.app_len], value[0..self.app_len]);
    }
};
/// White glyph from the shell icon set, centred in a transparent square so it
/// sits in the same box as the themed icons. Rasters live for the process,
/// like `icon_cache`'s, because snapshots only borrow their pixels.
const BuiltinIcon = struct { glyph: @import("ui").layout.IconId, entry: icons.Entry };
var builtin_icons: std.ArrayList(BuiltinIcon) = .empty;
pub fn deinitIcons() void {
    for (builtin_icons.items) |slot| a.free(slot.entry.pixels);
    builtin_icons.deinit(a);
    builtin_icons = .empty;
}
pub fn builtinIcon(glyph: @import("ui").layout.IconId, size: i32) ?icons.Entry {
    for (builtin_icons.items) |builtin_icon| if (builtin_icon.glyph == glyph and builtin_icon.entry.size == size) return builtin_icon.entry;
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
    builtin_icons.append(a, .{ .glyph = glyph, .entry = entry }) catch {
        a.free(pixels);
        return null;
    };
    return entry;
}

fn systemIcon(cfg: theme.Config, io: std.Io, builtin: Builtin, trash_full: bool, size: i32) ?icons.Entry {
    const Appearance = struct { name: []const u8, glyph: @import("ui").layout.IconId };
    const appearance: Appearance = switch (builtin) {
        .none => return null,
        .home => .{ .name = "user-home", .glyph = .home },
        .trash => if (trash_full) .{ .name = "user-trash-full", .glyph = .trash_can_full } else .{ .name = "user-trash", .glyph = .trash_can },
    };
    return icons.get(cfg, io, appearance.name, size) orelse builtinIcon(appearance.glyph, size);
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
    notifications: @import("notification_queue.zig").Queue = .{},
    commands: std.ArrayList(Command) = .empty,
    stop: std.atomic.Value(bool) = .init(false),
    refresh: std.atomic.Value(bool) = .init(true),
    thread: ?std.Thread = null,
    drop_done: std.atomic.Value(bool) = .init(false),
    drop_success: std.atomic.Value(bool) = .init(false),
    catalog_arena: std.heap.ArenaAllocator = .init(a),
    catalog: []const applications.AppEntry = &.{},
    icon_size: std.atomic.Value(i32) = .init(56),
    trash_monitor: ?*trash_watch.Monitor = null,
    volume_revision: std.atomic.Value(u64) = .init(0),
    volume_storage: mounted_volumes.Storage = .{},
    eject_request: ?mounted_volumes.Storage.Pending = null,
    launched: ?Launched = null,
    open_with_result: ?OpenWithResult = null,
    open_with_launch_result: ?OpenWithLaunchResult = null,
    volume_capacity_result: ?VolumeCapacityResult = null,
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
        if (builtinsEnabled(env)) {
            self.trash_monitor = startTrashMonitor(env, home) catch |err| blk: {
                std.log.warn("desktop Trash monitoring unavailable: {}", .{err});
                break :blk null;
            };
        }
        errdefer if (self.trash_monitor) |monitor| monitor.stop();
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
        if (self.trash_monitor) |monitor| monitor.stop();
        // Before the mutex and environment it borrows.
        self.transfers.deinit();
        self.notifications.deinit(a);
        for (self.started[0..self.started_len]) |launch| {
            _ = platform.child.reap(launch.pid);
        }
        if (self.wake_worker >= 0) _ = c.close(self.wake_worker);
        if (self.wake_main >= 0) _ = c.close(self.wake_main);
        if (self.pending) |pending| pending.destroy();
        self.volume_capacity_result = null;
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
        _ = c.pthread_mutex_lock(&self.mutex);
        // The worker keeps its original search roots across theme changes.
        next.base_dirs = self.theme_cfg.base_dirs;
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
    /// The low bit is visibility. Other bits fence an earlier monitor instance.
    pub fn setMountedVolumes(self: *Worker, enabled: bool) void {
        const current = self.volume_revision.load(.monotonic);
        if ((current & 1 != 0) == enabled) return;
        self.volume_revision.store(current +% 1, .release);
        self.requestRefresh();
    }
    pub fn takeNotifications(self: *Worker) @import("notification_queue.zig").Queue {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        return self.notifications.detach();
    }
    fn reportError(self: *Worker, operation: []const u8, err: anyerror) void {
        var buf: [256]u8 = undefined;
        const message = if (err == error.VolumeGone)
            i18n.tr("This volume is no longer available.")
        else if (err == error.ReadOnlyVolume)
            i18n.tr("This volume is read-only.")
        else
            i18n.fmt(&buf, i18n.tr("Could not {operation}: {error}"), .{ .operation = operation, .@"error" = @errorName(err) }) catch i18n.tr("File operation failed");
        self.publishVolumeNotice(message);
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

    pub fn takeVolumeCapacityResult(self: *Worker) ?VolumeCapacityResult {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        const result = self.volume_capacity_result;
        self.volume_capacity_result = null;
        return result;
    }

    pub fn requestVolumeEject(self: *Worker, path: []const u8, name: []const u8, target: mounted_volumes.Target) bool {
        return self.enqueueOwned(.{ .kind = .volume_eject, .path = path, .value = name, .volume = target });
    }

    pub fn takeEjectRequest(self: *Worker) ?mounted_volumes.Storage.Pending {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        const request = self.eject_request;
        self.eject_request = null;
        return request;
    }

    pub fn publishVolumeNotice(self: *Worker, message: []const u8) void {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        self.notifications.append(a, message) catch |err| {
            std.log.err("desktop notification queue: {}: {s}", .{ err, message });
            return;
        };
        signal(self.wake_main);
    }

    pub fn requestVolumeCapacity(self: *Worker, path: []const u8, target: mounted_volumes.Target, token: u64) bool {
        return self.enqueueOwned(.{ .kind = .volume_capacity, .path = path, .volume = target, .token = token });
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
        const result = self.pending orelse return null;
        // Leave any created-folder result for the next snapshot to carry forward.
        if (self.pending_theme != null or result.theme_generation != self.theme_cfg.generation) return null;
        if (!std.meta.eql(result.trash_state, self.trashState())) return null;
        if (result.volume_revision != self.volume_revision.load(.acquire)) return null;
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
    fn builtinsEnabled(env: std.process.Environ) bool {
        return !std.mem.eql(u8, env.getPosix("REDIWM_DESKTOP_BUILTINS") orelse "", "0");
    }

    fn startTrashMonitor(env: std.process.Environ, home: []const u8) !*trash_watch.Monitor {
        const path = try trash.filesPath(a, env, home);
        defer a.free(path);
        return trash_watch.Monitor.start(path);
    }

    fn trashState(self: *const Worker) trash_watch.State {
        return if (self.trash_monitor) |monitor| monitor.current() else .{};
    }

    /// Home and Trash, listed first. `REDIWM_DESKTOP_BUILTINS=0` omits them.
    fn appendBuiltins(self: *Worker, mem: std.mem.Allocator, list: *std.ArrayList(Item), saved: []const u8, state: trash_watch.State) !void {
        if (!builtinsEnabled(self.environ)) return;
        const home = self.environ.getPosix("HOME") orelse return;
        const trash_files = try trash.filesPath(mem, self.environ, home);
        const size = self.icon_size.load(.acquire);
        const entries = [_]struct { kind: Builtin, name: []const u8, path: []const u8 }{
            .{ .kind = .home, .name = i18n.tr("Home"), .path = home },
            .{ .kind = .trash, .name = i18n.tr("Trash"), .path = trash_files },
        };
        for (entries) |entry| try list.append(mem, .{ .path = try mem.dupe(u8, entry.path), .name = entry.name, .icon = systemIcon(self.theme_cfg, self.io, entry.kind, state.last_full, size), .folder = true, .cell = config.lookupBuiltin(mem, saved, entry.kind, entry.path), .builtin = entry.kind });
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
        snap.* = .{ .arena = std.heap.ArenaAllocator.init(a), .items = &.{}, .theme_generation = self.theme_cfg.generation, .trash_state = self.trashState(), .volume_revision = self.volume_storage.revision };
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
        try self.appendBuiltins(mem, &list, saved, snap.trash_state);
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
            var item = Item{ .inode = if (has_own_stat) own_stat.st_ino else 0, .device = if (has_own_stat) own_stat.st_dev else 0, .bytes = if (has_own_stat) own_stat.st_size else 0, .path = path, .name = try mem.dupe(u8, entry.name), .icon = null, .folder = folder, .cell = config.lookup(mem, saved, .{ .file = path }) };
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
        try self.volume_storage.append(mem, &list, saved, self.theme_cfg, self.io, self.icon_size.load(.acquire));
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
        var scanned_trash: trash_watch.State = .{};
        const trash_fd = if (self.trash_monitor) |monitor| monitor.ready_fd else -1;
        defer self.volume_storage.deinit();
        while (!self.stop.load(.acquire)) {
            if (self.volume_storage.setRevision(self.volume_revision.load(.acquire), self.environ))
                self.refresh.store(true, .release);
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
            // A command may have cleared the shared wake fd while validating a mount.
            // Always consume both records and completions before blocking again.
            if (self.volume_storage.drain()) self.refresh.store(true, .release);
            var eject_notice: [256]u8 = undefined;
            if (self.volume_storage.takeEjectNotice(&eject_notice)) |message| {
                self.publishVolumeNotice(message);
                self.refresh.store(true, .release);
                if (self.volume_storage.setRevision(self.volume_revision.load(.acquire), self.environ))
                    self.refresh.store(true, .release);
            }
            if (self.refresh.swap(false, .acq_rel)) {
                if (self.scan()) |snap| {
                    scanned_trash = snap.trash_state;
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
            var fds = [_]c.struct_pollfd{
                .{ .fd = self.wake_worker, .events = c.POLLIN, .revents = 0 },
                .{ .fd = watcher.fd, .events = c.POLLIN, .revents = 0 },
                .{ .fd = trash_fd, .events = c.POLLIN, .revents = 0 },
                .{ .fd = self.volume_storage.monitorFd(), .events = c.POLLIN, .revents = 0 },
                .{ .fd = self.volume_storage.mount_fd, .events = c.POLLPRI, .revents = 0 },
            };
            // Only a failed watch retry needs a clock; commands and
            // filesystem changes wake the poll directly.
            const timeout: c_int = if (watcher.fd >= 0 and watch < 0) 1000 else -1;
            _ = c.poll(&fds, fds.len, timeout);
            if (fds[0].revents & c.POLLIN != 0) drain(self.wake_worker);
            if (fds[3].revents & c.POLLIN != 0 and self.volume_storage.drain())
                self.refresh.store(true, .release);
            if (fds[4].revents & (c.POLLPRI | c.POLLERR) != 0) self.refresh.store(true, .release);
            if (fds[2].revents & c.POLLIN != 0) {
                drain(trash_fd);
                if (!std.meta.eql(scanned_trash, self.trashState())) self.refresh.store(true, .release);
            }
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

    fn validateVolumeDrop(self: *Worker, target: mounted_volumes.Target, path: []const u8) !void {
        if (target.revision != self.volume_revision.load(.acquire) or !self.volume_storage.isCurrent(target, path))
            return error.VolumeGone;
        // Advisory rejection only. Files still validates and performs the transfer.
        if (@import("volume_capacity.zig").probe(path, target.mount_id)) |capacity| {
            if (capacity.read_only) return error.ReadOnlyVolume;
        } else |err| {
            if (err == error.MountChanged) return error.VolumeGone;
        }
    }

    fn execute(self: *Worker, cmd: Command) !void {
        switch (cmd.kind) {
            .volume_eject => {
                const target = cmd.volume orelse return error.MissingVolumeTarget;
                if (target.revision != self.volume_revision.load(.acquire)) return error.VolumeGone;
                const request = self.volume_storage.validateEject(target, cmd.path, cmd.value) catch |err| {
                    self.publishVolumeNotice(switch (err) {
                        error.VolumeGone => i18n.tr("This volume is no longer available."),
                        error.DeviceOperationPending => i18n.tr("Ejecting…"),
                        else => i18n.tr("Could not start device operation"),
                    });
                    return;
                };
                _ = c.pthread_mutex_lock(&self.mutex);
                const queued = self.eject_request == null;
                if (queued) self.eject_request = request;
                _ = c.pthread_mutex_unlock(&self.mutex);
                self.publishVolumeNotice(if (queued) i18n.tr("Ejecting…") else i18n.tr("Could not start device operation"));
            },
            .volume_capacity => {
                const target = cmd.volume orelse return error.MissingVolumeTarget;
                var result: VolumeCapacityResult = .{ .token = cmd.token, .target = target };
                if (target.revision != self.volume_revision.load(.acquire) or !self.volume_storage.isCurrent(target, cmd.path)) {
                    result.failure = error.MountChanged;
                } else {
                    if (self.volume_storage.filesystemType(target, cmd.path)) |kind| {
                        result.filesystem_len = @min(kind.len, result.filesystem.len);
                        @memcpy(result.filesystem[0..result.filesystem_len], kind[0..result.filesystem_len]);
                    }
                    if (@import("volume_capacity.zig").probe(cmd.path, target.mount_id)) |value| {
                        result.capacity = value;
                    } else |err| {
                        result.failure = err;
                    }
                }
                // Revocation while probing wins; never publish stats for a stale session.
                if (target.revision != self.volume_revision.load(.acquire) or !self.volume_storage.isCurrent(target, cmd.path)) {
                    result.capacity = null;
                    result.filesystem_len = 0;
                    result.failure = error.MountChanged;
                }
                _ = c.pthread_mutex_lock(&self.mutex);
                self.volume_capacity_result = result;
                _ = c.pthread_mutex_unlock(&self.mutex);
                signal(self.wake_main);
            },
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
            .volume_drop => {
                const target = cmd.volume orelse return error.VolumeGone;
                try self.validateVolumeDrop(target, cmd.path);
                const operation = cmd.drop_operation orelse return error.EmptyTransfer;
                if (operation != .move and operation != .copy) return error.InvalidTransfer;
                const selected = cmd.paths orelse return error.EmptyTransfer;
                const list = try a.alloc([]const u8, selected.len);
                var count: usize = 0;
                errdefer {
                    for (list[0..count]) |source| a.free(source);
                    a.free(list);
                }
                for (selected.items[0..selected.len], list) |source, *owned| {
                    owned.* = try a.dupe(u8, source);
                    count += 1;
                }
                const destination = try a.dupe(u8, cmd.path);
                self.transfers.submit(.{ .operation = operation, .sources = list, .destination = destination });
            },
            .drop => {
                defer _ = c.close(cmd.fd);
                errdefer {
                    self.drop_success.store(false, .release);
                    self.drop_done.store(true, .release);
                    signal(self.wake_main);
                }
                self.drop_success.store(false, .release);
                var arena = std.heap.ArenaAllocator.init(a);
                defer arena.deinit();
                const mem = arena.allocator();
                var data: std.ArrayList(u8) = .empty;
                while (data.items.len < 1024 * 1024) {
                    var waiting = c.struct_pollfd{ .fd = cmd.fd, .events = c.POLLIN, .revents = 0 };
                    if (c.poll(&waiting, 1, 2000) <= 0) return error.TransferTimeout;
                    var buf: [4096]u8 = undefined;
                    const got = c.read(cmd.fd, &buf, buf.len);
                    if (got == 0) break;
                    if (got < 0) return error.TransferFailed;
                    try data.appendSlice(mem, buf[0..@intCast(got)]);
                }
                if (data.items.len >= 1024 * 1024) return error.TransferTooLarge;
                // Trash, copy and move are Files I/O jobs (`transfers.zig`);
                // a link on empty desktop space is not a transfer and stays
                // here.
                const is_cut = std.mem.startsWith(u8, data.items, "cut\n") or
                    std.mem.startsWith(u8, data.items, "cut\r\n");
                const operation: ?@import("transfers.zig").Operation = if (cmd.drop_operation) |explicit|
                    explicit
                else if (std.mem.eql(u8, cmd.value, "trash"))
                    .trash
                else if (cmd.folder or is_cut)
                    .move
                else if (std.mem.eql(u8, cmd.value, "paste"))
                    .copy
                else
                    null;
                var sources: std.ArrayList([]const u8) = .empty;
                defer {
                    for (sources.items) |source| a.free(source);
                    sources.deinit(a);
                }
                var linked = false;
                var lines = std.mem.splitScalar(u8, data.items, '\n');
                while (lines.next()) |raw| {
                    const uri = std.mem.trim(u8, raw, " \t\r");
                    if (uri.len == 0 or uri[0] == '#') continue;
                    if (cmd.drop_operation == null and
                        (std.mem.eql(u8, uri, "copy") or std.mem.eql(u8, uri, "cut"))) continue;
                    const path = try @import("dnd.zig").localPath(mem, uri);
                    if (operation == null) {
                        const dest = try std.fmt.allocPrint(mem, "{s}/{s}", .{ cmd.path, std.fs.path.basename(path) });
                        try self.execute(.{ .kind = .link, .path = path, .value = dest });
                        linked = true;
                        continue;
                    }
                    const owned = try a.dupe(u8, path);
                    sources.append(a, owned) catch |err| {
                        a.free(owned);
                        return err;
                    };
                }
                if (operation) |current| {
                    if (cmd.volume) |target| {
                        try self.validateVolumeDrop(target, cmd.path);
                    }
                    if (sources.items.len == 0) return error.EmptyTransfer;
                    const list = try sources.toOwnedSlice(a);
                    const destination: ?[]const u8 = if (current == .trash) null else a.dupe(u8, cmd.path) catch |err| {
                        for (list) |source| a.free(source);
                        a.free(list);
                        return err;
                    };
                    const places: ?[]grid.Cell = if (cmd.file_cell) |cell| blk: {
                        const cells = a.alloc(grid.Cell, list.len) catch break :blk null;
                        @memset(cells, cell);
                        break :blk cells;
                    } else null;
                    // Submitted: the transfer thread owns them now.
                    self.transfers.submit(.{
                        .operation = current,
                        .sources = list,
                        .destination = destination,
                        .tracked_drop = true,
                        .places = places,
                    });
                } else {
                    if (!linked) return error.EmptyTransfer;
                    self.drop_success.store(true, .release);
                    self.drop_done.store(true, .release);
                    signal(self.wake_main);
                }
            },
            .save => {
                try std.Io.Dir.cwd().createDirPath(self.io, std.fs.path.dirname(self.layout).?);
                const limit = 4 * 1024 * 1024;
                const old = std.Io.Dir.cwd().readFileAlloc(self.io, self.layout, a, .limited(limit)) catch |err| switch (err) {
                    error.FileNotFound => "",
                    else => return err,
                };
                defer a.free(old);
                const data = try config.keepVolumePositions(a, old, cmd.value);
                defer a.free(data);
                if (data.len > limit) return error.LayoutTooLarge;
                const temp = try std.fmt.allocPrint(a, "{s}.tmp", .{self.layout});
                defer a.free(temp);
                try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = temp, .data = data });
                try std.Io.Dir.renameAbsolute(temp, self.layout, self.io);
            },
            .launch => {
                if (cmd.prepare_trash) std.Io.Dir.cwd().createDirPath(self.io, cmd.path) catch {};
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
                if (cmd.volume == null and !cmd.folder and cmd.value.len == 0 and bundled == null) return self.launchAssociated(cmd, mem);
                var sibling: [platform.exe.max_path]u8 = undefined;
                var args: std.ArrayList([]const u8) = .empty;
                const defaults = @import("../config_runtime/default_apps.zig");
                const preferences = defaults.load(mem, self.io, self.environ);
                const entries = if ((cmd.folder and preferences.file_manager.len > 0) or (cmd.terminal and preferences.terminal.len > 0))
                    (try applications.scanAll(mem, self.io, self.environ)).entries
                else
                    &.{};
                var cwd: std.process.Child.Cwd = .inherit;
                if (cmd.volume != null) {
                    try args.appendSlice(mem, &.{ platform.exe.siblingOrName(&sibling, "rediwm-files"), cmd.path });
                } else if (bundled) |program| {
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
                if (cmd.volume) |target| {
                    if (target.revision != self.volume_revision.load(.acquire) or !self.volume_storage.isCurrent(target, cmd.path))
                        return error.VolumeGone;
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
                if (cmd.file_cell) |cell| {
                    const path = try a.dupeSentinel(u8, cmd.path, 0);
                    defer a.free(path);
                    if (c.mkdir(path, 0o755) != 0) return error.CreateFailed;
                    self.transfers.recordLanded(cmd.path, cell);
                    return;
                }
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
                if (cmd.file_cell) |cell| self.transfers.recordLanded(cmd.path, cell);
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
                if (@import("builtin").os.tag == .linux and cmd.kind == .empty_trash) {
                    const home = self.environ.getPosix("HOME") orelse return error.NoHome;
                    const files_dir = try trash.filesPath(a, self.environ, home);
                    defer a.free(files_dir);
                    const deletion = @import("../files/io_deletion.zig");
                    var control: deletion.Control = .{};
                    try deletion.emptyNative(a, files_dir, &control);
                    return;
                }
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

test "desktop system icons follow theme inheritance and reject stale snapshots" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const mem = arena.allocator();
    try tmp.dir.createDirPath(io, "Desktop");
    const home = try tmp.dir.realPathFileAlloc(io, ".", mem);
    const child = "DesktopTestChild";
    const parent = "DesktopTestParent";
    const index = "Directories=56x56/places\n[56x56/places]\nSize=56\nType=Fixed\n";
    const svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"56\" height=\"56\">";
    try tmp.dir.createDirPath(io, child ++ "/56x56/places");
    try tmp.dir.createDirPath(io, parent ++ "/56x56/places");
    try tmp.dir.writeFile(io, .{ .sub_path = child ++ "/index.theme", .data = "[Icon Theme]\nInherits=" ++ parent ++ "\n" ++ index });
    try tmp.dir.writeFile(io, .{ .sub_path = parent ++ "/index.theme", .data = "[Icon Theme]\n" ++ index });
    try tmp.dir.writeFile(io, .{ .sub_path = child ++ "/56x56/places/user-home.svg", .data = svg ++ "<rect width=\"56\" height=\"56\" fill=\"#ff0000\"/></svg>" });
    try tmp.dir.writeFile(io, .{ .sub_path = parent ++ "/56x56/places/user-home.svg", .data = svg ++ "<rect width=\"56\" height=\"56\" fill=\"#00ff00\"/></svg>" });
    try tmp.dir.writeFile(io, .{ .sub_path = parent ++ "/56x56/places/user-trash.svg", .data = svg ++ "<rect width=\"56\" height=\"56\" fill=\"#0000ff\"/></svg>" });
    try tmp.dir.writeFile(io, .{ .sub_path = parent ++ "/56x56/places/user-trash-full.svg", .data = svg ++ "<rect width=\"56\" height=\"56\" fill=\"#ffff00\"/></svg>" });
    const home_env = try std.fmt.allocPrintSentinel(mem, "HOME={s}", .{home}, 0);
    const env = std.process.Environ{ .block = .{ .slice = &.{home_env.ptr} } };
    const cfg = theme.Config{ .theme_name = child, .generation = 9101, .base_dirs = &.{home} };
    var observed: trash_watch.Monitor = .{ .path = "", .ready_fd = -1, .stop_fd = -1 };
    var worker = Worker{
        .io = io,
        .environ = env,
        .child_env = .init(mem),
        .dir = try std.fs.path.join(mem, &.{ home, "Desktop" }),
        .layout = try std.fs.path.join(mem, &.{ home, "layout.toml" }),
        .theme_cfg = cfg,
        .trash_monitor = &observed,
    };
    try std.testing.expectEqual(@as(c_int, 0), c.pthread_mutex_init(&worker.mutex, null));
    defer _ = c.pthread_mutex_destroy(&worker.mutex);
    defer if (worker.theme_owned) {
        a.free(worker.theme_cfg.theme_name);
        a.free(worker.theme_cfg.override_root);
    };
    defer icons.deinit();
    defer deinitIcons();

    const initial = try worker.scan();
    defer initial.destroy();
    try std.testing.expectEqual(@as(u32, 0xffff0000), initial.items[0].icon.?.pixels[0]);
    try std.testing.expectEqual(@as(u32, 0xff0000ff), initial.items[1].icon.?.pixels[0]);
    try std.testing.expectEqual(@as(u32, 0xffffff00), systemIcon(cfg, io, .trash, true, 56).?.pixels[0]);

    worker.pending = initial;
    worker.updateTheme(.{ .theme_name = parent, .generation = 9102, .base_dirs = cfg.base_dirs });
    try std.testing.expect(worker.take() == null);
    const switched = try worker.scan();
    defer switched.destroy();
    try std.testing.expect(worker.take() == null);
    worker.pending = switched;
    try std.testing.expectEqual(switched, worker.take().?);
    try std.testing.expectEqual(@as(u32, 0xff00ff00), switched.items[0].icon.?.pixels[0]);
    try std.testing.expectEqual(@as(u32, 0xff0000ff), switched.items[1].icon.?.pixels[0]);

    // A Trash query can finish after the new theme's first scan. Only
    // publish a snapshot combining the latest observation and theme.
    worker.pending = switched;
    observed.state.store(@bitCast(trash_watch.State{ .presence = .full, .last_full = true }), .release);
    try std.testing.expect(worker.take() == null);
    const full = try worker.scan();
    defer full.destroy();
    worker.pending = full;
    try std.testing.expectEqual(full, worker.take().?);
    try std.testing.expectEqual(@as(u32, 0xff00ff00), full.items[0].icon.?.pixels[0]);
    try std.testing.expectEqual(@as(u32, 0xffffff00), full.items[1].icon.?.pixels[0]);

    worker.updateTheme(.{ .theme_name = "DesktopTestMissing", .generation = 9103, .base_dirs = cfg.base_dirs });
    observed.state.store(@bitCast(trash_watch.State{ .last_full = true }), .release);
    const unavailable = try worker.scan();
    defer unavailable.destroy();
    try std.testing.expectEqual(trash.Presence.unknown, unavailable.trash_state.presence);
    try std.testing.expectEqual(builtinIcon(.trash_can_full, 56).?.pixels.ptr, unavailable.items[1].icon.?.pixels.ptr);
    observed.state.store(@bitCast(trash_watch.State{ .presence = .empty }), .release);
    const fallback = try worker.scan();
    defer fallback.destroy();
    try std.testing.expectEqual(builtinIcon(.home, 56).?.pixels.ptr, fallback.items[0].icon.?.pixels.ptr);
    try std.testing.expectEqual(builtinIcon(.trash_can, 56).?.pixels.ptr, fallback.items[1].icon.?.pixels.ptr);
    try std.testing.expectEqual(builtinIcon(.trash_can_full, 56).?.pixels.ptr, systemIcon(worker.theme_cfg, io, .trash, true, 56).?.pixels.ptr);
    worker.pending = fallback;
    worker.setMountedVolumes(true);
    try std.testing.expect(worker.take() == null);
    worker.setMountedVolumes(false);
    try std.testing.expect(worker.take() == null);
}

test "volume drop rejects stale revision and unavailable provider before submission" {
    var worker: Worker = undefined;
    worker.volume_revision = .init(3);
    worker.volume_storage = .{};
    try std.testing.expectError(error.VolumeGone, worker.validateVolumeDrop(.{ .mount_id = 41, .revision = 1 }, "/mnt/Backup"));
    try std.testing.expectError(error.VolumeGone, worker.validateVolumeDrop(.{ .mount_id = 41, .revision = 3 }, "/mnt/Backup"));
    try std.testing.expectError(error.VolumeGone, worker.execute(.{
        .kind = .volume_drop,
        .path = "/mnt/Backup",
        .volume = .{ .mount_id = 41, .revision = 1 },
        .drop_operation = .move,
    }));
}
