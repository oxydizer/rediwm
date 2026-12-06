//! Requests this window sends to the I/O service and what it does with the
//! replies (stage S3a, audit U7 to U12). The window never waits: it sends,
//! keeps a `Pending` entry under the request's tag, and finishes the action
//! when the reply arrives on a later turn of the event loop.
const std = @import("std");
const builtin = @import("builtin");
const i18n = @import("i18n");
const tr = i18n.tr;
const app_mod = @import("app.zig");
const App = app_mod.App;
const io_service = @import("io_service.zig");
const io_requests = @import("io_requests.zig");
const icons = @import("../icon_cache.zig");
const properties = @import("properties.zig");
const tc = @import("c_terminal");
const app_trash = @import("app_trash.zig");
const ops = @import("ops.zig");
const app_transfers = @import("app_transfers.zig");
const app_dialogs = @import("app_dialogs.zig");
const search = @import("app_search.zig");

const PropertiesRequest = struct {
    preview: ?icons.Entry,
    permissions_allowed: bool = true,
    search: ?struct {
        targets: @import("app_model.zig").SearchDialogTargets,
        paths: [][]u8,
        navigation: u32,
    } = null,
};

/// What to do with a reply. Owned strings are freed when it is.
pub const Pending = union(enum) {
    restore: struct { all: bool },
    create_folder,
    create_file,
    rename,
    /// Owned copy of the item's icon, independent of the borrowed cache
    /// raster. The pending request frees this copy when retired.
    properties: PropertiesRequest,
    change_permissions: struct { revision: usize },
    toggle_permission: struct { path: []u8 },
    /// Opening the Trash place created its folder first.
    open_trash: struct { path: []u8, navigation: u32 },
    /// "Open in New Window" on a place: only a folder opens.
    place_window: struct { path: []u8 },
    /// A sidebar place opened in a background tab: only a folder opens.
    folder_tab: struct { path: []u8 },
    /// A pin clicked: browsed, or opened as a file.
    open_pin: struct { path: []u8 },
    /// True for a bookmark edit, false for a refresh.
    bookmarks: bool,
    terminal_directory: struct { navigation: u32 },
    /// A drop onto the listing: `[destination, sources..., parents...]` were
    /// canonicalised.
    drop: struct { paths: [][]u8, move: bool, search_destination: ?search.TargetStamp = null },
    chooser: struct { named: ?[]u8 },
    /// A transfer's conflict, to show in the dialog.
    conflict,
    /// A free name for a conflict renamed, in `dir`.
    conflict_rename: struct { conflict_id: u64, dir: []u8 },
    /// The staging an archive job (`app_archives.zig`, by tag) handed over.
    archive_handoff: struct { tag: u64 },
    /// A Git operation (`app_git.zig`).
    git: @import("app_git.zig").Pending,

    fn deinit(self: *Pending, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .toggle_permission => |args| allocator.free(args.path),
            .open_trash => |args| allocator.free(args.path),
            .place_window => |args| allocator.free(args.path),
            .folder_tab => |args| allocator.free(args.path),
            .open_pin => |args| allocator.free(args.path),
            .drop => |args| freeAll(allocator, args.paths),
            .chooser => |args| if (args.named) |path| allocator.free(path),
            .conflict_rename => |args| allocator.free(args.dir),
            .properties => |args| {
                if (args.preview) |image| allocator.free(image.pixels);
                if (args.search) |captured| {
                    freeAll(allocator, captured.paths);
                    allocator.free(captured.targets.incarnations);
                }
            },
            .git => |*args| args.deinit(allocator),
            else => {},
        }
    }
};

fn freeAll(allocator: std.mem.Allocator, paths: [][]u8) void {
    for (paths) |path| allocator.free(path);
    allocator.free(paths);
}

pub fn dupeAll(allocator: std.mem.Allocator, paths: []const []const u8) ![][]u8 {
    const out = try allocator.alloc([]u8, paths.len);
    var done: usize = 0;
    errdefer {
        for (out[0..done]) |path| allocator.free(path);
        allocator.free(out);
    }
    for (paths) |path| {
        out[done] = try allocator.dupe(u8, path);
        done += 1;
    }
    return out;
}

pub const Entry = struct { tag: u64, pending: Pending };

