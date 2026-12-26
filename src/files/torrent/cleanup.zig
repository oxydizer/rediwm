//! Removes a transfer's folder, or moves it to Trash. **This deletes users' files.**
//!
//! It runs on a thread of its own, on a copy of the transfer, once the manifest is
//! authorized (`deletion.zig`). Only the folder with the recorded device and inode
//! is ours. It is renamed first, so that nothing else has its name, and checked
//! again before and after each step. When in doubt, stop and keep the files. The
//! order of the steps is pinned by tests/files_torrent_recovery.py.

const std = @import("std");
const c = @import("c");
const deletion = @import("deletion.zig");
const engine = @import("engine.zig");
const storage = @import("storage.zig");
const Transfer = @import("transfer.zig").Transfer;
const Allocator = std.mem.Allocator;
const Failure = engine.Failure;
const Error = engine.Error;

/// `platform/safe_fs.c`: opens a folder in `parent`, follows no link and enters no
/// other file system.
/// `rediwm_fs_open_root` opens an absolute path from "/", and follows no link.
extern fn rediwm_fs_open_root(path: [*:0]const u8, out: *c_int) c_int;
extern fn rediwm_fs_open_child(parent: c_int, name: [*:0]const u8, out: *c_int) c_int;

pub fn run(arena: Allocator, transfer: *const Transfer, state_dir: []const u8, failure: *Failure) Error!void {
    try deletion.requireReady(transfer, failure);
    var manifest = try deletion.Manifest.load(arena, state_dir, transfer.id, failure);
    const folder = try manifest.validate(transfer, failure);
    if (!try manifest.flag("cleanup_authorized", failure)) return failure.refuse("Torrent cleanup is not authorized");
    // Nothing was chosen, or it is done: only the registration goes.
    if (!transfer.pending and !try manifest.flag("cleanup_completed", failure)) {
        if (transfer.deletion_mode == .none) return failure.refuse("Invalid torrent deletion mode");
        if (!try manifest.flag("storage_isolated", failure)) {
            try isolate(arena, transfer, folder, failure);
            try manifest.set("storage_isolated", failure);
        }
        switch (transfer.deletion_mode) {
            .none => unreachable,
            .trash => try trash(arena, transfer, state_dir, folder, failure),
            .permanent => try remove(arena, transfer, folder, failure),
        }
    }
    try manifest.set("cleanup_completed", failure);
}

const Place = struct {
    parent: [:0]const u8,
    name: [:0]const u8,
    path: [:0]const u8,

    fn of(arena: Allocator, path: []const u8) Error!Place {
        return .{
            .parent = try arena.dupeSentinel(u8, std.fs.path.dirname(path) orelse "/", 0),
            .name = try arena.dupeSentinel(u8, std.fs.path.basename(path), 0),
            .path = try arena.dupeSentinel(u8, path, 0),
        };
    }

    /// The name the storage has while it is deleted.
    fn isolated(arena: Allocator, transfer: *const Transfer, folder: []const u8) Error!Place {
        const name = try std.fmt.allocPrint(arena, ".rediwm-delete-{s}", .{transfer.id});
        return of(arena, try storage.join(arena, std.fs.path.dirname(folder) orelse "/", name));
    }
};

const Found = union(enum) { entry: c.struct_stat, missing, unknown };

/// What `name` in `folder` is. Follows no link.
fn look(folder: c_int, name: [:0]const u8) Found {
    var info: c.struct_stat = undefined;
    if (c.fstatat(folder, name, &info, c.AT_SYMLINK_NOFOLLOW) == 0) return .{ .entry = info };
    return if (std.posix.errno(@as(c_int, -1)) == .NOENT) .missing else .unknown;
}

fn isStorage(transfer: *const Transfer, found: Found) bool {
    return found == .entry and storage.isStorage(transfer, &found.entry);
}

fn same(a: *const c.struct_stat, found: Found) bool {
    return found == .entry and found.entry.st_dev == a.st_dev and found.entry.st_ino == a.st_ino;
}

