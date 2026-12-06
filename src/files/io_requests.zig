//! Metadata and small-mutation requests (docs/plans/files-io-threading-and-
//! ownership.md §8, audit U7 to U12). They are not jobs: a window sends one,
//! a service task runs it, and its reply goes to one of the window's reserved
//! reply slots. The window shows a pending state meanwhile and never waits.
//!
//! A request owns its strings in an arena; a reply owns what it carries.
//! Both travel between threads by pointer and are freed by whoever holds them
//! last.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ops = @import("ops.zig");
const trash = @import("trash.zig");
const properties = @import("properties.zig");
const pins = @import("pins.zig");
const pins_store = @import("pins_store.zig");
const c = @import("c.zig").api;
const git_ops = @import("git_ops.zig");
const StagingInspector = @import("io_staging_submit.zig").Inspector;

pub const Request = union(enum) {
    /// Puts Trash entries back (`trash.restoreMany`): `names`, or every
    /// entry when `all`.
    restore: struct { trash_dir: []const u8, names: []const []const u8 = &.{}, all: bool = false },
    create_folder: struct { dir: []const u8, name: []const u8 },
    create_file: struct { dir: []const u8, name: []const u8 },
    rename: struct { target: []const u8, name: []const u8 },
    /// Reads what the Properties dialog shows.
    properties: struct { paths: []const []const u8 },
    change_permissions: struct {
        targets: []const properties.PermissionTarget,
        bit: usize,
        enabled: ?bool,
        fd: ?c_int = null,
    },
    toggle_permission: struct { path: []const u8, bit: u8 },
    /// `mkdir -p`, then whether it is a folder.
    make_directory: struct { path: []const u8 },
    /// What each path is now: folder, file or missing.
    path_kinds: struct { paths: []const []const u8 },
    bookmarks: pins_store.Params,
    /// The real path of each path, and whether it is a folder.
    canonical: struct { paths: []const []const u8 },
    /// File chooser checks on confirm (`app_chooser.collectChooser`).
    chooser: ChooserCheck,
    /// A free name in `dir` for `name` ("name (1)"), for a conflict renamed.
    unique_name: struct { dir: []const u8, name: []const u8 },
    /// What the conflict dialog shows. Answered by the coordinator from the
    /// Manager, in memory: never on a worker (`answeredByCoordinator`).
    conflict_details: struct { conflict_id: u64 },
    /// What a finished archive member or export job left this window:
    /// its staging, now the window's (`dispose_resource` when done with it).
    /// Answered by the coordinator.
    archive_handoff: struct { job_id: u64 },
    /// A Git operation (`git_ops.zig`) on a worker.
    git: Git,
};

pub const Git = struct {
    /// The process environment, read-only, for `git.cleanEnv`.
    environ: std.process.Environ,
    op: union(enum) {
        init: struct { dir: []const u8 },
        create_branch: struct { root: []const u8, name: []const u8 },
        switch_branch: struct { root: []const u8, name: []const u8, confirmed: bool },
        /// `paths` relative to `root`; `branch` as the dialog showed it.
        commit: struct { root: []const u8, branch: []const u8, paths: []const []const u8, message: []const u8 },
        /// The committed version of `path` for the editor's compare view;
        /// `orig` is a rename's old path.
        old_version: struct { root: []const u8, path: []const u8, orig: ?[]const u8 },
    },

    fn place(self: Git) []const u8 {
        return switch (self.op) {
            .init => |o| o.dir,
            .create_branch => |o| o.root,
            .switch_branch => |o| o.root,
            .commit => |o| o.root,
            .old_version => |o| o.root,
        };
    }
};

