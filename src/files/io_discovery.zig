//! Resumable, bounded directory discovery for Files I/O jobs.
const std = @import("std");
const io_thread_guard = @import("io_thread_guard.zig");
const Allocator = std.mem.Allocator;
const c = @import("c_gfx");
const tree = @import("io_tree.zig");
const search_filter = @import("search_filter_predicate.zig");

pub const Record = struct {
    name: []u8,
    kind: tree.EntryKind,
    metadata: tree.Metadata = .{},
    symlink_target: ?[]u8 = null,
    entry_error: bool = false,

    pub fn deinit(self: *Record, allocator: Allocator) void {
        allocator.free(self.name);
        if (self.symlink_target) |target| allocator.free(target);
    }
};

pub const Batch = struct {
    allocator: Allocator,
    records: std.ArrayList(Record) = .empty,
    complete: bool = false,

    pub fn deinit(self: *Batch) void {
        for (self.records.items) |*record| record.deinit(self.allocator);
        self.records.deinit(self.allocator);
        self.* = undefined;
    }
};

/// Entry returned to recursive search. Metadata is collected without
/// following symlinks so thumbnail requests can validate their cache keys.
pub const SearchEntry = struct {
    name: []u8,
    kind: SearchEntryKind,
    metadata: tree.Metadata = .{},
    is_symlink: bool = false,
    /// Rejected entries remain in the raw batch for the scan budget and
    /// possible recursion. The engine drops them before publishing results.
    publish: bool = true,

    pub fn deinit(self: *SearchEntry, allocator: Allocator) void {
        allocator.free(self.name);
    }
};

pub const SearchEntryKind = enum {
    directory,
    other,
    unavailable,
};

pub const SearchBatch = struct {
    allocator: Allocator,
    entries: std.ArrayList(SearchEntry) = .empty,
    complete: bool = false,

    pub fn dropUnpublished(self: *SearchBatch) void {
        var kept: usize = 0;
        for (self.entries.items) |*entry| {
            if (entry.publish) {
                self.entries.items[kept] = entry.*;
                kept += 1;
            } else {
                entry.deinit(self.allocator);
            }
        }
        self.entries.items.len = kept;
    }

    pub fn deinit(self: *SearchBatch) void {
        for (self.entries.items) |*entry| entry.deinit(self.allocator);
        self.entries.deinit(self.allocator);
        self.* = undefined;
    }
};

/// Persistent FD-relative anchor for one discovered source tree.
///
/// The Anchor outlives individual directory cursors. It lets discovery open
/// later BFS entries without retaining a descriptor for every queued folder
/// or reconstructing an absolute path.
pub const Anchor = struct {
    fd: c_int,

    /// Opens the root without following a symlink in its final component.
    pub fn open(path: [:0]const u8) !Anchor {
        io_thread_guard.blocking("Anchor.open");
        const fd = c.open(
            path,
            c.O_RDONLY | c.O_DIRECTORY | c.O_NOFOLLOW | c.O_CLOEXEC,
        );
        if (fd < 0) return error.DirectoryOpenFailed;
        return .{ .fd = fd };
    }

    pub fn deinit(self: *Anchor) void {
        _ = c.close(self.fd);
        self.* = undefined;
    }

    /// Opens a fresh cursor for an entry by resolving its TreeIndex ancestry
    /// from the persistent root FD. Every component is opened with O_NOFOLLOW.
    pub fn openCursorForEntry(
        self: *const Anchor,
        allocator: Allocator,
        index: *const tree.TreeIndex,
        entry_id: tree.EntryId,
    ) !Cursor {
        io_thread_guard.blocking("Anchor.openCursorForEntry");
        const components = try relativeComponents(allocator, index, entry_id);
        defer freeComponents(allocator, components);
        return openCursorAt(self.fd, components);
    }
};

/// The names from a root down to `entry_id`, root excluded, outermost
/// first. In memory only: no filesystem access, so the coordinator can build
/// it and hand the open to a worker.
pub fn relativeComponents(
    allocator: Allocator,
    index: *const tree.TreeIndex,
    entry_id: tree.EntryId,
) ![][:0]u8 {
    var reversed: std.ArrayList([:0]u8) = .empty;
    errdefer {
        for (reversed.items) |name| allocator.free(name);
        reversed.deinit(allocator);
    }
    var current_id = entry_id;
    while (true) {
        const entry = index.getConst(current_id) orelse return error.UnknownEntry;
        if (entry.kind != .directory) return error.EntryNotDirectory;
        if (entry.parent_id) |parent_id| {
            try reversed.append(allocator, try allocator.dupeSentinel(u8, entry.name, 0));
            current_id = parent_id;
        } else {
            if (!index.isRoot(current_id)) return error.EntryOutsideRoot;
            break;
        }
    }
    std.mem.reverse([:0]u8, reversed.items);
    return reversed.toOwnedSlice(allocator);
}