fn isFolder(info: *const c.struct_stat) bool {
    return info.st_mode & c.S_IFMT == c.S_IFDIR;
}

fn renameNoReplace(from_folder: c_int, from: [:0]const u8, to_folder: c_int, to: [:0]const u8) bool {
    return c.renameat2(from_folder, from, to_folder, to, c.RENAME_NOREPLACE) == 0;
}

/// Gives the storage its other name, or finds that an earlier run did.
fn isolate(arena: Allocator, transfer: *const Transfer, folder: [:0]const u8, failure: *Failure) Error!void {
    const cannot_sync = "Cannot sync isolated torrent storage";
    const from = try Place.of(arena, folder);
    const to = try Place.isolated(arena, transfer, folder);
    switch (look(c.AT_FDCWD, to.path)) {
        .unknown => return failure.refuse("Cannot inspect isolated torrent storage"),
        .entry => {
            try storage.verify(arena, transfer, to.path, failure);
            switch (look(c.AT_FDCWD, from.path)) {
                .entry => return failure.refuse("Both original and isolated torrent storage exist"),
                .unknown => return failure.refuse("Cannot inspect original torrent storage"),
                .missing => {},
            }
            try storage.protectSource(arena, transfer, to.path, failure);
            // Whether that rename reached the disk is not known.
            const parent = try storage.openFolder(arena, to.parent, failure);
            defer _ = c.close(parent);
            if (c.fsync(parent) != 0) return failure.refuse(cannot_sync);
            return;
        },
        .missing => {},
    }
    try storage.verify(arena, transfer, from.path, failure);
    try storage.protectSource(arena, transfer, from.path, failure);
    const parent = try storage.openFolder(arena, from.parent, failure);
    defer _ = c.close(parent);
    if (!isStorage(transfer, look(parent, from.name))) return failure.refuse("Torrent storage identity changed");
    if (!renameNoReplace(parent, from.name, parent, to.name)) return failure.refuse("Cannot isolate torrent storage");
    if (!isStorage(transfer, look(parent, to.name))) return failure.refuse("Isolated torrent storage identity changed");
    if (c.fsync(parent) != 0) return failure.refuse(cannot_sync);
}

fn openChild(parent: c_int, name: [:0]const u8, failure: *Failure) Error!c_int {
    var fd: c_int = -1;
    if (rediwm_fs_open_child(parent, name, &fd) != 0) return failure.refuse("Cannot safely open cleanup directory");
    return fd;
}

/// Removes the isolated storage and everything in it.
fn remove(arena: Allocator, transfer: *const Transfer, folder: [:0]const u8, failure: *Failure) Error!void {
    const place = try Place.isolated(arena, transfer, folder);
    const parent = try storage.openFolder(arena, place.parent, failure);
    defer _ = c.close(parent);
    const root = try openChild(parent, place.name, failure);
    defer _ = c.close(root);
    var info: c.struct_stat = undefined;
    if (c.fstat(root, &info) != 0 or info.st_uid != c.getuid() or !storage.isStorage(transfer, &info))
        return failure.refuse("Isolated torrent storage identity changed");
    try storage.protectSource(arena, transfer, place.path, failure);
    const level: Level = .{ .folder = root, .info = &info, .parent = parent, .name = place.name, .above = .{ .path = place.parent } };
    try removeContents(&level, failure);
    if (c.fsync(root) != 0) return failure.refuse("Cannot sync cleaned torrent storage");
    try level.check(failure);
    if (c.unlinkat(parent, place.name, c.AT_REMOVEDIR) != 0) return failure.refuse("Cannot remove isolated torrent storage");
    if (c.fsync(parent) != 0) return failure.refuse("Cannot sync torrent storage removal");
}