/// Whether any path used for stall protection matches (worker-pools §4.2).
pub fn anyPathMatches(request: *const Request, context: anytype, comptime matches: fn (@TypeOf(context), []const u8) bool) bool {
    const path: ?[]const u8 = switch (request.*) {
        .restore => |r| r.trash_dir,
        .create_folder => |r| r.dir,
        .create_file => |r| r.dir,
        .rename => |r| r.target,
        .properties => |r| {
            for (r.paths) |item_path| if (matches(context, item_path)) return true;
            return false;
        },
        .change_permissions => |r| {
            for (r.targets) |target| if (matches(context, target.path)) return true;
            return false;
        },
        .toggle_permission => |r| r.path,
        .make_directory => |r| r.path,
        .path_kinds => |r| if (r.paths.len > 0) r.paths[0] else null,
        .bookmarks => |r| r.file,
        .canonical => |r| if (r.paths.len > 0) r.paths[0] else null,
        .chooser => |r| r.named orelse r.parent,
        .unique_name => |r| r.dir,
        .conflict_details, .archive_handoff => null,
        .git => |r| r.place(),
    };
    return if (path) |p| matches(context, p) else false;
}

/// Requests about Manager state: the coordinator answers them itself.
pub fn answeredByCoordinator(request: *const Request) bool {
    return request.* == .conflict_details or request.* == .archive_handoff;
}

pub const ConflictDetails = struct {
    conflict_id: u64,
    job_id: u64,
    /// Owned.
    destination_path: []u8,
    /// Both sides are folders: Merge is offered.
    can_merge: bool,
};

pub const Handoff = struct {
    /// The resource to dispose of when the window is done with it.
    resource_id: u64,
    /// Owned: the staging folder; members are inside it under their
    /// archive paths.
    staging: []u8,
};

pub const ChooserCheck = struct {
    pub const Mode = enum { open, save, folder };
    mode: Mode,
    /// Open by name, or save: the one path named in the filename field.
    named: ?[]const u8 = null,
    /// The folder shown: where a save goes.
    parent: []const u8 = "/",
    /// Save over an existing entry was confirmed already.
    overwrite_confirmed: bool = false,
    /// Open or folder by selection: the selected items, in order.
    selected: []const []const u8 = &.{},
    /// Folder mode with nothing selected: the folder shown, if loaded.
    fallback: ?[]const u8 = null,
    /// Names the caller wants to save into the chosen folder; each gets a
    /// free name there.
    files: []const []const u8 = &.{},
};

pub const ChooserVerdict = enum {
    /// The named path is a folder: browse it.
    navigate,
    /// Save over an existing entry: ask first.
    confirm_overwrite,
    /// Everything checked out: `paths` are the result.
    accept,
    inaccessible,
    no_selection,
};

pub const ChooserResult = struct {
    verdict: ChooserVerdict,
    paths: [][]u8 = &.{},
};

pub const Canonical = struct {
    /// Null when the path could not be resolved.
    path: ?[]u8,
    is_dir: bool = false,
};

/// An owned request: its strings live in the arena.
pub const Owned = struct {
    arena: std.heap.ArenaAllocator,
    request: Request,

    pub fn deinit(self: *Owned) void {
        if (self.request == .change_permissions) {
            if (self.request.change_permissions.fd) |fd| _ = c.close(fd);
        }
        self.arena.deinit();
    }
};

pub const ReplyData = union(enum) {
    /// A mutation: null on success.
    done: ?anyerror,
    restore: trash.Summary,
    properties: anyerror!properties.State,
    permissions: anyerror![]properties.PermissionResult,
    mode: anyerror!c.mode_t,
    kinds: []pins.Kind,
    bookmarks: anyerror!pins_store.Result,
    canonical: []Canonical,
    chooser: ChooserResult,
    unique_name: anyerror![]u8,
    /// Null when the conflict is no longer at the head of the queue.
    conflict: ?ConflictDetails,
    /// Null when the job left nothing (it failed, or was taken already).
    handoff: ?Handoff,
    git: git_ops.Outcome,
};