pub fn freeComponents(allocator: Allocator, components: [][:0]u8) void {
    for (components) |name| allocator.free(name);
    allocator.free(components);
}

/// Opens the directory `components` below `anchor_fd`, each step with
/// O_NOFOLLOW. Blocking: runs on a discovery worker.
pub fn openCursorAt(anchor_fd: c_int, components: []const [:0]u8) !Cursor {
    io_thread_guard.blocking("openCursorAt");
    const flags = c.O_RDONLY | c.O_DIRECTORY | c.O_NOFOLLOW | c.O_CLOEXEC;
    var current_fd = c.openat(anchor_fd, ".", flags);
    if (current_fd < 0) return error.DirectoryOpenFailed;
    for (components) |name| {
        const next_fd = c.openat(current_fd, name, flags);
        _ = c.close(current_fd);
        if (next_fd < 0) return error.DirectoryOpenFailed;
        current_fd = next_fd;
    }
    // Takes ownership of the fd, and closes it itself on failure.
    return Cursor.fromOwnedFd(current_fd);
}

pub const Cursor = struct {
    dir: *c.DIR,
    fd: c_int,
    complete: bool = false,

    /// Opens the root without following a symlink in its final component.
    pub fn open(path: [:0]const u8) !Cursor {
        io_thread_guard.blocking("Cursor.open");
        const fd = c.open(path, c.O_RDONLY | c.O_DIRECTORY | c.O_NOFOLLOW | c.O_CLOEXEC);
        if (fd < 0) return error.DirectoryOpenFailed;
        return fromOwnedFd(fd);
    }

    /// Opens a descendant beneath a fixed search root. Every path component
    /// is resolved relative to the preceding directory descriptor and cannot
    /// follow a symlink.
    pub fn openRelative(
        root: [:0]const u8,
        relative_path: []const u8,
    ) !Cursor {
        return openRelativeCancellable(root, relative_path, null);
    }

    /// Cancellable form used by recursive search while resolving a selected
    /// root. Cancellation is checked before opening and between components.
    /// Every component still uses O_NOFOLLOW.
    pub fn openRelativeCancellable(
        root: [:0]const u8,
        relative_path: []const u8,
        cancelled: ?*const std.atomic.Value(bool),
    ) !Cursor {
        io_thread_guard.blocking("Cursor.openRelativeCancellable");
        if (isCancelled(cancelled)) return error.Cancelled;
        const flags = c.O_RDONLY | c.O_DIRECTORY | c.O_NOFOLLOW | c.O_CLOEXEC;
        var current_fd = c.open(root, flags);
        if (current_fd < 0) return error.DirectoryOpenFailed;

        if (relative_path.len == 0) {
            if (isCancelled(cancelled)) {
                _ = c.close(current_fd);
                return error.Cancelled;
            }
            return fromOwnedFd(current_fd);
        }

        var components = std.mem.splitScalar(u8, relative_path, '/');
        while (components.next()) |component| {
            if (isCancelled(cancelled)) {
                _ = c.close(current_fd);
                return error.Cancelled;
            }
            if (component.len == 0 or
                std.mem.eql(u8, component, ".") or
                std.mem.eql(u8, component, ".."))
            {
                _ = c.close(current_fd);
                return error.InvalidRelativePath;
            }

            const name = std.heap.c_allocator.dupeSentinel(u8, component, 0) catch {
                _ = c.close(current_fd);
                return error.OutOfMemory;
            };
            const next_fd = c.openat(current_fd, name, flags);
            std.heap.c_allocator.free(name);
            if (next_fd < 0) {
                _ = c.close(current_fd);
                return error.DirectoryOpenFailed;
            }

            _ = c.close(current_fd);
            current_fd = next_fd;
        }

        if (isCancelled(cancelled)) {
            _ = c.close(current_fd);
            return error.Cancelled;
        }
        return fromOwnedFd(current_fd);
    }

    /// Opens a directory beneath an already-open search root.
    /// Every component is resolved relative to the preceding descriptor and
    /// cannot follow a symlink. The root descriptor remains owned by caller.
    pub fn openRelativeAt(
        root_fd: c_int,
        relative_path: []const u8,
    ) !Cursor {
        return openRelativeAtCancellable(root_fd, relative_path, null);
    }

    /// Cancellable form used when a queued directory path has many
    /// components. The caller retains ownership of root_fd.
    pub fn openRelativeAtCancellable(
        root_fd: c_int,
        relative_path: []const u8,
        cancelled: ?*const std.atomic.Value(bool),
    ) !Cursor {
        io_thread_guard.blocking("openRelativeAtCancellable");
        if (isCancelled(cancelled)) return error.Cancelled;
        const flags = c.O_RDONLY | c.O_DIRECTORY | c.O_NOFOLLOW | c.O_CLOEXEC;
        var current_fd = c.openat(root_fd, ".", flags);
        if (current_fd < 0) return error.DirectoryOpenFailed;

        if (relative_path.len == 0) {
            if (isCancelled(cancelled)) {
                _ = c.close(current_fd);
                return error.Cancelled;
            }
            return fromOwnedFd(current_fd);
        }

        var components = std.mem.splitScalar(u8, relative_path, '/');
        while (components.next()) |component| {
            if (isCancelled(cancelled)) {
                _ = c.close(current_fd);
                return error.Cancelled;
            }
            if (component.len == 0 or
                std.mem.eql(u8, component, ".") or
                std.mem.eql(u8, component, ".."))
            {
                _ = c.close(current_fd);
                return error.InvalidRelativePath;
            }

            const name = std.heap.c_allocator.dupeSentinel(u8, component, 0) catch {
                _ = c.close(current_fd);
                return error.OutOfMemory;
            };
            const next_fd = c.openat(current_fd, name, flags);
            std.heap.c_allocator.free(name);
            if (next_fd < 0) {
                _ = c.close(current_fd);
                return error.DirectoryOpenFailed;
            }

            _ = c.close(current_fd);
            current_fd = next_fd;
        }

        if (isCancelled(cancelled)) {
            _ = c.close(current_fd);
            return error.Cancelled;
        }
        return fromOwnedFd(current_fd);
    }

    /// Opens a discovered child relative to its already-open parent.
    pub fn openAt(parent_fd: c_int, name: [:0]const u8) !Cursor {
        io_thread_guard.blocking("Cursor.openAt");
        const fd = c.openat(
            parent_fd,
            name,
            c.O_RDONLY | c.O_DIRECTORY | c.O_NOFOLLOW | c.O_CLOEXEC,
        );
        if (fd < 0) return error.DirectoryOpenFailed;
        return fromOwnedFd(fd);
    }

    fn fromOwnedFd(fd: c_int) !Cursor {
        const dir = c.fdopendir(fd) orelse {
            _ = c.close(fd);
            return error.DirectoryOpenFailed;
        };
        return .{ .dir = dir, .fd = fd };
    }

    pub fn deinit(self: *Cursor) void {
        _ = c.closedir(self.dir);
        self.* = undefined;
    }

    /// Reads no more than max_entries non-dot entries. The next call resumes
    /// from the same directory stream position.
    pub fn nextBatch(self: *Cursor, allocator: Allocator, max_entries: usize) !Batch {
        io_thread_guard.blocking("Cursor.nextBatch");
        if (max_entries == 0) return error.InvalidBatchSize;
        var batch: Batch = .{ .allocator = allocator, .complete = self.complete };
        errdefer batch.deinit();
        if (self.complete) return batch;

        while (batch.records.items.len < max_entries) {
            std.c._errno().* = 0;
            const entry = c.readdir(self.dir) orelse {
                if (std.c._errno().* != 0) return error.DirectoryReadFailed;
                self.complete = true;
                batch.complete = true;
                break;
            };
            const name_z: [*:0]const u8 = @ptrCast(&entry.*.d_name);
            const name = std.mem.span(name_z);
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;

            try batch.records.ensureUnusedCapacity(allocator, 1);
            batch.records.appendAssumeCapacity(try inspectEntry(allocator, self.fd, name_z));
        }
        return batch;
    }

    /// Reads a bounded batch for recursive name search.
    ///
    /// Unlike nextBatch(), this does not collect symlink targets. It does
    /// collect no-follow metadata for every entry so recursive results retain
    /// the size and modification-time identity required by thumbnail caching.
    ///
    /// Directory classification and metadata inspection use fstatat() with
    /// AT_SYMLINK_NOFOLLOW. A directory is still opened later with openAt(),
    /// which uses O_NOFOLLOW and remains safe against replacement races
    /// between readdir() and traversal.
    pub fn nextSearchBatch(
        self: *Cursor,
        allocator: Allocator,
        max_entries: usize,
        cancelled: *const std.atomic.Value(bool),
    ) !SearchBatch {
        io_thread_guard.blocking("Cursor.nextSearchBatch");
        if (max_entries == 0) return error.InvalidBatchSize;

        var batch: SearchBatch = .{
            .allocator = allocator,
            .complete = self.complete,
        };
        errdefer batch.deinit();
        if (self.complete) return batch;

        while (batch.entries.items.len < max_entries) {
            // A batch is deliberately small, but cancellation should not
            // force a superseded query to finish every remaining stat call.
            if (cancelled.load(.acquire)) break;

            std.c._errno().* = 0;
            const entry = c.readdir(self.dir) orelse {
                if (std.c._errno().* != 0) return error.DirectoryReadFailed;
                self.complete = true;
                batch.complete = true;
                break;
            };

            const name_z: [*:0]const u8 = @ptrCast(&entry.*.d_name);
            const name = std.mem.span(name_z);
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, ".."))
                continue;

            // Stat every result without following symlinks. Recursive
            // results need the same size/mtime identity as normal listings:
            // the thumbnail service uses both to reject stale cache entries.
            var stat: c.struct_stat = undefined;
            const inspected = c.fstatat(
                self.fd,
                name_z,
                &stat,
                c.AT_SYMLINK_NOFOLLOW,
            ) == 0;
            const file_type = if (inspected) stat.st_mode & c.S_IFMT else 0;
            const kind: SearchEntryKind = if (!inspected)
                .unavailable
            else if (file_type == c.S_IFDIR)
                .directory
            else
                .other;

            try batch.entries.ensureUnusedCapacity(allocator, 1);
            batch.entries.appendAssumeCapacity(.{
                .name = try allocator.dupe(u8, name),
                .kind = kind,
                .metadata = if (inspected) .{
                    .size = @intCast(@max(stat.st_size, 0)),
                    .mode = @intCast(stat.st_mode),
                    .device_id = @intCast(stat.st_dev),
                    .inode_id = @intCast(stat.st_ino),
                    .mtime_sec = @intCast(stat.st_mtim.tv_sec),
                    .mtime_nsec = @intCast(stat.st_mtim.tv_nsec),
                    .ctime_sec = @intCast(stat.st_ctim.tv_sec),
                    .ctime_nsec = @intCast(stat.st_ctim.tv_nsec),
                } else .{},
                .is_symlink = inspected and file_type == c.S_IFLNK,
            });
        }

        return batch;
    }

    /// The opt-in path matches names first. Read row identity and predicate
    /// metadata only for possible matches, or to classify an unknown d_type
    /// that could hide a traversable directory. Keep each entry for budgeting
    /// even if it neither matches nor contributes child work.
    pub fn nextFilteredSearchBatch(
        self: *Cursor,
        allocator: Allocator,
        max_entries: usize,
        cancelled: *const std.atomic.Value(bool),
        show_hidden: bool,
        request: search_filter.Request,
    ) !SearchBatch {
        io_thread_guard.blocking("Cursor.nextFilteredSearchBatch");
        if (max_entries == 0) return error.InvalidBatchSize;

        var batch: SearchBatch = .{ .allocator = allocator, .complete = self.complete };
        errdefer batch.deinit();
        if (self.complete) return batch;

        const fold = @import("ui").fold;
        while (batch.entries.items.len < max_entries) {
            if (cancelled.load(.acquire)) break;

            std.c._errno().* = 0;
            const entry = c.readdir(self.dir) orelse {
                if (std.c._errno().* != 0) return error.DirectoryReadFailed;
                self.complete = true;
                batch.complete = true;
                break;
            };

            const name_z: [*:0]const u8 = @ptrCast(&entry.*.d_name);
            const name = std.mem.span(name_z);
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;

            const visible = show_hidden or !std.mem.startsWith(u8, name, ".");
            const dtype = entry.*.d_type;
            const unknown = dtype == c.DT_UNKNOWN;
            const name_matches = visible and fold.contains(name, request.query, .{ .turkish = request.turkish });
            const candidate = name_matches and (!request.criteria.hasSize() or dtype == c.DT_REG or unknown);
            const inspect = candidate or (visible and request.recursive and unknown);
            var stat: c.struct_stat = undefined;
            const inspected = inspect and c.fstatat(self.fd, name_z, &stat, c.AT_SYMLINK_NOFOLLOW) == 0;
            const unavailable = inspect and !inspected;
            const file_type = if (inspected) stat.st_mode & c.S_IFMT else 0;
            const metadata: tree.Metadata = if (inspected) .{
                .size = @intCast(@max(stat.st_size, 0)),
                .mode = @intCast(stat.st_mode),
                .device_id = @intCast(stat.st_dev),
                .inode_id = @intCast(stat.st_ino),
                .mtime_sec = @intCast(stat.st_mtim.tv_sec),
                .mtime_nsec = @intCast(stat.st_mtim.tv_nsec),
                .ctime_sec = @intCast(stat.st_ctim.tv_sec),
                .ctime_nsec = @intCast(stat.st_ctim.tv_nsec),
            } else .{};
            const is_dir = if (inspected) file_type == c.S_IFDIR else dtype == c.DT_DIR;
            try batch.entries.ensureUnusedCapacity(allocator, 1);
            batch.entries.appendAssumeCapacity(.{
                .name = try allocator.dupe(u8, name),
                .kind = if (unavailable) .unavailable else if (is_dir) .directory else .other,
                .metadata = metadata,
                .is_symlink = if (inspected) file_type == c.S_IFLNK else dtype == c.DT_LNK,
                // Failed required stats must reach the UI as partial search.
                .publish = unavailable or (candidate and request.criteria.matches(metadata, file_type == c.S_IFREG)),
            });
        }

        return batch;
    }
};