/// Sends `request`; `pending` (whose strings it now owns) is kept until the
/// reply. False when it could not be sent; `pending` is freed then.
pub fn send(self: *App, request: io_requests.Request, pending_value: Pending) bool {
    var pending = pending_value;
    const link = &self.service;
    const handle = link.handle orelse {
        // Unit tests run an App without a service: the request runs inline,
        // through the same completion as a reply. Never in production, where
        // every window has its handle before it handles input.
        if (builtin.is_test) {
            defer pending.deinit(self.allocator);
            const reply = io_requests.execute(self.allocator, self.io, 0, &request) orelse return false;
            defer reply.destroy();
            finish(self, &pending, reply);
            return true;
        }
        pending.deinit(self.allocator);
        return false;
    };
    if (link.request_count == link.requests.len) {
        pending.deinit(self.allocator);
        self.setStatusNotice(tr("Busy, try again"), true);
        return false;
    }
    var command: io_service.Command = .{
        .kind = .request,
        .submit_tag = link.next_tag,
        .payload = io_service.OwnedPayload.createRequest(self.allocator, request) catch {
            pending.deinit(self.allocator);
            return false;
        },
    };
    defer command.deinitPayload();
    link.outbox.send(handle, &command) catch |err| {
        std.log.warn("Files request not sent: {s}", .{@errorName(err)});
        pending.deinit(self.allocator);
        self.setStatusNotice(tr("Busy, try again"), true);
        return false;
    };
    link.requests[link.request_count] = .{ .tag = link.next_tag, .pending = pending };
    link.request_count += 1;
    link.next_tag += 1;
    return true;
}

/// Whether a request of this kind is waiting for its reply.
pub fn waiting(self: *const App, kind: std.meta.Tag(Pending)) bool {
    const link = &self.service;
    for (link.requests[0..link.request_count]) |entry| if (entry.pending == kind) return true;
    return false;
}

/// Takes every reply that has arrived. Bounded by the reply slots.
pub fn takeReplies(self: *App) void {
    const link = &self.service;
    const handle = link.handle orelse return;
    while (link.request_count > 0) {
        const reply = (handle.takeReply() catch |err| switch (err) {
            // Retried on the next turn (`serviceTimeout`).
            error.ServiceBusy => {
                link.dirty = true;
                return;
            },
            else => return,
        }) orelse return;
        defer reply.destroy();
        var pending = link.takeRequest(reply.tag) orelse continue;
        defer pending.deinit(self.allocator);
        finish(self, &pending, reply);
    }
}

pub fn deinitPending(self: *App) void {
    const link = &self.service;
    for (link.requests[0..link.request_count]) |*entry| entry.pending.deinit(self.allocator);
    link.request_count = 0;
}

fn finish(self: *App, pending: *Pending, reply: *io_service.Reply) void {
    switch (pending.*) {
        .restore => |args| {
            const summary = reply.data.restore;
            if (args.all and summary.restored + summary.no_metadata + summary.failed == 0)
                return self.setStatusNotice(tr("Trash is empty"), false);
            app_trash.reportRestore(self, summary);
            self.refresh();
        },
        .create_folder, .create_file, .rename => finishMutation(self, pending.*, reply.data.done),
        .properties => |*args| finishProperties(self, args, &reply.data.properties),
        .change_permissions => |args| finishPermissions(self, args.revision, reply.data.permissions),
        .toggle_permission => |args| finishToggle(self, args.path, reply.data.mode),
        .open_trash => |args| {
            if (reply.data.done != null) return self.setStatusNotice(tr("Could not open Trash"), true);
            if (self.navigation_count == args.navigation) self.navigate(args.path);
        },
        .place_window => |args| {
            // The Trash place made its folder; any other place was looked at.
            const folder = switch (reply.data) {
                .done => |err| err == null,
                .kinds => |kinds| kinds.len == 1 and kinds[0] == .dir,
                else => false,
            };
            if (!folder) return self.setStatusNotice(tr("Could not open folder"), true);
            self.openPlaceWindowNow(args.path);
        },
        .folder_tab => |args| {
            const kinds = reply.data.kinds;
            if (kinds.len == 1 and kinds[0] == .dir) self.openTab(args.path, false);
        },
        .open_pin => |args| {
            const kinds = reply.data.kinds;
            if (kinds.len != 1) return;
            _ = self.setPinKind(args.path, kinds[0]);
            self.openPinNow(args.path, kinds[0]);
        },
        .bookmarks => |edited| self.applyBookmarks(reply.data.bookmarks, edited),
        .terminal_directory => |args| finishTerminal(self, args.navigation, reply.data.canonical),
        .drop => |args| finishDrop(self, args.paths, args.move, args.search_destination, reply.data.canonical),
        .chooser => |args| self.finishChooser(args.named, &reply.data.chooser),
        .conflict => app_transfers.showConflict(self, reply.data.conflict),
        .conflict_rename => |args| {
            const name = reply.data.unique_name catch return self.setStatusNotice(tr("Could not resolve file conflict"), true);
            const path = std.fs.path.join(self.allocator, &.{ args.dir, name }) catch return;
            defer self.allocator.free(path);
            app_transfers.sendResolution(self, args.conflict_id, .rename, path);
        },
        .archive_handoff => |args| {
            // The lease takes the staging string; the reply must not free it.
            const handoff = reply.data.handoff;
            reply.data.handoff = null;
            @import("app_archives.zig").finishHandoff(self, args.tag, handoff);
        },
        .git => |*args| @import("app_git.zig").finish(self, args, reply.data.git),
    }
}

