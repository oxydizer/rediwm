//! File operations and launches on the desktop worker thread.

const std = @import("std");
const c = @import("c_gfx");
const platform = @import("platform");
const applications = @import("../start_menu/applications.zig");
const associations = @import("../files/associations.zig");
const grid = @import("grid.zig");
const a = std.heap.c_allocator;
const watcher_mod = @import("watcher.zig");
const Worker = watcher_mod.Worker;
const OpenWithResult = watcher_mod.OpenWithResult;
const OpenWithLaunchResult = watcher_mod.OpenWithLaunchResult;
const Command = watcher_mod.Command;
const Launched = watcher_mod.Launched;
const signal = Worker.signal;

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

pub fn launchAssociated(self: *Worker, cmd: Command, mem: std.mem.Allocator) !void {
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

pub fn execute(self: *Worker, cmd: Command) !void {
    switch (cmd.kind) {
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
        .drop => try drop(self, cmd),
        .save => {
            try std.Io.Dir.cwd().createDirPath(self.io, std.fs.path.dirname(self.layout).?);
            const temp = try std.fmt.allocPrint(a, "{s}.tmp", .{self.layout});
            defer a.free(temp);
            try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = temp, .data = cmd.value });
            try std.Io.Dir.renameAbsolute(temp, self.layout, self.io);
        },
        .launch => try launchApp(self, cmd),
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
        .trash, .empty_trash, .copy => {
            if (@import("builtin").os.tag == .linux and cmd.kind == .empty_trash) {
                const home = self.environ.getPosix("HOME") orelse return error.NoHome;
                const data_home = self.environ.getPosix("XDG_DATA_HOME") orelse "";
                const files_dir = if (std.fs.path.isAbsolute(data_home))
                    try std.fmt.allocPrint(a, "{s}/Trash/files", .{data_home})
                else
                    try std.fmt.allocPrint(a, "{s}/.local/share/Trash/files", .{home});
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
}

fn launchIntent(self: *Worker, cmd: Command) !void {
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

fn launchApp(self: *Worker, cmd: Command) !void {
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
}

fn link(cmd: Command) !void {
    const from = try a.dupeSentinel(u8, cmd.path, 0);
    defer a.free(from);
    const to = try a.dupeSentinel(u8, cmd.value, 0);
    defer a.free(to);
    if (c.symlink(from, to) != 0) return error.LinkFailed;
}