/// A folder that is being emptied, and where it is.
const Level = struct {
    folder: c_int,
    info: *const c.struct_stat,
    parent: c_int,
    name: [:0]const u8,
    /// The folder above, or for the storage the path of the one that holds it.
    above: union(enum) { level: *const Level, path: [:0]const u8 },

    /// Refuses unless this folder and all above it, up to "/", are where they were.
    /// An open folder can be moved, and stays open: what is in it is then not ours to
    /// delete any more. Call it last before each removal. Linux has no call that
    /// checks and removes at once, so a move in the moment between can cost one entry.
    fn check(self: *const Level, failure: *Failure) Error!void {
        var level = self;
        while (true) {
            const here = same(level.info, look(level.parent, level.name));
            switch (level.above) {
                .level => |above| {
                    if (!here) return failure.refuse("Cleanup directory was replaced");
                    level = above;
                },
                .path => |path| {
                    if (!here or !isAt(level.parent, path)) return failure.refuse("Isolated torrent storage was replaced");
                    return;
                },
            }
        }
    }

    fn isAt(folder: c_int, path: [:0]const u8) bool {
        var fd: c_int = -1;
        if (rediwm_fs_open_root(path, &fd) != 0) return false;
        defer _ = c.close(fd);
        var found: c.struct_stat = undefined;
        var pinned: c.struct_stat = undefined;
        return c.fstat(fd, &found) == 0 and c.fstat(folder, &pinned) == 0 and
            found.st_dev == pinned.st_dev and found.st_ino == pinned.st_ino;
    }
};

/// Removes what is in a folder. A link goes, and what it names stays.
fn removeContents(level: *const Level, failure: *Failure) Error!void {
    const folder = level.folder;
    const copy = c.dup(folder);
    if (copy < 0) return failure.refuse("Cannot duplicate cleanup descriptor");
    const entries = c.fdopendir(copy) orelse {
        _ = c.close(copy);
        return failure.refuse("Cannot enumerate torrent directory");
    };
    defer _ = c.closedir(entries);
    while (true) {
        std.c._errno().* = 0;
        const entry = c.readdir(entries) orelse {
            if (std.c._errno().* != 0) return failure.refuse("Cannot read torrent directory");
            return;
        };
        const listed = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&entry.*.d_name)), 0);
        if (std.mem.eql(u8, listed, ".") or std.mem.eql(u8, listed, "..")) continue;
        var buffer: [256]u8 = undefined;
        const name = std.fmt.bufPrintSentinel(&buffer, "{s}", .{listed}, 0) catch return failure.refuse("Cannot inspect torrent directory entry");
        const found = look(folder, name);
        if (found != .entry) return failure.refuse("Cannot inspect torrent directory entry");
        if (!isFolder(&found.entry)) {
            try level.check(failure);
            if (c.unlinkat(folder, name, 0) != 0) return failure.refuse("Cannot remove torrent directory entry");
            continue;
        }
        const child = try openChild(folder, name, failure);
        defer _ = c.close(child);
        var opened: c.struct_stat = undefined;
        if (c.fstat(child, &opened) != 0 or !same(&opened, found)) return failure.refuse("Cleanup directory identity changed");
        const below: Level = .{ .folder = child, .info = &opened, .parent = folder, .name = name, .above = .{ .level = level } };
        try removeContents(&below, failure);
        try below.check(failure);
        if (c.unlinkat(folder, name, c.AT_REMOVEDIR) != 0) return failure.refuse("Cannot remove torrent subdirectory");
    }
}

fn isPrivateFolder(info: *const c.struct_stat) bool {
    return isFolder(info) and info.st_uid == c.getuid() and info.st_mode & 0o077 == 0;
}

