//! File operations and launches on the desktop worker thread.

const std = @import("std");
const c = @import("c_gfx");
const platform = @import("platform");
const applications = @import("../start_menu/applications.zig");
const handlers = @import("handlers.zig");
const grid = @import("grid.zig");
const a = std.heap.c_allocator;
const watcher_mod = @import("watcher.zig");
const Worker = watcher_mod.Worker;
const OpenWithResult = watcher_mod.OpenWithResult;
const OpenWithLaunchResult = watcher_mod.OpenWithLaunchResult;
const Command = watcher_mod.Command;
const Launched = watcher_mod.Launched;
const signal = Worker.signal;

const i18n = @import("i18n");
const config = @import("config.zig");
const trash = @import("../files/trash.zig");
const mounted_volumes = @import("mounted_volumes.zig");
const VolumeCapacityResult = watcher_mod.VolumeCapacityResult;

pub fn launchAssociated(self: *Worker, cmd: Command, mem: std.mem.Allocator, app: *const applications.AppEntry) !void {
    var launch: handlers.Started = .{};
    try handlers.open(self, mem, app, &.{cmd.path}, &launch);
    if (cmd.token != 0) {
        var result = Launched{ .token = cmd.token, .pid = launch.pid };
        result.setApp(launch.name);
        _ = c.pthread_mutex_lock(&self.mutex);
        self.launched = result;
        _ = c.pthread_mutex_unlock(&self.mutex);
        signal(self.wake_main);
    }
}

pub fn validateVolumeDrop(self: *Worker, target: mounted_volumes.Target, path: []const u8) !void {
    if (target.revision != self.volume_revision.load(.acquire) or !self.volume_storage.isCurrent(target, path))
        return error.VolumeGone;
    // Advisory rejection only. Files still validates and performs the transfer.
    if (@import("volume_capacity.zig").probe(path, target.mount_id)) |capacity| {
        if (capacity.read_only) return error.ReadOnlyVolume;
    } else |err| {
        if (err == error.MountChanged) return error.VolumeGone;
    }
}

