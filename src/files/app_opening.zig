//! Files opening: preview, editor, archives, extraction and activation.

const std = @import("std");
const i18n = @import("i18n");
const tr = i18n.tr;
const App = @import("app.zig").App;
const archive = @import("archive.zig");
const c = @import("c_gfx");
const platform = @import("platform");
const image_formats = @import("../images/formats.zig");
const theme = @import("../icon_theme.zig");
const chooser_mod = @import("chooser.zig");
const Editor = @import("editor.zig").Editor;
const mime_db = @import("../mime_db.zig");
const appimage = @import("appimage.zig");

fn canRunItem(item: @import("app_model.zig").ViewItem) bool {
    return !item.missing and !item.is_broken and !item.transfer_stub and !item.transfer_ghost and
        item.mode & c.S_IFMT == c.S_IFREG and item.mode & 0o111 != 0 and
        std.fs.path.isAbsolute(item.path);
}

pub fn selectedExecutable(self: *App) ?[]const u8 {
    if (self.chooser != null or self.history.archive_len != 0 or self.history.torrent or self.trashReadOnly()) return null;
    var selected: ?[]const u8 = null;
    for (self.items.items) |item| {
        if (!item.selected or item.transfer_ghost) continue;
        if (selected != null or !canRunItem(item)) return null;
        if (!appimage.candidate(item.name)) {
            const mime = mime_db.guess(item.name);
            if (!mime_db.isA(mime, "text/x-shellscript") and !mime_db.equals(mime, "application/x-fishscript")) return null;
        }
        selected = item.path;
    }
    return selected;
}

pub fn runSelected(self: *App) void {
    const path = self.selectedExecutable() orelse {
        self.setStatusNotice(tr("Could not run file"), true);
        return;
    };
    runExecutable(self, path);
}

fn runExecutable(self: *App, path: []const u8) void {
    const directory = std.fs.path.dirname(path) orelse "/";
    var helper_buf: [platform.exe.max_path]u8 = undefined;
    const argv: []const []const u8 = if (self.terminalScopes()) blk: {
        const helper = self.terminalHelper("rediwm-files-terminal", &helper_buf) catch {
            self.setStatusNotice(tr("Could not run file"), true);
            return;
        };
        break :blk &.{ helper, "1", directory, "--run", path };
    } else &.{path};
    var child = std.process.spawn(self.io, .{
        .argv = argv,
        .cwd = .{ .path = directory },
        .stdin = .ignore,
    }) catch |err| {
        std.log.warn("failed to run '{s}': {}", .{ path, err });
        self.setStatusNotice(tr("Could not run file"), true);
        return;
    };
    self.children.add(self.allocator, child.id.?) catch {
        child.kill(self.io);
        self.setStatusNotice(tr("Could not run file"), true);
    };
}

pub fn addApplication(self: *App) void {
    const path = self.selectedAppImage() orelse return;
    self.worker.addApplication(path) catch |err| {
        self.setStatusNotice(if (err == error.Busy) tr("An application is already being added") else tr("Could not add the application"), true);
        return;
    };
    self.setStatusNotice(tr("Adding to applications…"), false);
}

pub fn previewSelected(self: *App) void {
    if (self.chooser != null) return;
    const formats = @import("../images/formats.zig");
    const selected = self.focused_index orelse return;
    if (selected >= self.items.items.len) return;
    const item = self.items.items[selected];
    if (!item.selected or item.missing or item.is_broken) return;
    if (@import("app_torrent_browse.zig").active(self)) return;
    if (self.history.archive_len > 0) {
        if (item.is_dir) self.navigate(item.path) else self.openArchiveMember(item.path, true);
        return;
    }
    if (!item.is_dir and archive.candidate(item.name)) {
        self.browseArchive(item.path);
        return;
    }
    if (item.is_dir) return;
    if (isPdf(item.path)) {
        _ = self.openFile(item.path);
        return;
    }
    if (!formats.candidate(item.path)) {
        if (!@import("../editor/formats.zig").candidate(item.path)) return;
        if (self.editor_path == null) self.editor_path = self.allocator.dupeSentinel(u8, item.path, 0) catch null;
        return;
    }
    if (self.preview_return_fd != null) return;
    self.launchPreview(selected) catch |err| {
        std.log.warn("could not launch image preview: {}", .{err});
        self.setStatusNotice(tr("Could not open image viewer"), true);
    };
}

