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
const c = @import("c_gfx");
const git_ops = @import("git_ops.zig");

pub const Request = union(enum) {
    /// Puts Trash entries back (`trash.restoreMany`): `names`, or every
    /// entry when `all`.
    restore: struct { trash_dir: []const u8, names: []const []const u8 = &.{}, all: bool = false },
    create_folder: struct { dir: []const u8, name: []const u8 },
    create_file: struct { dir: []const u8, name: []const u8 },
    rename: struct { target: []const u8, name: []const u8, expected_incarnation: ?@import("app_model.zig").SearchIncarnation = null },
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
    canonical: struct { paths: []const []const u8, expected_destination: ?@import("app_model.zig").SearchIncarnation = null },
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
            .init => |args| args.dir,
            .create_branch => |args| args.root,
            .switch_branch => |args| args.root,
            .commit => |args| args.root,
            .old_version => |old_version| old_version.root,
        };
    }
};

/// Whether any path used for stall protection matches (worker-pools §4.2).
pub fn anyPathMatches(request: *const Request, context: anytype, comptime matches: fn (@TypeOf(context), []const u8) bool) bool {
    const path: ?[]const u8 = switch (request.*) {
        .restore => |payload| payload.trash_dir,
        .create_folder => |payload| payload.dir,
        .create_file => |payload| payload.dir,
        .rename => |payload| payload.target,
        .properties => |payload| {
            for (payload.paths) |item_path| if (matches(context, item_path)) return true;
            return false;
        },
        .change_permissions => |payload| {
            for (payload.targets) |target| if (matches(context, target.path)) return true;
            return false;
        },
        .toggle_permission => |payload| payload.path,
        .make_directory => |payload| payload.path,
        .path_kinds => |payload| if (payload.paths.len > 0) payload.paths[0] else null,
        .bookmarks => |payload| payload.file,
        .canonical => |payload| if (payload.paths.len > 0) payload.paths[0] else null,
        .chooser => |payload| payload.named orelse payload.parent,
        .unique_name => |payload| payload.dir,
        .conflict_details, .archive_handoff => null,
        .git => |payload| payload.place(),
    };
    return if (path) |value| matches(context, value) else false;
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
            .properties => |*state| if (state.*) |*state_value| state_value.deinit() else |_| {},
            .permissions => |result| if (result) |results| self.allocator.free(results) else |_| {},
            .kinds => |kinds| self.allocator.free(kinds),
            .bookmarks => |*result| if (result.*) |*value| value.list.deinit(self.allocator) else |_| {},
            .canonical => |entries| {
                for (entries) |entry| if (entry.path) |path| self.allocator.free(path);
                self.allocator.free(entries);
            },
            .unique_name => |name| if (name) |unique| self.allocator.free(unique) else |_| {},
            .conflict => |details| if (details) |found| self.allocator.free(found.destination_path),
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
        .restore => |payload| .{ .restore = .{ .trash_dir = try a.dupe(u8, payload.trash_dir), .names = try dupeAll(a, payload.names), .all = payload.all } },
        .create_folder => |payload| .{ .create_folder = .{ .dir = try a.dupe(u8, payload.dir), .name = try a.dupe(u8, payload.name) } },
        .create_file => |payload| .{ .create_file = .{ .dir = try a.dupe(u8, payload.dir), .name = try a.dupe(u8, payload.name) } },
        .rename => |payload| .{ .rename = .{ .target = try a.dupe(u8, payload.target), .name = try a.dupe(u8, payload.name), .expected_incarnation = payload.expected_incarnation } },
        .properties => |payload| .{ .properties = .{ .paths = try dupeAll(a, payload.paths) } },
        .change_permissions => |payload| change: {
            const targets = try a.dupe(properties.PermissionTarget, payload.targets);
            for (targets) |*target| target.path = try a.dupeSentinel(u8, target.path, 0);
            const fd = if (payload.fd) |file| c.fcntl(file, c.F_DUPFD_CLOEXEC, @as(c_int, 0)) else null;
            if (fd) |file| if (file < 0) return error.DuplicateFdFailed;
            break :change .{ .change_permissions = .{ .targets = targets, .bit = payload.bit, .enabled = payload.enabled, .fd = fd } };
        },
        .toggle_permission => |payload| .{ .toggle_permission = .{ .path = try a.dupe(u8, payload.path), .bit = payload.bit } },
        .make_directory => |payload| .{ .make_directory = .{ .path = try a.dupe(u8, payload.path) } },
        .path_kinds => |payload| .{ .path_kinds = .{ .paths = try dupeAll(a, payload.paths) } },
        .bookmarks => |payload| .{ .bookmarks = try pins_store.cloneParams(a, payload) },
        .canonical => |payload| .{ .canonical = .{ .paths = try dupeAll(a, payload.paths), .expected_destination = payload.expected_destination } },
        .chooser => |payload| .{ .chooser = .{
            .mode = payload.mode,
            .named = if (payload.named) |named_path| try a.dupe(u8, named_path) else null,
            .parent = try a.dupe(u8, payload.parent),
            .overwrite_confirmed = payload.overwrite_confirmed,
            .selected = try dupeAll(a, payload.selected),
            .fallback = if (payload.fallback) |fallback_path| try a.dupe(u8, fallback_path) else null,
            .files = try dupeAll(a, payload.files),
        } },
        .unique_name => |payload| .{ .unique_name = .{ .dir = try a.dupe(u8, payload.dir), .name = try a.dupe(u8, payload.name) } },
        .conflict_details => |payload| .{ .conflict_details = payload },
        .archive_handoff => |payload| .{ .archive_handoff = payload },
        .git => |payload| .{ .git = .{ .environ = payload.environ, .op = switch (payload.op) {
            .init => |args| .{ .init = .{ .dir = try a.dupe(u8, args.dir) } },
            .create_branch => |args| .{ .create_branch = .{ .root = try a.dupe(u8, args.root), .name = try a.dupe(u8, args.name) } },
            .switch_branch => |args| .{ .switch_branch = .{ .root = try a.dupe(u8, args.root), .name = try a.dupe(u8, args.name), .confirmed = args.confirmed } },
            .commit => |args| .{ .commit = .{ .root = try a.dupe(u8, args.root), .branch = try a.dupe(u8, args.branch), .paths = try dupeAll(a, args.paths), .message = try a.dupe(u8, args.message) } },
            .old_version => |old_version| .{ .old_version = .{ .root = try a.dupe(u8, old_version.root), .path = try a.dupe(u8, old_version.path), .orig = if (old_version.orig) |orig_path| try a.dupe(u8, orig_path) else null } },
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
    const reply = allocator.create(Reply) catch return null;
    reply.* = .{ .allocator = allocator, .tag = tag, .data = run(allocator, io, request) };
    return reply;
}

fn run(allocator: Allocator, io: std.Io, request: *const Request) ReplyData {
    return switch (request.*) {
        .restore => |payload| .{ .restore = restore(allocator, payload.trash_dir, payload.names, payload.all) },
        .create_folder => |payload| .{ .done = if (ops.createFolder(allocator, payload.dir, payload.name)) |_| null else |err| err },
        .create_file => |payload| .{ .done = if (ops.createFile(allocator, payload.dir, payload.name)) |_| null else |err| err },
        .rename => |payload| .{ .done = if (renameAuthorized(allocator, payload.target, payload.name, payload.expected_incarnation)) |_| null else |err| err },
        .properties => |payload| .{ .properties = properties.State.initSelection(allocator, payload.paths) },
        .change_permissions => |payload| .{ .permissions = changes: {
            const results = allocator.alloc(properties.PermissionResult, payload.targets.len) catch |err| break :changes err;
            for (payload.targets, results) |target, *result| result.* = properties.changePermission(target, payload.fd, payload.bit, payload.enabled);
            break :changes results;
        } },
        .toggle_permission => |payload| .{ .mode = properties.togglePathPermission(payload.path, payload.bit) },
        .make_directory => |payload| .{ .done = makeDirectory(io, payload.path) },
        .path_kinds => |payload| .{ .kinds = kinds: {
            const kinds = allocator.alloc(pins.Kind, payload.paths.len) catch break :kinds &.{};
            for (payload.paths, kinds) |path, *kind| kind.* = pins.kindOf(path);
            break :kinds kinds;
        } },
        .canonical => |payload| .{ .canonical = canonicalAll(allocator, payload.paths, payload.expected_destination) },
        .bookmarks => |payload| .{ .bookmarks = pins_store.run(allocator, io, payload) },
        .chooser => |payload| .{ .chooser = checkChooser(allocator, payload) catch .{ .verdict = .inaccessible } },
        .unique_name => |payload| .{ .unique_name = ops.generateUniqueName(allocator, payload.dir, payload.name) },
        // Never reaches a worker (`answeredByCoordinator`).
        .conflict_details => .{ .conflict = null },
        .archive_handoff => .{ .handoff = null },
        .git => |payload| .{ .git = switch (payload.op) {
            .init => |args| git_ops.init(allocator, io, payload.environ, args.dir),
            .create_branch => |args| git_ops.createBranch(allocator, io, payload.environ, args.root, args.name),
            .switch_branch => |args| git_ops.switchBranch(allocator, io, payload.environ, args.root, args.name, args.confirmed),
            .commit => |args| git_ops.commitSelected(allocator, io, payload.environ, args.root, args.branch, args.paths, args.message),
            .old_version => |old_version| git_ops.oldVersion(allocator, io, payload.environ, old_version.root, old_version.path, old_version.orig),
        } },
    };
}

fn restore(allocator: Allocator, trash_dir: []const u8, names: []const []const u8, all: bool) trash.Summary {
    if (!all) return trash.restoreMany(allocator, trash_dir, names);
    const listed = trash.listEntries(allocator, trash_dir) catch return .{ .failed = 1 };
    defer allocator.free(listed);
    defer trash.freeNames(allocator, listed);
    const view: []const []const u8 = @ptrCast(listed);
    return trash.restoreMany(allocator, trash_dir, view);
}

fn makeDirectory(io: std.Io, path: []const u8) ?anyerror {
    std.Io.Dir.cwd().createDirPath(io, path) catch |err| return err;
    if (pins.kindOf(path) != .dir) return error.NotDir;
    return null;
}

fn canonicalAll(allocator: Allocator, paths: []const []const u8, expected_destination: ?@import("app_model.zig").SearchIncarnation) []Canonical {
    const out = allocator.alloc(Canonical, paths.len) catch return &.{};
    for (paths, out, 0..) |path, *entry, index| {
        entry.* = if (index == 0 and expected_destination != null)
            canonicalAuthorized(allocator, path, expected_destination.?)
        else
            canonical(allocator, path);
    }
    return out;
}

// Identity fences only: neither observation pins the namespace.
fn canonicalAuthorized(allocator: Allocator, path: []const u8, expected: @import("app_model.zig").SearchIncarnation) Canonical {
    const discovery = @import("io_discovery.zig");
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const name = zPath(&buffer, path) catch return .{ .path = null };
    const before = discovery.inspectStatAt(c.AT_FDCWD, name) orelse return .{ .path = null };
    if (!discovery.matchesIncarnation(expected, before)) return .{ .path = null };
    const result = canonical(allocator, path);
    const resolved = result.path orelse return result;
    const resolved_z = zPath(&buffer, resolved) catch {
        allocator.free(resolved);
        return .{ .path = null };
    };
    const after = discovery.inspectStatAt(c.AT_FDCWD, resolved_z);
    if (after == null or !discovery.matchesIncarnation(expected, after.?)) {
        allocator.free(resolved);
        return .{ .path = null };
    }
    return result;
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
        const path_z = try zPath(&buf, path);
        const exists = c.stat(path_z, &stat) == 0;
        if (exists and stat.st_mode & c.S_IFMT == c.S_IFDIR) return .{ .verdict = .navigate };
        if (check.mode == .open and (!exists or c.access(path_z, c.R_OK) != 0)) return .{ .verdict = .inaccessible };
        if (check.mode == .save) {
            var parent_buf: [std.fs.max_path_bytes]u8 = undefined;
            if (c.access(try zPath(&parent_buf, check.parent), c.W_OK | c.X_OK) != 0) return .{ .verdict = .inaccessible };
            // lstat also detects a dangling symlink, which saving would replace.
            if (!check.overwrite_confirmed and c.lstat(path_z, &stat) == 0) return .{ .verdict = .confirm_overwrite };
        }
        try paths.append(allocator, try allocator.dupe(u8, path));
    } else {
        for (check.selected) |path| {
            const path_z = try zPath(&buf, path);
            if (c.stat(path_z, &stat) != 0 or c.access(path_z, c.R_OK) != 0 or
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


test "canonical worker retains original destination authorization" {
    const allocator = std.testing.allocator;
    const template = "/tmp/rediwm_canonical_fence_XXXXXX".*;
    var terminated: [template.len:0]u8 = undefined;
    @memcpy(terminated[0..template.len], &template);
    terminated[template.len] = 0;
    const root = std.mem.span(c.mkdtemp(&terminated) orelse return error.MkdtempFailed);
    defer _ = c.rmdir(root);
    const destination = try std.fmt.allocPrintSentinel(allocator, "{s}/destination", .{root}, 0);
    defer allocator.free(destination);
    defer _ = c.rmdir(destination);
    const old = try std.fmt.allocPrintSentinel(allocator, "{s}/old", .{root}, 0);
    defer allocator.free(old);
    defer _ = c.rmdir(old);
    if (c.mkdir(destination, 0o700) != 0) return error.MkdirFailed;
    const observed = @import("io_discovery.zig").inspectStatAt(c.AT_FDCWD, destination) orelse return error.StatFailed;
    const expected: @import("app_model.zig").SearchIncarnation = .{
        .device = observed.device_id,
        .inode = observed.inode_id,
        .birthtime_valid = observed.birthtime_valid,
        .seconds = if (observed.birthtime_valid) observed.birthtime_sec else observed.ctime_sec,
        .nanoseconds = if (observed.birthtime_valid) observed.birthtime_nsec else observed.ctime_nsec,
    };
    {
        const entries = canonicalAll(allocator, &.{ destination, root }, expected);
        defer allocator.free(entries);
        defer for (entries) |entry| if (entry.path) |resolved| allocator.free(resolved);
        try std.testing.expectEqual(@as(usize, 2), entries.len);
        try std.testing.expect(entries[0].path != null and entries[0].is_dir);
        try std.testing.expect(entries[1].path != null and entries[1].is_dir);
    }
    if (c.rename(destination, old) != 0) return error.RenameFailed;
    if (c.mkdir(destination, 0o700) != 0) return error.MkdirFailed;
    {
        const entries = canonicalAll(allocator, &.{ destination, root }, expected);
        defer allocator.free(entries);
        defer for (entries) |entry| if (entry.path) |resolved| allocator.free(resolved);
        try std.testing.expectEqual(@as(usize, 2), entries.len);
        try std.testing.expect(entries[0].path == null);
        try std.testing.expect(entries[1].path != null);
    }
    {
        const entries = canonicalAll(allocator, &.{destination}, null);
        defer allocator.free(entries);
        defer for (entries) |entry| if (entry.path) |resolved| allocator.free(resolved);
        try std.testing.expectEqual(@as(usize, 1), entries.len);
        try std.testing.expect(entries[0].path != null and entries[0].is_dir);
    }
    if (c.rmdir(destination) != 0) return error.RemoveFailed;
    if (c.symlink(old, destination) != 0) return error.SymlinkFailed;
    defer _ = c.unlink(destination);
    const entries = canonicalAll(allocator, &.{destination}, expected);
    defer allocator.free(entries);
    defer for (entries) |entry| if (entry.path) |resolved| allocator.free(resolved);
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expect(entries[0].path == null);
}


// Sequential admission fence; guarded namespace mutation remains an FS requirement.
fn renameAuthorized(allocator: Allocator, target: []const u8, name: []const u8, expected: ?@import("app_model.zig").SearchIncarnation) !void {
    if (expected) |identity| {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const target_z = try zPath(&buffer, target);
        const discovery = @import("io_discovery.zig");
        const observed = discovery.inspectStatAt(c.AT_FDCWD, target_z) orelse return error.StaleTransferSource;
        if (!discovery.matchesIncarnation(identity, observed)) return error.StaleTransferSource;
    }
    try ops.renameItem(allocator, target, name);
}

test "rename worker rejects replacement and accepts original selection" {
    const allocator = std.testing.allocator;
    const support = @import("io_coordinator_test_support.zig");
    var buffer: [128]u8 = undefined;
    const root = try support.makeTempDir(&buffer);
    defer @import("ops.zig").deleteRecursive(allocator, root) catch {};
    const source = try support.join(allocator, root, "source");
    defer allocator.free(source);
    const old = try support.join(allocator, root, "old");
    defer allocator.free(old);
    const other = try support.join(allocator, root, "other");
    defer allocator.free(other);
    try support.writeFile(source, "original");
    try support.writeFile(other, "other");
    const source_z = try support.allocZ(allocator, source);
    defer allocator.free(source_z);
    const old_z = try support.allocZ(allocator, old);
    defer allocator.free(old_z);
    const discovery = @import("io_discovery.zig");
    const observed = discovery.inspectStatAt(@import("c_gfx").AT_FDCWD, source_z) orelse return error.StatFailed;
    const expected: @import("app_model.zig").SearchIncarnation = .{
        .device = observed.device_id,
        .inode = observed.inode_id,
        .birthtime_valid = observed.birthtime_valid,
        .seconds = if (observed.birthtime_valid) observed.birthtime_sec else observed.ctime_sec,
        .nanoseconds = if (observed.birthtime_valid) observed.birthtime_nsec else observed.ctime_nsec,
    };

    if (c.rename(source_z, old_z) != 0) return error.RenameFailed;
    try support.writeFile(source, "replacement");
    const destination = try support.join(allocator, root, "destination");
    defer allocator.free(destination);
    try std.testing.expectError(error.StaleTransferSource, renameAuthorized(allocator, source, "destination", expected));
    try std.testing.expect(support.pathExists(source));
    try std.testing.expect(support.pathExists(old));
    try std.testing.expect(!support.pathExists(destination));
    const current = discovery.inspectStatAt(c.AT_FDCWD, source_z) orelse return error.StatFailed;
    try renameAuthorized(allocator, source, "destination", .{
        .device = current.device_id,
        .inode = current.inode_id,
        .birthtime_valid = current.birthtime_valid,
        .seconds = if (current.birthtime_valid) current.birthtime_sec else current.ctime_sec,
        .nanoseconds = if (current.birthtime_valid) current.birthtime_nsec else current.ctime_nsec,
    });
    try std.testing.expect(!support.pathExists(source));
    try std.testing.expect(support.pathExists(destination));
    try std.testing.expect(support.pathExists(old));
}