pub const Reply = struct {
    allocator: Allocator,
    /// The request's tag, chosen by the window.
    tag: u64,
    data: ReplyData,

    pub fn destroy(self: *Reply) void {
        switch (self.data) {
            .properties => |*state| if (state.*) |*s| s.deinit() else |_| {},
            .permissions => |result| if (result) |results| self.allocator.free(results) else |_| {},
            .kinds => |kinds| self.allocator.free(kinds),
            .bookmarks => |*result| if (result.*) |*value| value.list.deinit(self.allocator) else |_| {},
            .canonical => |entries| {
                for (entries) |entry| if (entry.path) |path| self.allocator.free(path);
                self.allocator.free(entries);
            },
            .unique_name => |name| if (name) |n| self.allocator.free(n) else |_| {},
            .conflict => |details| if (details) |d| self.allocator.free(d.destination_path),
            .handoff => |handoff| if (handoff) |h| self.allocator.free(h.staging),
            .chooser => |result| {
                for (result.paths) |path| self.allocator.free(path);
                self.allocator.free(result.paths);
            },
            else => {},
        }
        self.allocator.destroy(self);
    }
};

/// Copies `request`'s strings into a new arena.
pub fn create(allocator: Allocator, request: Request) !Owned {
    var owned: Owned = .{ .arena = .init(allocator), .request = undefined };
    errdefer owned.arena.deinit();
    const a = owned.arena.allocator();
    owned.request = switch (request) {
        .restore => |r| .{ .restore = .{ .trash_dir = try a.dupe(u8, r.trash_dir), .names = try dupeAll(a, r.names), .all = r.all } },
        .create_folder => |r| .{ .create_folder = .{ .dir = try a.dupe(u8, r.dir), .name = try a.dupe(u8, r.name) } },
        .create_file => |r| .{ .create_file = .{ .dir = try a.dupe(u8, r.dir), .name = try a.dupe(u8, r.name) } },
        .rename => |r| .{ .rename = .{ .target = try a.dupe(u8, r.target), .name = try a.dupe(u8, r.name) } },
        .properties => |r| .{ .properties = .{ .paths = try dupeAll(a, r.paths) } },
        .change_permissions => |r| change: {
            const targets = try a.dupe(properties.PermissionTarget, r.targets);
            for (targets) |*target| target.path = try a.dupeSentinel(u8, target.path, 0);
            const fd = if (r.fd) |file| c.fcntl(file, c.F_DUPFD_CLOEXEC, @as(c_int, 0)) else null;
            if (fd) |file| if (file < 0) return error.DuplicateFdFailed;
            break :change .{ .change_permissions = .{ .targets = targets, .bit = r.bit, .enabled = r.enabled, .fd = fd } };
        },
        .toggle_permission => |r| .{ .toggle_permission = .{ .path = try a.dupe(u8, r.path), .bit = r.bit } },
        .make_directory => |r| .{ .make_directory = .{ .path = try a.dupe(u8, r.path) } },
        .path_kinds => |r| .{ .path_kinds = .{ .paths = try dupeAll(a, r.paths) } },
        .bookmarks => |r| .{ .bookmarks = try pins_store.cloneParams(a, r) },
        .canonical => |r| .{ .canonical = .{ .paths = try dupeAll(a, r.paths) } },
        .chooser => |r| .{ .chooser = .{
            .mode = r.mode,
            .named = if (r.named) |p| try a.dupe(u8, p) else null,
            .parent = try a.dupe(u8, r.parent),
            .overwrite_confirmed = r.overwrite_confirmed,
            .selected = try dupeAll(a, r.selected),
            .fallback = if (r.fallback) |p| try a.dupe(u8, p) else null,
            .files = try dupeAll(a, r.files),
        } },
        .unique_name => |r| .{ .unique_name = .{ .dir = try a.dupe(u8, r.dir), .name = try a.dupe(u8, r.name) } },
        .conflict_details => |r| .{ .conflict_details = r },
        .archive_handoff => |r| .{ .archive_handoff = r },
        .git => |r| .{ .git = .{ .environ = r.environ, .op = switch (r.op) {
            .init => |o| .{ .init = .{ .dir = try a.dupe(u8, o.dir) } },
            .create_branch => |o| .{ .create_branch = .{ .root = try a.dupe(u8, o.root), .name = try a.dupe(u8, o.name) } },
            .switch_branch => |o| .{ .switch_branch = .{ .root = try a.dupe(u8, o.root), .name = try a.dupe(u8, o.name), .confirmed = o.confirmed } },
            .commit => |o| .{ .commit = .{ .root = try a.dupe(u8, o.root), .branch = try a.dupe(u8, o.branch), .paths = try dupeAll(a, o.paths), .message = try a.dupe(u8, o.message) } },
            .old_version => |o| .{ .old_version = .{ .root = try a.dupe(u8, o.root), .path = try a.dupe(u8, o.path), .orig = if (o.orig) |p| try a.dupe(u8, p) else null } },
        } } },
    };
    return owned;
}