/// Opens `path` in the editor beside the old version in `file` (a private
/// file the editor removes once read). False when an editor launch is
/// already waiting; the caller keeps the file then.
pub fn openInEditorComparing(self: *App, path: []const u8, file: []const u8, label: []const u8) bool {
    if (self.editor_path != null) return false;
    const owned_path = self.allocator.dupeSentinel(u8, path, 0) catch return false;
    const owned_file = self.allocator.dupeSentinel(u8, file, 0) catch {
        self.allocator.free(owned_path);
        return false;
    };
    const owned_label = self.allocator.dupeSentinel(u8, label, 0) catch {
        self.allocator.free(owned_path);
        self.allocator.free(owned_file);
        return false;
    };
    self.editor_path = owned_path;
    self.editor_compare = .{ .file = owned_file, .label = owned_label };
    return true;
}

pub fn launchEditor(self: *App, token: []const u8) void {
    const path = self.editor_path orelse return;
    self.editor_path = null;
    defer self.allocator.free(path);
    const compare = self.editor_compare;
    self.editor_compare = null;
    defer if (compare) |cmp| {
        self.allocator.free(cmp.file);
        self.allocator.free(cmp.label);
    };
    var exe: [platform.exe.max_path]u8 = undefined;
    const program = platform.exe.siblingOrName(&exe, "rediwm-editor");
    const plain = [_][]const u8{ program, "--activation-token", token, "--", path };
    const comparing = if (compare) |cmp| [_][]const u8{ program, "--activation-token", token, "--compare", cmp.file, "--compare-label", cmp.label, "--", path } else undefined;
    var child = std.process.spawn(self.io, .{
        .argv = if (compare != null) &comparing else &plain,
    }) catch {
        if (compare) |cmp| _ = c.unlink(cmp.file);
        self.setStatusNotice(tr("Could not open Text Editor"), true);
        return;
    };
    self.worker.recordOpened(path);
    self.children.add(self.allocator, child.id.?) catch child.kill(self.io);
}

pub fn launchPreview(self: *App, selected: usize) !void {
    // A seekable anonymous file avoids argv limits and blocking the UI on
    // a pipe. stdin carries NUL-separated absolute paths, including newlines.
    const fd = c.memfd_create("rediwm-image-list", c.MFD_CLOEXEC);
    if (fd < 0) return error.CreateListFailed;
    defer _ = c.close(fd);
    var index: usize = 0;
    var current: usize = 0;
    var size: usize = 0;
    for (self.items.items, 0..) |item, i| {
        if (item.is_dir or !@import("../images/formats.zig").candidate(item.path)) continue;
        if (i == selected) index = current;
        current += 1;
        size += item.path.len + 1;
        if (size > 16 * 1024 * 1024) return error.ListTooLarge;
        try platform.fs.writeAll(fd, item.path);
        try platform.fs.writeAll(fd, "\x00");
    }
    if (c.lseek(fd, 0, c.SEEK_SET) < 0) return error.SeekFailed;
    try self.launchImageList(fd, index);
    self.worker.recordOpened(self.items.items[selected].path);
}

pub fn launchImageList(self: *App, fd: c_int, index: usize) !void {
    var index_buf: [32]u8 = undefined;
    const index_arg = try std.fmt.bufPrint(&index_buf, "{d}", .{index});
    var sibling_buf: [platform.exe.max_path]u8 = undefined;
    const executable = platform.exe.siblingOrName(&sibling_buf, "rediwm-images");
    var child = try std.process.spawn(self.io, .{
        .argv = &.{ executable, "--list-stdin", index_arg },
        .stdin = .{ .file = .{ .handle = fd, .flags = .{ .nonblocking = false } } },
        .stdout = .pipe,
    });
    self.preview_return_fd = child.stdout.?.handle;
    child.stdout = null; // the client event loop now owns this fd
    self.children.add(self.allocator, child.id.?) catch |err| {
        _ = c.close(self.preview_return_fd.?);
        self.preview_return_fd = null;
        child.kill(self.io);
        return err;
    };
}

pub fn isPdf(path: []const u8) bool {
    return @import("opening_policy.zig").isPdf(path);
}