/// Moves the isolated storage to the home Trash, where it can be restored to
/// `original`. Nothing is copied: a Trash on another file system is refused.
fn trash(arena: Allocator, transfer: *const Transfer, state_dir: []const u8, original: [:0]const u8, failure: *Failure) Error!void {
    const root = try deletion.trashFolder(arena, failure);
    const files_path = try storage.join(arena, root, "files");
    const info_path = try storage.join(arena, root, "info");
    const cannot_create = "Cannot create Trash directory";
    makeParents(try arena.dupeSentinel(u8, root, 0));
    for ([_][:0]const u8{ root, files_path, info_path }) |path| {
        if (c.mkdir(path, 0o700) != 0 and std.posix.errno(@as(c_int, -1)) != .EXIST) return failure.refuse(cannot_create);
        if (storage.existing(path) != .private_folder) return failure.refuse("Unsafe Trash directory");
    }
    if (original[0] != '/') return failure.refuse("Invalid original Trash path");
    const source = try Place.isolated(arena, transfer, original);
    const name = try std.fmt.allocPrintSentinel(arena, "rediwm-{s}", .{transfer.id}, 0);
    const parent = try storage.openFolder(arena, source.parent, failure);
    defer _ = c.close(parent);
    const files = try storage.openFolder(arena, files_path, failure);
    defer _ = c.close(files);
    const info = try storage.openFolder(arena, info_path, failure);
    defer _ = c.close(info);
    const top = try storage.openFolder(arena, root, failure);
    defer _ = c.close(top);

    var opened: [3]c.struct_stat = undefined;
    for ([_]c_int{ files, info, top }, &opened) |fd, *result|
        if (c.fstat(fd, result) != 0) return failure.refuse("Cannot verify Trash directory identities");
    for (&opened) |*folder|
        if (!isPrivateFolder(folder) or folder.st_dev != opened[0].st_dev) return failure.refuse("Unsafe Trash directory identities");

    const here = look(parent, source.name);
    if (here == .unknown) return failure.refuse("Cannot inspect isolated Trash source");
    const there = look(files, name);
    if (there == .unknown) return failure.refuse("Cannot inspect Trash destination");
    if (here == .entry and there == .entry) return failure.refuse("Both isolated source and Trash destination exist");
    // Moved already, if an earlier run stopped after that.
    const identity = if (here == .entry) here else there;
    if (!isStorage(transfer, identity) or identity.entry.st_uid != c.getuid())
        return failure.refuse("Trash directory identity changed");
    if (here == .entry) {
        try storage.verify(arena, transfer, source.path, failure);
        try storage.protectSource(arena, transfer, source.path, failure);
    }
    if (c.fstat(files, &opened[0]) != 0 or opened[0].st_dev != identity.entry.st_dev)
        return failure.refuse("Trash is on another filesystem; refusing unsafe move");

    try describe(arena, info, name, original, failure);
    if (here != .entry) return;
    if (!same(&identity.entry, look(parent, source.name))) return failure.refuse("Isolated Trash source was replaced");
    if (!renameNoReplace(parent, source.name, files, name)) return failure.refuse("Cannot move torrent into Trash");
    if (c.fsync(parent) != 0 or c.fsync(files) != 0) return failure.refuse("Cannot sync Trash move");
    try crashForTest(arena, transfer, state_dir, failure);
}

fn makeParents(path: [:0]u8) void {
    for (path[1..], 1..) |byte, end| {
        if (byte != '/') continue;
        path[end] = 0;
        _ = c.mkdir(path.ptr, 0o700);
        path[end] = '/';
    }
}