fn dupeAll(a: Allocator, items: []const []const u8) ![]const []const u8 {
    const out = try a.alloc([]const u8, items.len);
    for (items, 0..) |item, i| out[i] = try a.dupe(u8, item);
    return out;
}

/// Runs a request on a service task worker. Null only when even the reply
/// could not be allocated.
pub fn execute(allocator: Allocator, io: std.Io, tag: u64, request: *const Request) ?*Reply {
    return executeGuarded(allocator, io, tag, request, null);
}

pub fn mutatesFilesystem(request: *const Request) bool {
    return switch (request.*) {
        .restore, .create_folder, .create_file, .rename, .change_permissions, .toggle_permission, .make_directory => true,
        .bookmarks => |params| params.change != .load,
        .git => |git| git.op != .old_version,
        else => false,
    };
}

pub fn executeGuarded(allocator: Allocator, io: std.Io, tag: u64, request: *const Request, inspector: ?StagingInspector) ?*Reply {
    const reply = allocator.create(Reply) catch return null;
    reply.* = .{ .allocator = allocator, .tag = tag, .data = run(allocator, io, request, inspector) };
    return reply;
}

fn checkChild(allocator: Allocator, inspector: StagingInspector, parent: []const u8, name: []const u8) !void {
    const child = try std.fs.path.join(allocator, &.{ parent, name });
    defer allocator.free(child);
    try inspector.forbidMutation(child, false, true);
}

fn checkMutation(allocator: Allocator, inspector: StagingInspector, request: *const Request) !void {
    switch (request.*) {
        .restore => |r| try inspector.forbidMutation(r.trash_dir, true, true),
        .create_folder => |r| try checkChild(allocator, inspector, r.dir, r.name),
        .create_file => |r| try checkChild(allocator, inspector, r.dir, r.name),
        .rename => |r| {
            try inspector.forbidMutation(r.target, false, true);
            try checkChild(allocator, inspector, std.fs.path.dirname(r.target) orelse return error.InvalidPath, r.name);
        },
        .change_permissions => |r| for (r.targets) |target| {
            try inspector.forbidMutation(target.path, false, true);
            if (r.fd) |fd| {
                const walk = @import("platform").dirwalk;
                const pinned = walk.statFd(fd) orelse return error.StatFailed;
                const named = walk.statAt(c.AT_FDCWD, target.path) orelse return error.Replaced;
                if (pinned.dev != named.dev or pinned.ino != named.ino) return error.Replaced;
            }
        },
        .toggle_permission => |r| try inspector.forbidMutation(r.path, true, true),
        .make_directory => |r| try inspector.forbidMutation(r.path, true, false),
        .bookmarks => |r| try inspector.forbidMutation(r.file, true, false),
        .git => |r| try inspector.forbidMutation(r.place(), true, true),
        else => {},
    }
}

fn checkRestore(raw: *anyopaque, path: []const u8) !void {
    const inspector: *const StagingInspector = @ptrCast(@alignCast(raw));
    try inspector.forbidMutation(path, false, true);
}