fn isCancelled(cancelled: ?*const std.atomic.Value(bool)) bool {
    const flag = cancelled orelse return false;
    return flag.load(.acquire);
}

fn inspectEntry(allocator: Allocator, dir_fd: c_int, name_z: [*:0]const u8) !Record {
    var record: Record = .{
        .name = try allocator.dupe(u8, std.mem.span(name_z)),
        .kind = .other,
    };
    errdefer record.deinit(allocator);

    var stat: c.struct_stat = undefined;
    if (c.fstatat(dir_fd, name_z, &stat, c.AT_SYMLINK_NOFOLLOW) != 0) {
        record.entry_error = true;
        return record;
    }

    record.metadata = .{
        .size = @intCast(@max(stat.st_size, 0)),
        .mode = @intCast(stat.st_mode),
        .device_id = @intCast(stat.st_dev),
        .inode_id = @intCast(stat.st_ino),
        .mtime_sec = @intCast(stat.st_mtim.tv_sec),
        .mtime_nsec = @intCast(stat.st_mtim.tv_nsec),
        .ctime_sec = @intCast(stat.st_ctim.tv_sec),
        .ctime_nsec = @intCast(stat.st_ctim.tv_nsec),
    };
    const file_type = stat.st_mode & c.S_IFMT;
    if (file_type == c.S_IFDIR) {
        record.kind = .directory;
    } else if (file_type == c.S_IFREG) {
        record.kind = .regular_file;
    } else if (file_type == c.S_IFLNK) {
        record.kind = .symlink;
        // Linux symlink targets are at most 4095 bytes. A full buffer means
        // the result may be truncated, so do not store it as a valid target.
        var target: [4096]u8 = undefined;
        const count = c.readlinkat(dir_fd, name_z, &target, target.len);
        if (count < 0) {
            record.entry_error = true;
        } else {
            const target_len: usize = @intCast(count);
            if (target_len == target.len) {
                record.entry_error = true;
            } else {
                record.symlink_target = try allocator.dupe(u8, target[0..target_len]);
            }
        }
    }
    return record;
}

test "search batch observes cancellation before reading entries" {
    const allocator = std.testing.allocator;
    var temp: [256]u8 = undefined;
    const template = "/tmp/rediwm_search_cancel_batch_XXXXXX\x00";
    @memcpy(temp[0..template.len], template);
    const root = std.mem.span(c.mkdtemp(@ptrCast(&temp)) orelse
        return error.MkdtempFailed);
    defer _ = c.rmdir(root);

    var cursor = try Cursor.openRelative("/", root[1..]);
    defer cursor.deinit();

    var cancelled = std.atomic.Value(bool).init(true);
    var batch = try cursor.nextSearchBatch(allocator, 16, &cancelled);
    defer batch.deinit();

    try std.testing.expectEqual(@as(usize, 0), batch.entries.items.len);
    try std.testing.expect(!batch.complete);
}