/// Writes the Trash's record of where the folder came from, before it is moved.
fn describe(arena: Allocator, info: c_int, name: []const u8, original: []const u8, failure: *Failure) Error!void {
    const file_name = try std.fmt.allocPrintSentinel(arena, "{s}.trashinfo", .{name}, 0);
    const path_line = try std.fmt.allocPrint(arena, "Path={s}\n", .{try escaped(arena, original)});
    const existing = c.openat(info, file_name, c.O_RDONLY | c.O_CLOEXEC | c.O_NOFOLLOW);
    if (existing >= 0) {
        defer _ = c.close(existing);
        var found: c.struct_stat = undefined;
        if (c.fstat(existing, &found) != 0 or found.st_mode & c.S_IFMT != c.S_IFREG or
            found.st_uid != c.getuid() or found.st_size > 4096)
            return failure.refuse("Unsafe existing Trash metadata");
        const contents = try arena.alloc(u8, @intCast(found.st_size));
        var filled: usize = 0;
        while (filled < contents.len) {
            const got = c.read(existing, contents.ptr + filled, contents.len - filled);
            if (got <= 0) return failure.refuse("Cannot read Trash metadata");
            filled += @intCast(got);
        }
        if (std.mem.indexOf(u8, contents, path_line) == null) return failure.refuse("Trash metadata belongs to another path");
        return;
    }
    if (std.posix.errno(@as(c_int, -1)) != .NOENT) return failure.refuse("Cannot inspect Trash metadata");
    var now: c.time_t = c.time(null);
    var local: c.struct_tm = undefined;
    var date: [32]u8 = undefined;
    if (c.localtime_r(&now, &local) == null) return failure.refuse("Cannot create Trash deletion date");
    const date_length = c.strftime(&date, date.len, "%Y-%m-%dT%H:%M:%S", &local);
    if (date_length == 0) return failure.refuse("Cannot create Trash deletion date");
    const text = try std.fmt.allocPrint(arena, "[Trash Info]\n{s}DeletionDate={s}\n", .{ path_line, date[0..date_length] });

    const temporary = try std.fmt.allocPrintSentinel(arena, ".{s}.tmp-{d}", .{ file_name, c.getpid() }, 0);
    const file = c.openat(info, temporary, c.O_WRONLY | c.O_CREAT | c.O_EXCL | c.O_CLOEXEC | c.O_NOFOLLOW, @as(c_uint, 0o600));
    if (file < 0) return failure.refuse("Cannot create Trash metadata");
    var published = false;
    defer if (!published) {
        _ = c.unlinkat(info, temporary, 0);
    };
    {
        defer _ = c.close(file);
        var rest: []const u8 = text;
        while (rest.len > 0) {
            const written = c.write(file, rest.ptr, rest.len);
            if (written <= 0) return failure.refuse("Cannot write Trash metadata");
            rest = rest[@intCast(written)..];
        }
        if (c.fsync(file) != 0) return failure.refuse("Cannot publish Trash metadata");
    }
    if (!renameNoReplace(info, temporary, info, file_name)) return failure.refuse("Cannot publish Trash metadata");
    published = true;
    if (c.fsync(info) != 0) return failure.refuse("Cannot sync Trash metadata");
}

/// As in a URI. Characters outside ASCII stay as they are, if they are UTF-8.
fn escaped(arena: Allocator, path: []const u8) Error![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    while (index < path.len) {
        const byte = path[index];
        const length = std.unicode.utf8ByteSequenceLength(byte) catch 1;
        if (length > 1 and index + length <= path.len and std.unicode.utf8ValidateSlice(path[index..][0..length])) {
            try result.appendSlice(arena, path[index..][0..length]);
            index += length;
            continue;
        }
        switch (byte) {
            'A'...'Z', 'a'...'z', '0'...'9', '-', '.', '_', '~', '/' => try result.append(arena, byte),
            else => try result.print(arena, "%{X:0>2}", .{byte}),
        }
        index += 1;
    }
    return result.items;
}

/// tests/files_torrent_deletion.py stops the helper right after the move, once.
fn crashForTest(arena: Allocator, transfer: *const Transfer, state_dir: []const u8, failure: *Failure) Error!void {
    if (std.c.getenv("REDIWM_TORRENT_TEST_DELETE") == null or
        std.c.getenv("REDIWM_TORRENT_TEST_CRASH_AFTER_TRASH_MOVE") == null) return;
    const marker = try std.fmt.allocPrintSentinel(arena, "{s}/{s}.trash-crash-injected", .{ state_dir, transfer.id }, 0);
    const file = c.open(marker, c.O_WRONLY | c.O_CREAT | c.O_EXCL | c.O_CLOEXEC | c.O_NOFOLLOW, @as(c_uint, 0o600));
    if (file >= 0) {
        _ = c.fsync(file);
        _ = c.close(file);
        c._exit(86);
    }
    if (std.posix.errno(@as(c_int, -1)) != .EXIST) return failure.refuse("Cannot create Trash crash marker");
}