fn run(allocator: Allocator, io: std.Io, request: *const Request, protected: ?StagingInspector) ReplyData {
    var inspector = protected;
    if (inspector) |guard| checkMutation(allocator, guard, request) catch |err| return switch (request.*) {
        .restore => .{ .restore = .{ .failed = 1 } },
        .change_permissions => .{ .permissions = err },
        .toggle_permission => .{ .mode = err },
        .bookmarks => .{ .bookmarks = err },
        .git => blk: {
            var result: git_ops.Outcome = .{};
            const message = @errorName(err);
            @memcpy(result.message_buf[0..message.len], message);
            result.message_len = message.len;
            break :blk .{ .git = result };
        },
        else => .{ .done = err },
    };
    return switch (request.*) {
        .restore => |r| .{ .restore = restore(allocator, r.trash_dir, r.names, r.all, if (inspector) |*guard| .{ .context = guard, .check = checkRestore } else null) },
        .create_folder => |r| .{ .done = if (ops.createFolder(allocator, r.dir, r.name)) |_| null else |err| err },
        .create_file => |r| .{ .done = if (ops.createFile(allocator, r.dir, r.name)) |_| null else |err| err },
        .rename => |r| .{ .done = if (ops.renameItem(allocator, r.target, r.name)) |_| null else |err| err },
        .properties => |r| .{ .properties = properties.State.initSelection(allocator, r.paths) },
        .change_permissions => |r| .{ .permissions = changes: {
            const results = allocator.alloc(properties.PermissionResult, r.targets.len) catch |err| break :changes err;
            for (r.targets, results) |target, *result| result.* = properties.changePermission(target, r.fd, r.bit, r.enabled);
            break :changes results;
        } },
        .toggle_permission => |r| .{ .mode = properties.togglePathPermission(r.path, r.bit) },
        .make_directory => |r| .{ .done = makeDirectory(io, r.path) },
        .path_kinds => |r| .{ .kinds = kinds: {
            const kinds = allocator.alloc(pins.Kind, r.paths.len) catch break :kinds &.{};
            for (r.paths, kinds) |path, *kind| kind.* = pins.kindOf(path);
            break :kinds kinds;
        } },
        .canonical => |r| .{ .canonical = canonicalAll(allocator, r.paths) },
        .bookmarks => |r| .{ .bookmarks = pins_store.run(allocator, io, r) },
        .chooser => |r| .{ .chooser = checkChooser(allocator, r) catch .{ .verdict = .inaccessible } },
        .unique_name => |r| .{ .unique_name = ops.generateUniqueName(allocator, r.dir, r.name) },
        // Never reaches a worker (`answeredByCoordinator`).
        .conflict_details => .{ .conflict = null },
        .archive_handoff => .{ .handoff = null },
        .git => |r| .{ .git = switch (r.op) {
            .init => |o| git_ops.init(allocator, io, r.environ, o.dir),
            .create_branch => |o| git_ops.createBranch(allocator, io, r.environ, o.root, o.name),
            .switch_branch => |o| git_ops.switchBranch(allocator, io, r.environ, o.root, o.name, o.confirmed),
            .commit => |o| git_ops.commitSelected(allocator, io, r.environ, o.root, o.branch, o.paths, o.message),
            .old_version => |o| git_ops.oldVersion(allocator, io, r.environ, o.root, o.path, o.orig),
        } },
    };
}

fn restore(allocator: Allocator, trash_dir: []const u8, names: []const []const u8, all: bool, guard: ?trash.RestoreGuard) trash.Summary {
    if (!all) return trash.restoreManyGuarded(allocator, trash_dir, names, guard);
    const listed = trash.listEntries(allocator, trash_dir) catch return .{ .failed = 1 };
    defer allocator.free(listed);
    defer trash.freeNames(allocator, listed);
    const view: []const []const u8 = @ptrCast(listed);
    return trash.restoreManyGuarded(allocator, trash_dir, view, guard);
}

fn makeDirectory(io: std.Io, path: []const u8) ?anyerror {
    std.Io.Dir.cwd().createDirPath(io, path) catch |err| return err;
    if (pins.kindOf(path) != .dir) return error.NotDir;
    return null;
}