fn adoptAssociatedChild(context: ?*anyopaque, pid: std.posix.pid_t, _: []const u8) !void {
    const self: *App = @ptrCast(@alignCast(context.?));
    try self.children.add(self.allocator, pid);
}

pub fn associationHost(self: *App) @import("../start_menu/open_files.zig").Host {
    return .{
        .io = self.io,
        .environ = self.environ,
        .context = self,
        .adopt = adoptAssociatedChild,
        .terminal_prefix = @import("../config_runtime/default_apps.zig").resolveTerminalPrefix,
        .ignore_stdin = true,
    };
}

pub fn openFile(self: *App, path: []const u8) bool {
    if (self.chooser != null) return false;
    if (@import("app_torrents.zig").enabled and std.ascii.endsWithIgnoreCase(path, ".torrent")) {
        self.torrentSource(path);
        return true;
    }
    if (std.ascii.endsWithIgnoreCase(path, ".rediwm-theme")) {
        self.worker.installTheme(path);
        self.setStatusNotice(tr("Installing theme…"), false);
        return true;
    }
    if (self.playsBuiltin(path)) {
        if (self.playAudio(path)) {
            self.worker.recordOpened(path);
            return true;
        }
        self.setStatusNotice(tr("Could not play the file"), true);
        return false;
    }
    // Text opens in the bundled editor, as audio plays in the bundled
    // player, unless the user chose another app for its type themselves.
    if (@import("opening_policy.zig").prefersEditor(path)) {
        if (self.editor_path != null) return false;
        self.editor_path = self.allocator.dupeSentinel(u8, path, 0) catch return false;
        return true;
    }
    const pdf = @import("opening_policy.zig").prefersPdf(path);
    if (!pdf) {
        var why: @import("associations.zig").Why = .{};
        @import("associations.zig").launchDefault(associationHost(self), path, &why) catch |err| {
            if (err == error.NoDefaultApplication) {
                _ = self.openWithPaths(&.{path}, false);
                return true;
            }
            std.log.warn("failed to open '{s}': {s}", .{ path, if (why.len > 0) why.text() else @errorName(err) });
            var buf: [320]u8 = undefined;
            const notice = if (why.len > 0)
                i18n.fmt(&buf, tr("Could not open file: {reason}"), .{ .reason = why.text() }) catch tr("Could not open file")
            else
                tr("Could not open file");
            self.setStatusNotice(notice, true);
            return false;
        };
        self.worker.recordOpened(path);
        return true;
    }
    var sibling_buf: [platform.exe.max_path]u8 = undefined;
    const executable = platform.exe.siblingOrName(&sibling_buf, "rediwm-pdf");
    var child = std.process.spawn(self.io, .{
        .argv = &.{ executable, "--", path },
    }) catch |err| {
        std.log.warn("failed to open '{s}': {}", .{ path, err });
        self.setStatusNotice(tr("Could not open file"), true);
        return false;
    };

    self.children.add(self.allocator, child.id.?) catch {
        child.kill(self.io);
        self.setStatusNotice(tr("Could not open file"), true);
        return false;
    };
    self.worker.recordOpened(path);
    return true;
}

pub fn browseArchive(self: *App, path: []const u8) void {
    self.rememberView();
    self.history.navigateLocation(path, path.len) catch return;
    self.worker.recordOpened(path);
    self.applyHistoryNav(self.history.current);
}

pub fn startExtraction(self: *App, path: []const u8, destination: []const u8) void {
    _ = @import("app_archives.zig").startExtraction(self, path, destination, &.{});
}

pub fn openArchiveMember(self: *App, path: []const u8, preview: bool) void {
    @import("app_archives.zig").openMember(self, path, preview);
}

pub fn openExtracted(self: *App, path: []const u8, preview: bool) bool {
    if (preview and image_formats.candidate(path)) {
        self.previewExtracted(path) catch {
            self.setStatusNotice(tr("Could not open image viewer"), true);
            return false;
        };
        return true;
    } else if (preview and @import("../editor/formats.zig").candidate(path)) {
        if (self.editor_path != null) return false;
        self.editor_path = self.allocator.dupeSentinel(u8, path, 0) catch return false;
        return true;
    } else if (!preview or isPdf(path)) {
        return self.openFile(path);
    }
    return false;
}