/// `run` on a thread of its own, with a copy of all it needs.
pub const Worker = struct {
    arena: std.heap.ArenaAllocator,
    transfer: Transfer,
    state_dir: []const u8,
    failure: Failure = .{},
    result: Error!void = {},
    done: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,

    pub fn start(gpa: Allocator, transfer: *const Transfer, state_dir: []const u8, failure: *Failure) Error!*Worker {
        const self = try gpa.create(Worker);
        errdefer gpa.destroy(self);
        self.* = .{ .arena = .init(gpa), .transfer = undefined, .state_dir = undefined };
        errdefer self.arena.deinit();
        const arena = self.arena.allocator();
        self.state_dir = try arena.dupe(u8, state_dir);
        self.transfer = .{
            .gpa = arena,
            .id = try arena.dupe(u8, transfer.id),
            .source = try arena.dupe(u8, transfer.source),
            .destination = try arena.dupe(u8, transfer.destination),
            .publication = try arena.dupe(u8, transfer.publication),
            .storage_device = transfer.storage_device,
            .storage_inode = transfer.storage_inode,
            .pending = transfer.pending,
            .published = transfer.published,
            .deletion_mode = transfer.deletion_mode,
            .deletion_phase = transfer.deletion_phase,
            .deletion_probe = transfer.deletion_probe,
        };
        self.thread = std.Thread.spawn(.{}, work, .{self}) catch return failure.refuse("Cannot start torrent cleanup");
        return self;
    }

    fn work(self: *Worker) void {
        self.result = run(self.arena.allocator(), &self.transfer, self.state_dir, &self.failure);
        self.done.store(true, .release);
    }

    pub fn finished(self: *const Worker) bool {
        return self.done.load(.acquire);
    }

    /// Waits for it, and frees it.
    pub fn finish(self: *Worker, gpa: Allocator, failure: *Failure) Error!void {
        self.thread.join();
        const result = self.result;
        failure.* = self.failure;
        self.arena.deinit();
        gpa.destroy(self);
        return result;
    }
};

const testing = std.testing;

test "Trash paths are escaped" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("/a%20b%25\u{e9}%3B/x-._~", try escaped(arena.allocator(), "/a b%\u{e9};/x-._~"));
    try testing.expectEqualStrings("%FFa%C3%0A", try escaped(arena.allocator(), "\xffa\xc3\n"));
}

test "contents go, and what links name stays" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "in/a/b/c");
    try tmp.dir.createDirPath(io, "out/kept");
    try tmp.dir.writeFile(io, .{ .sub_path = "in/a/b/file", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "out/kept/file", .data = "x" });
    for ([_][2][:0]const u8{ .{ "out", "in/link" }, .{ "out/kept/file", "in/a/link" }, .{ "in", "in/a/b/loop" } }) |link|
        try testing.expectEqual(0, c.symlink(try storage.join(a, root, link[0]), try storage.join(a, root, link[1])));
    var failure: Failure = .{};
    const folder = try storage.openFolder(a, try storage.join(a, root, "in"), &failure);
    defer _ = c.close(folder);
    var info: c.struct_stat = undefined;
    try testing.expectEqual(0, c.fstat(folder, &info));
    const parent = try storage.openFolder(a, root, &failure);
    defer _ = c.close(parent);
    try removeContents(&.{ .folder = folder, .info = &info, .parent = parent, .name = "in", .above = .{ .path = root } }, &failure);
    try testing.expectEqual(0, c.unlinkat(parent, "in", c.AT_REMOVEDIR));
    try tmp.dir.access(io, "out/kept/file", .{});
    // It opens a folder in the folder, and nothing by way of a link.
    try testing.expectEqual(0, c.symlink("kept", try storage.join(a, root, "out/link")));
    const out = try storage.openFolder(a, try storage.join(a, root, "out"), &failure);
    defer _ = c.close(out);
    for ([_][:0]const u8{ "link", "..", ".", "kept/file", "gone" }) |name|
        try testing.expectError(error.Refused, openChild(out, name, &failure));
    _ = c.close(try openChild(out, "kept", &failure));
}