pub fn execute(self: *Worker, cmd: Command) !void {
    switch (cmd.kind) {
        .volume_eject => {
            const target = cmd.volume orelse return error.MissingVolumeTarget;
            if (target.revision != self.volume_revision.load(.acquire)) return error.VolumeGone;
            const request = self.volume_storage.validateEject(target, cmd.path, cmd.value) catch |err| {
                self.publishVolumeNotice(switch (err) {
                    error.VolumeGone => i18n.tr("This volume is no longer available."),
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
        .volume_capacity => try volumeCapacity(self, cmd),
        .open_with_discover => try discover(self, cmd),
        .launch_intent => try launchIntent(self, cmd),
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
            // A successful empty scan also publishes a valid catalog.
            self.catalog_published = true;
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
            try launchApp(self, .{ .kind = .launch, .path = path });
        },
        .volume_drop => try volumeDrop(self, cmd),
        .drop => try drop(self, cmd),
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
        .launch, .shortcut_launch, .catalog_launch, .show_folder => try launchApp(self, cmd),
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
        .link => try link(cmd),
        .delete => try @import("../files/ops.zig").deleteItems(self.io, &.{cmd.path}),
        .trash, .empty_trash => {
            const home = self.environ.getPosix("HOME") orelse return error.NoHome;
            const files_dir = try trash.filesPath(a, self.environ, home);
            defer a.free(files_dir);
            if (cmd.kind == .trash) return @import("../files/trash_put.zig").put(a, files_dir, cmd.path);
            const deletion = @import("../files/io_deletion.zig");
            var control: deletion.Control = .{};
            try deletion.emptyHome(a, files_dir, &control);
        },
        .copy => {
            const args: []const []const u8 = &.{ "cp", "-R", "-n", "--", cmd.path, cmd.value };
            var child = try std.process.spawn(self.io, .{ .argv = args, .environ_map = &self.child_env });
            const result = try child.wait(self.io);
            if (result != .exited or result.exited != 0) return error.FileOperationFailed;
        },
    }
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

fn discover(self: *Worker, cmd: Command) !void {
    const selected = cmd.paths orelse return error.MissingOpenWithPaths;
    var result = OpenWithResult{ .token = cmd.token };
    result.apps = handlers.discover(self, selected.items) catch |err| {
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
}

fn launchIntent(self: *Worker, cmd: Command) !void {
    const intent = cmd.launch_intent orelse return error.MissingLaunchIntent;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var launch: handlers.Started = .{};
    var result = OpenWithLaunchResult{ .token = cmd.token };
    handlers.chosen(self, arena.allocator(), intent, &launch) catch |err| {
        result.default_failed = err == error.DefaultFailed;
        const message = @errorName(err);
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
}

fn drop(self: *Worker, cmd: Command) !void {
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
            try link(.{ .kind = .link, .path = path, .value = dest });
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
}

/// What Files is told to show: the selected items, or the folder itself.
fn appendShown(mem: std.mem.Allocator, args: *std.ArrayList([]const u8), cmd: Command) !void {
    if (cmd.value.len == 0) return args.append(mem, cmd.path);
    var items = std.mem.splitScalar(u8, cmd.value, 0);
    while (items.next()) |item| try args.append(mem, item);
}

fn launchApp(self: *Worker, cmd: Command) !void {
    if (cmd.prepare_trash) std.Io.Dir.cwd().createDirPath(self.io, cmd.path) catch {};
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const mem = arena.allocator();
    var bundled: ?[]const u8 = null;
    if (cmd.kind != .shortcut_launch and cmd.volume == null and !cmd.folder and cmd.value.len == 0) {
        const choices = try handlers.preferred(self, mem, cmd.path);
        const app = choices.first();
        if (@import("../editor/formats.zig").opensByDefault(cmd.path) and
            (!choices.explicit or std.mem.eql(u8, app.?.id, "rediwm-editor.desktop")))
        {
            bundled = "rediwm-editor";
        } else if (@import("../files/opening_policy.zig").isPdf(cmd.path) and
            (app == null or std.mem.eql(u8, app.?.id, "rediwm-pdf.desktop")))
        {
            bundled = "rediwm-pdf";
        } else return self.launchAssociated(cmd, mem, app orelse return error.NoDefaultApplication);
    }
    var sibling: [platform.exe.max_path]u8 = undefined;
    var args: std.ArrayList([]const u8) = .empty;
    const defaults = @import("../config_runtime/default_apps.zig");
    const preferences = defaults.load(mem, self.io, self.environ);
    const preferred: []const u8 = if (cmd.kind == .shortcut_launch) switch (cmd.shortcut_kind) {
        .terminal => preferences.terminal,
        .file_manager => preferences.file_manager,
        else => "",
    } else "";
    const entries = if (preferred.len > 0 or (cmd.folder and preferences.file_manager.len > 0) or (cmd.terminal and preferences.terminal.len > 0))
        (try applications.scanAll(mem, self.io, self.environ)).entries
    else
        &.{};
    var cwd: std.process.Child.Cwd = .inherit;
    var terminal_intent = cmd.terminal or (cmd.kind == .shortcut_launch and cmd.shortcut_kind == .terminal);
    const selected = if (cmd.kind == .catalog_launch)
        defaults.find(self.catalog, cmd.value) orelse return error.EntryNoLongerAvailable
    else if (preferred.len != 0)
        defaults.find(entries, preferred)
    else
        null;
    if (selected) |cached| {
        const uris: []const []const u8 = if (cmd.kind == .catalog_launch)
            if (cmd.paths) |owned| owned.items[0..owned.len] else &.{}
        else
            &.{};
        const launch = @import("../start_menu/launch.zig");
        const entry = try launch.revalidate(mem, self.io, self.environ, "", cached);
        terminal_intent = terminal_intent or entry.terminal or defaults.matches(entry, .terminal);
        if (entry.dbus_activatable and try @import("../start_menu/open_files.zig").activate(mem, self.environ, entry.id, uris)) {
            if (cmd.token != 0) {
                var launched = Launched{ .token = cmd.token, .pid = 0 };
                launched.setApp(std.fs.path.stem(entry.id));
                _ = c.pthread_mutex_lock(&self.mutex);
                self.launched = launched;
                _ = c.pthread_mutex_unlock(&self.mutex);
                signal(self.wake_main);
            }
            return;
        }
        if (entry.terminal) try args.appendSlice(mem, try defaults.terminalPrefix(mem, defaults.find(self.catalog, preferences.terminal), self.environ));
        const parsed = try launch.parseExecUris(mem, entry.exec, &entry, uris);
        if (parsed.len == 0) return error.EmptyCommand;
        try args.appendSlice(mem, parsed);
        if (entry.path) |path| {
            if (path.len > 0) cwd = .{ .path = path };
        }
    } else if (cmd.kind == .shortcut_launch) {
        const shortcuts = @import("shortcut_launch.zig");
        if (cmd.shortcut_kind == .terminal and defaults.terminalOverride(self.environ) != null) {
            try args.appendSlice(mem, try defaults.terminalArgv(mem, null, self.environ));
        } else if (cmd.shortcut_kind == .restore) {
            // Restore only siblings installed in this native prefix.
            for (@import("../session/autostart_policy.zig").restorations) |app| {
                if (!std.mem.eql(u8, app.program, cmd.value)) continue;
                const path = platform.exe.siblingOrName(&sibling, app.program);
                if (!std.fs.path.isAbsolute(path)) return;
                try args.appendSlice(mem, &.{ path, app.option });
                break;
            } else return;
        } else if (shortcuts.builtin(cmd.shortcut_kind)) |program| {
            const executable_path = platform.exe.siblingOrName(&sibling, program);
            try args.append(mem, executable_path);
            if (cmd.shortcut_kind == .files_path and cmd.path.len > 0) try args.append(mem, cmd.path);
            if (cmd.shortcut_kind == .settings and cmd.path.len > 0) try args.appendSlice(mem, &.{ "--page", cmd.path });
        } else {
            try args.appendSlice(mem, try shortcuts.commandArgs(mem, cmd.shortcut_kind, cmd.value, &self.child_env));
        }
    } else if (cmd.kind == .show_folder) {
        // The native Files app accepts absolute file paths and selects them
        // in their parent. Other configured managers get the folder.
        if (preferences.file_manager.len != 0 and !std.mem.eql(u8, preferences.file_manager, "rediwm-files.desktop")) {
            if (defaults.find(entries, preferences.file_manager)) |entry| return self.launchAssociated(cmd, mem, entry);
        }
        try args.append(mem, platform.exe.siblingOrName(&sibling, "rediwm-files"));
        try appendShown(mem, &args, cmd);
    } else if (cmd.volume != null) {
        try args.appendSlice(mem, &.{ platform.exe.siblingOrName(&sibling, "rediwm-files"), cmd.path });
    } else if (bundled) |program| {
        try args.appendSlice(mem, &.{ platform.exe.siblingOrName(&sibling, program), "--", cmd.path });
    } else if (cmd.value.len > 0) {
        if (cmd.terminal) try args.appendSlice(mem, try defaults.terminalPrefix(mem, defaults.find(entries, preferences.terminal), self.environ));
        const parsed = try @import("../start_menu/launch.zig").parseExec(mem, cmd.value, null);
        try args.appendSlice(mem, parsed);
        if (cmd.launch_file) try args.append(mem, cmd.path);
    } else if (if (cmd.folder) defaults.find(entries, preferences.file_manager) else null) |entry| {
        return self.launchAssociated(cmd, mem, entry);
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
    var child = try @import("launch_directory.zig").spawn(self.io, self.native_terminal_home, terminal_intent and args.items.len == 1, self.environ.getPosix("HOME"), .{ .argv = themed, .cwd = cwd, .environ_map = &self.child_env });
    if (cmd.fixture_launch and child.id == null) return error.SpawnFailed;
    var launched = Launched{ .token = cmd.token, .pid = child.id orelse 0 };
    launched.setApp(if (cmd.kind == .shortcut_launch)
        if (selected) |entry| std.fs.path.stem(entry.id) else std.fs.path.basename(args.items[0])
    else
        std.fs.path.stem(std.fs.path.basename(cmd.path)));
    // A launcher names its scope; an opened file names it after the program.
    var started = launched;
    if (cmd.kind != .shortcut_launch and !std.mem.endsWith(u8, cmd.path, ".desktop")) started.setApp(std.fs.path.basename(args.items[0]));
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
}

fn link(cmd: Command) !void {
    const from = try a.dupeSentinel(u8, cmd.path, 0);
    defer a.free(from);
    const to = try a.dupeSentinel(u8, cmd.value, 0);
    defer a.free(to);
    if (c.symlink(from, to) != 0) return error.LinkFailed;
}

fn volumeCapacity(self: *Worker, cmd: Command) !void {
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
}

fn volumeDrop(self: *Worker, cmd: Command) !void {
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
}

test "native shortcut launch worker owns command and tracks real child in session environment" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const mem = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(t.io, ".", mem);
    const home_var = try std.fmt.allocPrintSentinel(mem, "HOME={s}", .{home}, 0);
    var worker: Worker = .{
        .io = t.io,
        .environ = .{ .block = .{ .slice = &.{home_var.ptr} } },
        .child_env = .init(mem),
        .dir = home,
        .layout = home,
        .theme_cfg = .{ .theme_name = "", .generation = 1, .base_dirs = &.{} },
    };
    defer worker.child_env.deinit();
    try worker.child_env.put("REDIWM_TEST_VALUE", "two words");
    try t.expectEqual(@as(c_int, 0), c.pthread_mutex_init(&worker.mutex, null));
    defer _ = c.pthread_mutex_destroy(&worker.mutex);
    defer {
        for (worker.commands.items) |cmd| {
            a.free(cmd.path);
            a.free(cmd.value);
        }
        worker.commands.deinit(a);
    }
    var command = "/usr/bin/test \"$REDIWM_TEST_VALUE\" = 'two words'".*;
    try t.expect(worker.launchShortcut(.custom, &command, 71));
    @memset(&command, 'x');
    const queued = worker.commands.items[0];
    try t.expectEqualStrings("/usr/bin/test \"$REDIWM_TEST_VALUE\" = 'two words'", queued.value);
    try execute(&worker, queued);
    var children: [8]Launched = undefined;
    const started = worker.takeStarted(&children);
    try t.expectEqual(@as(usize, 1), started.len);
    const child = started[0];
    var status: c_int = 0;
    while (true) {
        const result = std.c.waitpid(child.pid, &status, 0);
        if (result == child.pid) break;
        if (std.posix.errno(result) == .INTR) continue;
        return error.WaitFailed;
    }
    try t.expect(std.posix.W.IFEXITED(@bitCast(status)));
    try t.expectEqual(@as(u32, 0), std.posix.W.EXITSTATUS(@bitCast(status)));
    try t.expectEqualStrings("test", child.app());
    const receipt = worker.takeLaunched().?;
    try t.expectEqual(@as(u64, 71), receipt.token);
    try t.expectEqual(child.pid, receipt.pid);
}

fn waitLaunchCwd(worker: *Worker, cmd: Command, dir: std.Io.Dir, expected: []const u8) !void {
    const t = std.testing;
    // Keep the actual worker launch/child tracking and completion path.
    // The fake terminal writes only to the disposable report.
    try worker.executeCommand(cmd);
    var children: [8]Launched = undefined;
    const started = worker.takeStarted(&children);
    try t.expectEqual(@as(usize, 1), started.len);
    var status: c_int = 0;
    while (true) {
        const result = std.c.waitpid(started[0].pid, &status, 0);
        if (result == started[0].pid) break;
        if (std.posix.errno(result) == .INTR) continue;
        return error.WaitFailed;
    }
    try t.expect(std.posix.W.IFEXITED(@bitCast(status)));
    try t.expectEqual(@as(u32, 0), std.posix.W.EXITSTATUS(@bitCast(status)));
    const actual = try dir.readFileAlloc(t.io, "cwd.txt", t.allocator, .limited(4096));
    defer t.allocator.free(actual);
    try t.expectEqualStrings(expected, std.mem.trimEnd(u8, actual, "\n"));
}

test "native worker defaults terminal launches to session HOME and preserves explicit paths" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const mem = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "home");
    try tmp.dir.createDirPath(t.io, "explicit");
    try tmp.dir.writeFile(t.io, .{
        .sub_path = "rediwm-terminal",
        .data = "#!/bin/sh\npwd -P > \"$TEST_CWD_REPORT\"\nprintf '%s' \"$1\" > \"$TEST_CWD_REPORT.argv\"\n",
        .flags = .{ .permissions = .fromMode(0o700) },
    });
    const program = try tmp.dir.realPathFileAlloc(t.io, "rediwm-terminal", mem);
    const home = try tmp.dir.realPathFileAlloc(t.io, "home", mem);
    const explicit = try tmp.dir.realPathFileAlloc(t.io, "explicit", mem);
    const inherited = try std.Io.Dir.cwd().realPathFileAlloc(t.io, ".", mem);
    const directory = try tmp.dir.realPathFileAlloc(t.io, ".", mem);
    const report = try std.fs.path.join(mem, &.{ directory, "cwd.txt" });
    const desktop = try std.fs.path.join(mem, &.{ directory, "rediwm-terminal.desktop" });
    const home_var = try std.fmt.allocPrintSentinel(mem, "HOME={s}", .{home}, 0);
    const terminal_var = try std.fmt.allocPrintSentinel(mem, "TERMINAL={s}", .{program}, 0);
    const entry: applications.AppEntry = .{
        .id = "rediwm-terminal.desktop",
        .desktop_file_path = desktop,
        .name = "Fixture Terminal",
        .exec = program,
    };
    var worker: Worker = .{
        .io = t.io,
        .environ = .{ .block = .{ .slice = &.{ home_var.ptr, terminal_var.ptr } } },
        .child_env = .init(mem),
        .dir = home,
        .layout = home,
        .theme_cfg = .{ .theme_name = "", .generation = 1, .base_dirs = &.{} },
        .native_terminal_home = true,
        .catalog = &.{entry},
    };
    defer worker.child_env.deinit();
    try worker.child_env.put("TEST_CWD_REPORT", report);
    try t.expectEqual(@as(c_int, 0), c.pthread_mutex_init(&worker.mutex, null));
    defer _ = c.pthread_mutex_destroy(&worker.mutex);
    try t.expect(!std.mem.eql(u8, inherited, home));

    // Default shortcut and the same direct argv route used by native IPC.
    try waitLaunchCwd(&worker, .{ .kind = .shortcut_launch, .shortcut_kind = .terminal, .path = "", .value = "default-terminal" }, tmp.dir, home);
    try waitLaunchCwd(&worker, .{ .kind = .shortcut_launch, .shortcut_kind = .argv, .path = program, .value = program }, tmp.dir, home);
    const with_directory = try std.mem.join(mem, "\x00", &.{ program, "--working-directory=relative" });
    try waitLaunchCwd(&worker, .{ .kind = .shortcut_launch, .shortcut_kind = .argv, .path = with_directory, .value = with_directory }, tmp.dir, inherited);

    // The actual revalidated Start/taskbar desktop entry keeps explicit Path.
    try tmp.dir.writeFile(t.io, .{ .sub_path = "rediwm-terminal.desktop", .data = try std.fmt.allocPrint(mem, "[Desktop Entry]\nType=Application\nName=Fixture Terminal\nExec={s}\nCategories=System;TerminalEmulator;\n", .{program}) });
    try waitLaunchCwd(&worker, .{ .kind = .catalog_launch, .path = desktop, .value = entry.id }, tmp.dir, home);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "rediwm-terminal.desktop", .data = try std.fmt.allocPrint(mem, "[Desktop Entry]\nType=Application\nName=Fixture Terminal\nExec={s}\nPath={s}\nCategories=System;TerminalEmulator;\n", .{ program, explicit }) });
    try waitLaunchCwd(&worker, .{ .kind = .catalog_launch, .path = desktop, .value = entry.id }, tmp.dir, explicit);

    // The private IPC adapter queues this exact worker path. Prove URI
    // ownership across request memory reuse and actual shared Exec expansion.
    try tmp.dir.writeFile(t.io, .{ .sub_path = "rediwm-terminal.desktop", .data = try std.fmt.allocPrint(mem, "[Desktop Entry]\nType=Application\nName=Fixture Terminal\nExec={s} %u\nPath={s}\nCategories=System;TerminalEmulator;\n", .{ program, explicit }) });
    var uri = "https://fixture.invalid/a%20b".*;
    try t.expectError(error.InvalidUri, worker.launchCatalog(&entry, &.{"invalid uri"}, 0));
    try t.expectEqual(@as(usize, 0), worker.commands.items.len);
    try worker.launchCatalog(&entry, &.{&uri}, 77);
    @memset(&uri, 'x');
    try t.expectEqual(@as(usize, 1), worker.commands.items.len);
    const queued = worker.commands.pop().?;
    defer a.free(queued.path);
    defer a.free(queued.value);
    var owned = queued.paths.?;
    defer owned.deinit();
    defer worker.commands.deinit(a);
    try waitLaunchCwd(&worker, queued, tmp.dir, explicit);
    const recorded = try tmp.dir.readFileAlloc(t.io, "cwd.txt.argv", mem, .limited(4096));
    try t.expectEqualStrings("https://fixture.invalid/a%20b", recorded);
    // Failure is a distinct terminal receipt; the successful one survives
    // a later failure instead of being overwritten by the busy cursor.
    var missing = entry;
    missing.id = "missing.desktop";
    try worker.launchCatalog(&missing, &.{}, 78);
    const rejected = worker.commands.pop().?;
    defer a.free(rejected.path);
    defer a.free(rejected.value);
    var rejected_uris = rejected.paths.?;
    defer rejected_uris.deinit();
    try t.expectError(error.EntryNoLongerAvailable, worker.executeCommand(rejected));
    try worker.launchCatalog(&entry, &.{}, 79);
    const cancelled = worker.commands.pop().?;
    defer a.free(cancelled.path);
    defer a.free(cancelled.value);
    var cancelled_uris = cancelled.paths.?;
    defer cancelled_uris.deinit();
    worker.cancelFixtureLaunch(79);
    try t.expectError(error.Cancelled, worker.executeCommand(cancelled));
    var receipt_buf: [8]watcher_mod.FixtureLaunch = undefined;
    const receipts = worker.takeFixtureLaunches(&receipt_buf);
    try t.expectEqual(@as(usize, 3), receipts.len);
    try t.expectEqualDeep(watcher_mod.FixtureLaunch{ .token = 77, .accepted = true }, receipts[0]);
    try t.expectEqualDeep(watcher_mod.FixtureLaunch{ .token = 78, .accepted = false }, receipts[1]);
    try t.expectEqualDeep(watcher_mod.FixtureLaunch{ .token = 79, .accepted = false }, receipts[2]);
    try t.expectEqual(@as(usize, 0), worker.fixture_launch_outstanding);

    // Arbitrary shell commands and Classic worker launches retain inherited cwd.
    try waitLaunchCwd(&worker, .{ .kind = .shortcut_launch, .shortcut_kind = .shell, .path = "", .value = "pwd -P > \"$TEST_CWD_REPORT\"" }, tmp.dir, inherited);
    worker.native_terminal_home = false;
    try waitLaunchCwd(&worker, .{ .kind = .shortcut_launch, .shortcut_kind = .argv, .path = program, .value = program }, tmp.dir, inherited);
}

test "native shortcut launch worker shows selected files, or the folder without a selection" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const mem = arena.allocator();
    var worker: Worker = undefined;
    worker.commands = .empty;
    worker.wake_worker = -1;
    try t.expectEqual(@as(c_int, 0), c.pthread_mutex_init(&worker.mutex, null));
    defer _ = c.pthread_mutex_destroy(&worker.mutex);
    defer {
        for (worker.commands.items) |cmd| {
            a.free(cmd.path);
            a.free(cmd.value);
        }
        worker.commands.deinit(a);
    }
    try t.expect(worker.showFolder("/srv/a b", &.{ "/srv/a b/one", "/srv/a b/two" }));
    try t.expect(worker.showFolder("/srv", &.{}));
    try t.expect(worker.revealCapture("/srv/shot.png"));
    try t.expect(!worker.revealCapture("/"));
    const found = worker.commands.items;
    try t.expectEqual(@as(usize, 3), found.len);
    const Expected = struct { folder: []const u8, args: []const []const u8 };
    for (found, [_]Expected{
        .{ .folder = "/srv/a b", .args = &.{ "/srv/a b/one", "/srv/a b/two" } },
        .{ .folder = "/srv", .args = &.{"/srv"} },
        .{ .folder = "/srv", .args = &.{"/srv/shot.png"} },
    }) |cmd, expected| {
        try t.expect(cmd.kind == .show_folder and cmd.folder);
        try t.expectEqualStrings(expected.folder, cmd.path);
        var args: std.ArrayList([]const u8) = .empty;
        try appendShown(mem, &args, cmd);
        try t.expectEqual(expected.args.len, args.items.len);
        for (expected.args, args.items) |want, got| try t.expectEqualStrings(want, got);
    }
}


// The native worker's readiness does not infer completion from entry count.
test "native catalog command publishes a successful isolated empty scan" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const mem = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", mem);
    const home = try std.fmt.allocPrintSentinel(mem, "HOME={s}", .{dir}, 0);
    const data = try std.fmt.allocPrintSentinel(mem, "XDG_DATA_HOME={s}", .{dir}, 0);
    const dirs = try std.fmt.allocPrintSentinel(mem, "XDG_DATA_DIRS={s}", .{dir}, 0);
    var worker: Worker = .{
        .io = t.io,
        .environ = .{ .block = .{ .slice = &.{ home.ptr, data.ptr, dirs.ptr } } },
        .child_env = .init(mem),
        .dir = dir,
        .layout = dir,
        .theme_cfg = .{ .theme_name = "", .generation = 1, .base_dirs = &.{} },
    };
    defer worker.child_env.deinit();
    defer worker.catalog_arena.deinit();
    try t.expect(!worker.catalog_published and worker.catalog.len == 0);
    try execute(&worker, .{ .kind = .catalog, .path = "" });
    try t.expect(worker.catalog_published and worker.catalog.len == 0);
}