fn finishMutation(self: *App, kind: std.meta.Tag(Pending), result: ?anyerror) void {
    const err = result orelse {
        self.setStatusNotice(switch (kind) {
            .create_folder => tr("Folder created"),
            .create_file => tr("File created"),
            else => tr("Renamed successfully"),
        }, false);
        self.refresh();
        return;
    };
    self.setStatusNotice(switch (err) {
        error.PathAlreadyExists => switch (kind) {
            .create_folder => tr("Folder already exists"),
            .create_file => tr("File already exists"),
            else => tr("Target name already exists"),
        },
        error.AccessDenied => tr("Permission denied"),
        error.EmptyName => tr("Name cannot be empty"),
        error.InvalidCharacter => tr("Invalid characters in name"),
        error.ReservedName => if (kind == .create_folder) tr("Reserved folder name") else tr("Reserved file name"),
        else => switch (kind) {
            .create_folder => tr("Failed to create folder"),
            .create_file => tr("Failed to create file"),
            else => tr("Failed to rename"),
        },
    }, true);
}

fn finishProperties(self: *App, args: *PropertiesRequest, result: *anyerror!properties.State) void {
    if (args.search) |captured| {
        if (captured.navigation != self.navigation_count) return;
    }
    const state = if (result.*) |*state| state else |_| return self.setStatusNotice(tr("Could not read file properties"), true);
    const targets = if (args.search) |captured| blk: {
        if (!app_dialogs.propertiesTargetsCurrent(self, state, captured.targets, captured.paths))
            return search.interactionChanged(self);
        freeAll(self.allocator, captured.paths);
        args.search = null;
        break :blk captured.targets;
    } else null;
    // The dialog takes the state; the reply must not free it.
    var taken = state.*;
    result.* = error.Taken;
    taken.permissions_allowed = taken.selection.len == 0 or args.permissions_allowed;
    // The dialog frees its preview when it closes, so it gets its own copy:
    // the pending request keeps (and frees) the one it was sent with.
    taken.preview = if (args.preview) |image|
        if (taken.allocator.dupe(u32, image.pixels)) |pixels| .{ .pixels = pixels, .size = image.size } else |_| null
    else
        null;
    self.closeDialog();
    self.dialog = .{ .kind = .properties, .title = tr("Properties"), .properties = taken, .search_targets = targets };
    self.startPropertiesSizes();
    self.invalidate();
}

test "search Properties rejects a reply reduced to one surviving path" {
    var app = try @import("app_tests.zig").testApp();
    defer app.deinit();
    const incarnation = @import("app_model.zig").SearchIncarnation{
        .device = 1,
        .inode = 2,
        .birthtime_valid = false,
        .seconds = 0,
        .nanoseconds = 0,
    };
    var incarnations = [_]@TypeOf(incarnation){ incarnation, incarnation };
    var first = "/tmp/search-result".*;
    var second = "/tmp/retired-result".*;
    var paths = [_][]u8{ &first, &second };
    var args: PropertiesRequest = .{
        .preview = null,
        .search = .{
            .targets = .{ .session = 1, .generation = 1, .incarnations = &incarnations },
            .paths = &paths,
            .navigation = app.navigation_count,
        },
    };
    var result: anyerror!properties.State = .{ .allocator = app.allocator, .path = "/tmp/search-result" };
    finishProperties(&app, &args, &result);
    try std.testing.expect(app.dialog == null);
    try std.testing.expect(args.search != null);
    try std.testing.expectEqualStrings("/tmp/search-result", (try result).path);
    try std.testing.expect(app.status_is_error);
}