fn canonicalAll(allocator: Allocator, paths: []const []const u8) []Canonical {
    const out = allocator.alloc(Canonical, paths.len) catch return &.{};
    for (paths, out) |path, *entry| entry.* = canonical(allocator, path);
    return out;
}

fn canonical(allocator: Allocator, path: []const u8) Canonical {
    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    const name = std.fmt.bufPrintSentinel(&name_buf, "{s}", .{path}, 0) catch return .{ .path = null };
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const real = c.realpath(name, &buffer) orelse return .{ .path = null };
    var stat: c.struct_stat = undefined;
    const is_dir = c.stat(real, &stat) == 0 and stat.st_mode & c.S_IFMT == c.S_IFDIR;
    return .{ .path = allocator.dupe(u8, std.mem.span(real)) catch null, .is_dir = is_dir };
}

fn zPath(buf: *[std.fs.max_path_bytes]u8, path: []const u8) ![:0]u8 {
    return std.fmt.bufPrintSentinel(buf, "{s}", .{path}, 0);
}

/// The chooser's confirm, as `app_chooser.collectChooser` did it on the
/// window's thread.
fn checkChooser(allocator: Allocator, check: ChooserCheck) !ChooserResult {
    var paths: std.ArrayList([]u8) = .empty;
    errdefer {
        for (paths.items) |path| allocator.free(path);
        paths.deinit(allocator);
    }
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    var stat: c.struct_stat = undefined;
    if (check.named) |path| {
        const z = try zPath(&buf, path);
        const exists = c.stat(z, &stat) == 0;
        if (exists and stat.st_mode & c.S_IFMT == c.S_IFDIR) return .{ .verdict = .navigate };
        if (check.mode == .open and (!exists or c.access(z, c.R_OK) != 0)) return .{ .verdict = .inaccessible };
        if (check.mode == .save) {
            var parent_buf: [std.fs.max_path_bytes]u8 = undefined;
            if (c.access(try zPath(&parent_buf, check.parent), c.W_OK | c.X_OK) != 0) return .{ .verdict = .inaccessible };
            // lstat also detects a dangling symlink, which saving would replace.
            if (!check.overwrite_confirmed and c.lstat(z, &stat) == 0) return .{ .verdict = .confirm_overwrite };
        }
        try paths.append(allocator, try allocator.dupe(u8, path));
    } else {
        for (check.selected) |path| {
            const z = try zPath(&buf, path);
            if (c.stat(z, &stat) != 0 or c.access(z, c.R_OK) != 0 or
                (stat.st_mode & c.S_IFMT == c.S_IFDIR) != (check.mode == .folder)) return .{ .verdict = .inaccessible };
            try paths.append(allocator, try allocator.dupe(u8, path));
        }
        if (paths.items.len == 0) if (check.fallback) |folder| try paths.append(allocator, try allocator.dupe(u8, folder));
    }
    if (paths.items.len == 0) return .{ .verdict = .no_selection };
    if (check.files.len > 0) {
        const folder = paths.items[0];
        defer allocator.free(folder);
        paths.clearRetainingCapacity();
        for (check.files) |name| {
            var index: usize = 0;
            while (true) : (index += 1) {
                if (index > 10000) return error.TooManyFiles;
                const path = if (index == 0) try std.fs.path.join(allocator, &.{ folder, name }) else try std.fmt.allocPrint(allocator, "{s}/{s}.{d}", .{ folder, name, index });
                var exists = c.lstat(zPath(&buf, path) catch {
                    allocator.free(path);
                    return error.NameTooLong;
                }, &stat) == 0;
                for (paths.items) |chosen| if (std.mem.eql(u8, chosen, path)) {
                    exists = true;
                };
                if (exists) {
                    allocator.free(path);
                    continue;
                }
                paths.append(allocator, path) catch |err| {
                    allocator.free(path);
                    return err;
                };
                break;
            }
        }
    }
    return .{ .verdict = .accept, .paths = try paths.toOwnedSlice(allocator) };
}