pub fn previewExtracted(self: *App, path: []const u8) !void {
    if (self.preview_return_fd != null) return;
    const fd = c.memfd_create("rediwm-archive-preview", c.MFD_CLOEXEC);
    if (fd < 0) return error.CreateListFailed;
    defer _ = c.close(fd);
    try platform.fs.writeAll(fd, path);
    try platform.fs.writeAll(fd, "\x00");
    if (c.lseek(fd, 0, c.SEEK_SET) < 0) return error.SeekFailed;
    try self.launchImageList(fd, 0);
}

pub fn closeExtractPicker(self: *App) void {
    if (self.extract_picker_fd) |fd| _ = c.close(fd);
    if (self.extract_picker_source) |path| self.allocator.free(path);
    for (self.extract_picker_members.items) |path| self.allocator.free(path);
    self.extract_picker_members.clearRetainingCapacity();
    self.extract_picker_fd = null;
    self.extract_picker_source = null;
    self.extract_picker_bytes.clearRetainingCapacity();
}

pub fn chooseExtractionFolder(self: *App) void {
    if (self.extract_picker_fd != null) return;
    const archive_members = self.history.archive_len > 0;
    const path = if (archive_members) blk: {
        if (!self.hasSelectedArchiveMembers()) return;
        break :blk self.history.current[0..self.history.archive_len];
    } else self.selectedArchive() orelse return;

    var members: std.ArrayList([]const u8) = .empty;
    var members_transferred = false;
    defer if (!members_transferred) {
        for (members.items) |member| self.allocator.free(member);
        members.deinit(self.allocator);
    };

    if (archive_members) {
        for (self.items.items) |item| {
            if (!item.selected or item.transfer_ghost) continue;
            const member = self.allocator.dupe(
                u8,
                item.path[self.history.archive_len + 1 ..],
            ) catch {
                self.setStatusNotice(tr("Could not prepare archive members"), true);
                return;
            };
            members.append(self.allocator, member) catch {
                self.allocator.free(member);
                self.setStatusNotice(tr("Could not prepare archive members"), true);
                return;
            };
        }
    }

    const source = self.allocator.dupe(u8, path) catch return;
    var exe: [platform.exe.max_path]u8 = undefined;
    const executable: []const u8 = platform.exe.path(&exe) orelse "rediwm-files";
    var child = std.process.spawn(self.io, .{
        .argv = &.{ executable, "--folder", std.fs.path.dirname(path) orelse "/" },
        .stdout = .pipe,
    }) catch {
        self.allocator.free(source);
        self.setStatusNotice(tr("Could not open folder picker"), true);
        return;
    };
    const fd = child.stdout.?.handle;
    child.stdout = null;
    const flags = c.fcntl(fd, c.F_GETFL);
    if (flags < 0 or c.fcntl(fd, c.F_SETFL, flags | c.O_NONBLOCK) < 0) {
        _ = c.close(fd);
        child.kill(self.io);
        self.allocator.free(source);
        self.setStatusNotice(tr("Could not open folder picker"), true);
        return;
    }
    self.children.add(self.allocator, child.id.?) catch {
        _ = c.close(fd);
        child.kill(self.io);
        self.allocator.free(source);
        return;
    };
    self.extract_picker_source = source;
    self.extract_picker_members.deinit(self.allocator);
    self.extract_picker_members = members;
    members_transferred = true;
    self.extract_picker_fd = fd;
}

pub fn extractionFolderReady(self: *App) void {
    const fd = self.extract_picker_fd orelse return;
    var buffer: [4096]u8 = undefined;
    while (true) {
        const got = c.read(fd, &buffer, buffer.len);
        if (got < 0) switch (std.posix.errno(got)) {
            .INTR => continue,
            .AGAIN => return,
            else => {
                self.closeExtractPicker();
                self.setStatusNotice(tr("Could not read folder picker result"), true);
                return;
            },
        };
        if (got == 0) break;
        if (self.extract_picker_bytes.items.len + @as(usize, @intCast(got)) > 65536) {
            self.closeExtractPicker();
            self.setStatusNotice(tr("Invalid folder picker result"), true);
            return;
        }
        self.extract_picker_bytes.appendSlice(self.allocator, buffer[0..@intCast(got)]) catch {
            self.closeExtractPicker();
            return;
        };
    }
    defer self.closeExtractPicker();
    if (self.extract_picker_bytes.items.len == 0) return;
    const parsed = std.json.parseFromSlice(chooser_mod.Result, self.allocator, self.extract_picker_bytes.items, .{}) catch {
        self.setStatusNotice(tr("Invalid folder picker result"), true);
        return;
    };
    defer parsed.deinit();
    if (parsed.value.paths.len == 1 and std.fs.path.isAbsolute(parsed.value.paths[0])) {
        _ = @import("app_archives.zig").startExtraction(self, self.extract_picker_source.?, parsed.value.paths[0], self.extract_picker_members.items);
    }
}

