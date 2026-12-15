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
const completion = @import("io_chooser_completion.zig");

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
    chooser_completion: completion.Query,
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
        .chooser => |payload| if (payload.named) |named| {
            if (matches(context, named)) return true;
            return if (std.fs.path.dirname(named)) |parent| matches(context, parent) else false;
        } else payload.parent,
        .chooser_completion => |query| query.directory,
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
    pub const Mode = enum { open, save, folder, navigate };
    mode: Mode,
    /// Open by name, or save: the one path named in the filename field.
    named: ?[]const u8 = null,
    /// The folder shown: where a save goes.
    parent: []const u8 = "/",
    /// Save over an existing entry was confirmed already.
    overwrite_confirmed: bool = false,
    /// Resolve an explicit path after the kernel traverses its components.
    resolve_path: bool = false,
    /// Actual destination verified by a previous Replace prompt.
    overwrite_destination: ?[]const u8 = null,
    /// Open or folder by selection: the selected items, in order.
    selected: []const []const u8 = &.{},
    /// Multiple Open resolves and validates the entire set before publishing.
    atomic_open: bool = false,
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
    /// Owned canonical destination for explicit navigation or Replace.
    destination: ?[]u8 = null,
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
    chooser_completion: ?completion.Scan,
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
                if (result.destination) |path| self.allocator.free(path);
            },
            .chooser_completion => |*scan| if (scan.*) |*result| result.deinit(),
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
        .rename => |payload| .{ .rename = .{ .target = try a.dupe(u8, payload.target), .name = try a.dupe(u8, payload.name) } },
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
        .canonical => |payload| .{ .canonical = .{ .paths = try dupeAll(a, payload.paths) } },
        .chooser => |payload| .{ .chooser = .{
            .mode = payload.mode,
            .named = if (payload.named) |named_path| try a.dupe(u8, named_path) else null,
            .parent = try a.dupe(u8, payload.parent),
            .overwrite_confirmed = payload.overwrite_confirmed,
            .resolve_path = payload.resolve_path,
            .overwrite_destination = if (payload.overwrite_destination) |path| try a.dupe(u8, path) else null,
            .selected = try dupeAll(a, payload.selected),
            .atomic_open = payload.atomic_open,
            .fallback = if (payload.fallback) |fallback_path| try a.dupe(u8, fallback_path) else null,
            .files = try dupeAll(a, payload.files),
        } },
        .chooser_completion => |query| .{ .chooser_completion = try completion.clone(a, query) },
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
        .rename => |payload| .{ .done = if (ops.renameItem(allocator, payload.target, payload.name)) |_| null else |err| err },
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
        .canonical => |payload| .{ .canonical = canonicalAll(allocator, payload.paths) },
        .bookmarks => |payload| .{ .bookmarks = pins_store.run(allocator, io, payload) },
        .chooser => |payload| .{ .chooser = checkChooser(allocator, payload) catch .{ .verdict = .inaccessible } },
        .chooser_completion => |query| .{ .chooser_completion = completion.scan(allocator, io, query) catch null },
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

fn resolveChooserPath(allocator: Allocator, path: []const u8, directory: bool) ![]u8 {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var resolved_buf: [std.fs.max_path_bytes]u8 = undefined;
    const to_resolve = if (directory) path else std.fs.path.dirname(path) orelse return error.InvalidPath;
    const resolved = c.realpath(try zPath(&path_buf, to_resolve), &resolved_buf) orelse return error.Inaccessible;
    const parent = std.mem.span(resolved);
    return if (directory) allocator.dupe(u8, parent) else
        std.fs.path.join(allocator, &.{ parent, std.fs.path.basename(path) });
}