fn finishPermissions(self: *App, revision: usize, result: anyerror![]properties.PermissionResult) void {
    const props: ?*properties.State = if (self.edit_revision == revision and self.dialog != null and self.dialog.?.kind == .properties)
        &self.dialog.?.properties.?
    else
        null;
    if (props) |state| state.permission_pending = false;
    const results = result catch {
        const message = tr("Could not change permissions");
        if (props) |state| state.message = message else self.setStatusNotice(message, true);
        self.invalidate();
        return;
    };
    var failed: usize = 0;
    var changed = false;
    for (results) |item| {
        failed += @intFromBool(item.failure != null);
        changed = changed or item.changed;
    }
    if (props) |state| {
        if (state.selection.len == 0) {
            const item = results[0];
            if (item.mode) |mode| state.stat.st_mode = mode;
            state.message = if (item.failure) |err| permissionError(err) else tr("Permissions updated");
        } else {
            for (state.selection, results) |*selected, item| selected.mode = item.mode;
            state.permission_failures = failed;
        }
    } else if (failed != 0) {
        var buf: [160]u8 = undefined;
        const message = if (results.len == 1)
            permissionError(results[0].failure.?)
        else
            i18n.fmt(&buf, tr("Could not change permissions for {failed} of {total} items"), .{ .failed = failed, .total = results.len }) catch tr("Could not change permissions");
        self.setStatusNotice(message, true);
    }
    if (changed) self.refresh();
    self.invalidate();
}

fn permissionError(err: anyerror) []const u8 {
    return switch (err) {
        error.NotOwner => tr("Only the owner can change permissions"),
        error.Symlink => tr("Symbolic link permissions cannot be changed"),
        error.OpenFailed => tr("Could not open file to change permissions"),
        error.StatFailed => tr("Could not read file permissions"),
        error.ChmodFailed => tr("Could not apply permission changes"),
        else => tr("Could not change permissions"),
    };
}

fn finishToggle(self: *App, path: []const u8, result: anyerror!@import("c_gfx").mode_t) void {
    const mode = result catch |err| {
        self.setStatusNotice(permissionError(err), true);
        return;
    };
    // Update the visible snapshot in place. Selection and scroll stay intact.
    for (self.items.items) |*item| {
        if (!std.mem.eql(u8, item.path, path)) continue;
        item.mode = mode;
        self.invalidate();
        return;
    }
}

fn finishTerminal(self: *App, navigation: u32, entries: []io_requests.Canonical) void {
    if (self.navigation_count != navigation or entries.len != 1) return;
    const resolved = entries[0].path orelse return;
    if (!entries[0].is_dir) return;
    if (self.terminal.directory) |old| if (std.mem.eql(u8, old, resolved)) return;
    const owned = self.allocator.dupeSentinel(u8, resolved, 0) catch return;
    if (self.terminal.directory) |old| self.allocator.free(old);
    self.terminal.directory = owned;
    if (self.terminal.session) |session| _ = tc.ft_follow(session, owned);
}

/// `paths` is `[destination, sources..., parents...]` as dropped; `entries`
/// their canonical forms, in the same order.
fn finishDrop(self: *App, paths: [][]u8, move: bool, search_destination: ?search.TargetStamp, entries: []io_requests.Canonical) void {
    if (entries.len != paths.len or paths.len < 1) return;
    if (search_destination) |target| {
        if (!target.current(self, paths[0])) return search.interactionChanged(self);
    }
    const destination = (if (entries[0].is_dir) entries[0].path else null) orelse
        return self.setStatusNotice(tr("The destination folder is unavailable"), true);
    const count = (paths.len - 1) / 2;
    var kept: std.ArrayList([]const u8) = .empty;
    defer kept.deinit(self.allocator);
    for (0..count) |i| {
        const resolved = entries[1 + i].path orelse continue;
        if (ops.isDescendantOrSame(resolved, destination)) {
            self.setStatusNotice(tr("Cannot drop a folder into itself"), true);
            return;
        }
        const resolved_parent = entries[1 + count + i].path orelse continue;
        if (move and std.mem.eql(u8, resolved_parent, destination)) continue;
        kept.append(self.allocator, paths[1 + i]) catch return;
    }
    if (kept.items.len == 0) return;
    _ = self.executeTransfer(if (move) .move else .copy, kept.items, destination, false);
}

test "drop rejects a search destination that retired during canonicalization" {
    var app = try @import("app_tests.zig").testApp();
    defer app.deinit();
    app.recursive_search_active = true;
    app.search_session_id = 1;
    app.recursive_generation = 1;
    var destination = "/tmp/retired-folder".*;
    var source = "/tmp/source".*;
    var parent = "/tmp".*;
    var paths = [_][]u8{ &destination, &source, &parent };
    var entries = [_]io_requests.Canonical{
        .{ .path = &destination, .is_dir = true },
        .{ .path = &source },
        .{ .path = &parent, .is_dir = true },
    };
    finishDrop(&app, &paths, true, .{
        .session = 1,
        .generation = 1,
        .navigation = app.navigation_count,
        .incarnation = .{ .device = 1, .inode = 2, .birthtime_valid = false, .seconds = 0, .nanoseconds = 0 },
    }, &entries);
    try std.testing.expectEqualStrings(tr("Search results changed. Select the items again and retry."), app.status_notice.?);
}