pub fn canRunAppImage(self: *const App, item: @import("app_model.zig").ViewItem) bool {
    return appimage.candidate(item.name) and canRunItem(item) and self.chooser == null and
        self.history.archive_len == 0 and !self.history.torrent and !self.inTrash();
}

pub fn activateDoubleClick(self: *App, idx: usize) void {
    if (idx >= self.items.items.len) return;
    const item = self.items.items[idx];
    if (self.canRunAppImage(item)) {
        runExecutable(self, item.path);
        return;
    }
    self.activateItem(idx);
}

pub fn activateItem(self: *App, idx: usize) void {
    if (idx >= self.items.items.len) return;
    const item = self.items.items[idx];
    if (@import("app_torrent_browse.zig").activate(self, idx)) return;
    // A torrent is a folder that has not materialized yet: it opens as one.
    if (@import("app_torrents.zig").enabled and self.chooser == null and self.history.archive_len == 0) {
        if (item.transfer_stub) {
            if (self.torrentForItem(idx)) |transfer| if (self.browseTransfer(transfer.id)) return;
        } else if (!item.is_dir and !item.missing and std.ascii.endsWithIgnoreCase(item.name, ".torrent")) {
            self.browseTorrent(item.path);
            return;
        }
    }
    if (item.is_broken or
        (item.missing and !(item.is_dir and item.transfer_ghost)))
    {
        return;
    }
    if (item.is_dir) {
        self.navigate(item.path);
    } else if (self.chooser != null) {
        if (!@import("app_chooser_multiple.zig").enabled(self)) self.setChooserName(item.name);
        for (self.items.items, 0..) |*entry, i| entry.selected = i == idx or (self.chooser.?.multiple and entry.selected);
        if (!@import("app_chooser_multiple.zig").rowsChanged(self)) return;
        self.acceptChooser(.accept);
    } else if (self.history.archive_len > 0) {
        self.openArchiveMember(item.path, false);
    } else if (archive.candidate(item.name)) {
        self.browseArchive(item.path);
    } else {
        _ = self.openFile(item.path);
    }
}

pub fn activateSelected(self: *App) void {
    if (self.focused_index) |idx| {
        self.activateItem(idx);
        return;
    }
    for (self.items.items, 0..) |entry, idx| {
        if (entry.selected and !entry.missing) {
            self.activateItem(idx);
            return;
        }
    }
}

/// Only materialized local files are candidates. RediDrop rechecks the
/// opened descriptors before sharing. Files never follows a link to send it.
pub fn canShare(self: *App) bool {
    if (self.chooser != null or self.history.archive_len != 0 or self.history.torrent or
        self.trashReadOnly() or self.transfer_browse_root != null) return false;
    var any = false;
    for (self.items.items) |item| {
        if (!item.selected) continue;
        if (item.is_dir or item.is_symlink or item.is_broken or item.missing or item.transfer_ghost or
            item.transfer_stub or item.mode & c.S_IFMT != c.S_IFREG or !std.fs.path.isAbsolute(item.path)) return false;
        any = true;
    }
    return any;
}

pub fn sendToDevice(self: *App) !void {
    if (!canShare(self)) return error.InvalidSelection;
    var program_buf: [platform.exe.max_path]u8 = undefined;
    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(self.allocator);
    try args.appendSlice(self.allocator, &.{ platform.exe.siblingOrName(&program_buf, "rediwm-drop"), "--" });
    for (self.items.items) |item| {
        if (item.selected) try args.append(self.allocator, item.path);
    }
    try @import("terminal/external.zig").spawn(self.allocator, self.io, &self.children, self.terminalScopes(), self.home_dir, args.items);
}