/// The chooser's confirm, as `app_chooser.collectChooser` did it on the
/// window's thread.
fn checkChooser(allocator: Allocator, check: ChooserCheck) !ChooserResult {
    if (check.mode == .open and check.atomic_open) return checkMultipleOpen(allocator, check.selected);
    if (check.mode == .navigate and check.named == null) return .{ .verdict = .inaccessible };
    var paths: std.ArrayList([]u8) = .empty;
    errdefer {
        for (paths.items) |path| allocator.free(path);
        paths.deinit(allocator);
    }
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    var stat: c.struct_stat = undefined;
    if (check.named) |raw_path| {
        const leaf = std.fs.path.basename(raw_path);
        const directory_only = check.mode == .navigate or std.mem.endsWith(u8, raw_path, "/") or
            std.mem.eql(u8, leaf, ".") or std.mem.eql(u8, leaf, "..");
        const resolved = if (check.resolve_path) try resolveChooserPath(allocator, raw_path, directory_only) else null;
        defer if (resolved) |owned| allocator.free(owned);
        const path = resolved orelse raw_path;
        const path_z = try zPath(&buf, path);
        const exists = c.stat(path_z, &stat) == 0;
        if (exists and stat.st_mode & c.S_IFMT == c.S_IFDIR) return .{
            .verdict = .navigate,
            .destination = if (check.resolve_path) try resolveChooserPath(allocator, path, true) else null,
        };
        if (directory_only) return .{ .verdict = .inaccessible };
        if (check.mode == .open and (!exists or c.access(path_z, c.R_OK) != 0)) return .{ .verdict = .inaccessible };
        if (check.mode == .save) {
            var parent_buf: [std.fs.max_path_bytes]u8 = undefined;
            const parent = std.fs.path.dirname(path) orelse return .{ .verdict = .inaccessible };
            if (c.access(try zPath(&parent_buf, parent), c.W_OK | c.X_OK) != 0) return .{ .verdict = .inaccessible };
            // lstat also detects a dangling symlink, which saving would replace.
            const confirmed = check.overwrite_confirmed and (!check.resolve_path or
                std.mem.eql(u8, check.overwrite_destination orelse "", path));
            if (!confirmed and c.lstat(path_z, &stat) == 0) return .{
                .verdict = .confirm_overwrite,
                .destination = if (check.resolve_path) try allocator.dupe(u8, path) else null,
            };
            if (check.overwrite_confirmed and !confirmed) return .{ .verdict = .inaccessible };
        }
        const chosen = try allocator.dupe(u8, path);
        paths.append(allocator, chosen) catch |err| {
            allocator.free(chosen);
            return err;
        };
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

fn checkMultipleOpen(allocator: Allocator, selected: []const []const u8) !ChooserResult {
    var paths: std.ArrayList([]u8) = .empty;
    defer {
        for (paths.items) |path| allocator.free(path);
        paths.deinit(allocator);
    }
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(allocator);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    for (selected) |raw| {
        if (!std.fs.path.isAbsolute(raw) or std.mem.endsWith(u8, raw, "/") or
            std.mem.indexOfScalar(u8, raw, 0) != null) return .{ .verdict = .inaccessible };
        const path = try resolveChooserPath(allocator, raw, false);
        var transferred = false;
        defer if (!transferred) allocator.free(path);
        if (seen.contains(path)) continue;
        const path_z = try zPath(&buf, path);
        var stat: c.struct_stat = undefined;
        if (c.stat(path_z, &stat) != 0 or c.access(path_z, c.R_OK) != 0 or
            stat.st_mode & c.S_IFMT == c.S_IFDIR) return .{ .verdict = .inaccessible };
        try seen.put(allocator, path, {});
        try paths.append(allocator, path);
        transferred = true;
    }
    if (paths.items.len == 0) return .{ .verdict = .no_selection };
    return .{ .verdict = .accept, .paths = try paths.toOwnedSlice(allocator) };
}

test "multiple Open resolves exact duplicates and rejects invalid selections atomically" {
    const support = @import("io_coordinator_test_support.zig");
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try support.makeTempDir(&temp_buffer);
    defer @import("ops.zig").deleteRecursive(allocator, temp) catch {};
    try @import("ops.zig").createFile(allocator, temp, "lower.txt");
    const first = try std.fs.path.join(allocator, &.{ temp, "lower.txt" });
    defer allocator.free(first);
    try @import("ops.zig").createFile(allocator, temp, "UPPER.txt");
    const second = try std.fs.path.join(allocator, &.{ temp, "UPPER.txt" });
    defer allocator.free(second);
    const alias = try std.fs.path.join(allocator, &.{ temp, ".", "lower.txt" });
    defer allocator.free(alias);
    const missing = try std.fs.path.join(allocator, &.{ temp, "missing.txt" });
    defer allocator.free(missing);

    const accepted = try checkMultipleOpen(allocator, &.{ first, alias, second });
    defer {
        for (accepted.paths) |path| allocator.free(path);
        allocator.free(accepted.paths);
    }
    try std.testing.expectEqual(ChooserVerdict.accept, accepted.verdict);
    try std.testing.expectEqual(@as(usize, 2), accepted.paths.len);
    try std.testing.expectEqualStrings("lower.txt", std.fs.path.basename(accepted.paths[0]));
    try std.testing.expectEqualStrings("UPPER.txt", std.fs.path.basename(accepted.paths[1]));
    try std.testing.checkAllAllocationFailures(allocator, qualifyMultipleAllocation, .{ first, second });
    const bad = try checkMultipleOpen(allocator, &.{ first, missing, second });
    try std.testing.expectEqual(ChooserVerdict.inaccessible, bad.verdict);
    try std.testing.expectEqual(@as(usize, 0), bad.paths.len);
}

fn qualifyMultipleAllocation(allocator: Allocator, first: []const u8, second: []const u8) !void {
    const result = try checkMultipleOpen(allocator, &.{ first, second });
    defer {
        for (result.paths) |path| allocator.free(path);
        allocator.free(result.paths);
    }
    try std.testing.expectEqual(ChooserVerdict.accept, result.verdict);
    try std.testing.expectEqual(@as(usize, 2), result.paths.len);
}
