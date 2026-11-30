//! ZIP archive creation. Runs only on a Files I/O worker.
//!
//! Output is a private file in the destination filesystem. The caller owns
//! the returned path and must publish it without replacement, or unlink it.
//! This module never exposes a partially written archive under its final name.
const std = @import("std");
const c = @import("c.zig").api;
const a = @import("c_archive");
const archive = @import("archive.zig");

const Allocator = std.mem.Allocator;
const max_depth = 128;

pub const Compression = enum {
    store,
    fast,
    normal,
    best,

    fn level(self: Compression) [:0]const u8 {
        return switch (self) {
            .store => "0",
            .fast => "1",
            .normal => "6",
            .best => "9",
        };
    }
};

/// Readable from the coordinator while a worker writes the archive.
/// Counters measure source bytes, not compressed output bytes.
pub const Progress = struct {
    bytes_processed: std.atomic.Value(u64) = .init(0),
    entries_completed: std.atomic.Value(u64) = .init(0),
};

fn check(cancel: *const archive.Cancel) !void {
    if (cancel.load(.acquire)) return error.Cancelled;
}

fn validateName(name: []const u8) !void {
    if (name.len == 0 or name.len > 255 or
        std.mem.eql(u8, name, ".") or
        std.mem.eql(u8, name, "..") or
        std.mem.indexOfAny(u8, name, "\\\x00:") != null or
        !std.unicode.utf8ValidateSlice(name))
    {
        return error.InvalidArchiveMemberName;
    }
}

fn sameIdentity(left: c.struct_stat, right: c.struct_stat) bool {
    return left.st_dev == right.st_dev and
        left.st_ino == right.st_ino and
        (left.st_mode & c.S_IFMT) == (right.st_mode & c.S_IFMT);
}

fn sameVersion(left: c.struct_stat, right: c.struct_stat) bool {
    return sameIdentity(left, right) and
        left.st_size == right.st_size and
        left.st_mtim.tv_sec == right.st_mtim.tv_sec and
        left.st_ctim.tv_sec == right.st_ctim.tv_sec and
        left.st_mtim.tv_nsec == right.st_mtim.tv_nsec and
        left.st_ctim.tv_nsec == right.st_ctim.tv_nsec;
}

fn directoryContains(
    allocator: Allocator,
    directory_fd: c_int,
    destination: c.struct_stat,
    cancel: *const archive.Cancel,
    depth: usize,
) !bool {
    if (depth >= max_depth) return error.ArchiveTooDeep;
    try check(cancel);

    var current: c.struct_stat = undefined;
    if (c.fstat(directory_fd, &current) != 0) return error.StatFailed;
    if (sameIdentity(current, destination)) return true;

    const parent_fd = c.openat(
        directory_fd,
        "..",
        c.O_RDONLY | c.O_DIRECTORY | c.O_NOFOLLOW | c.O_CLOEXEC,
    );
    if (parent_fd < 0) return error.OpenDirectoryFailed;
    defer _ = c.close(parent_fd);

    var parent: c.struct_stat = undefined;
    if (c.fstat(parent_fd, &parent) != 0) return error.StatFailed;
    if (sameIdentity(current, parent)) return false;
    return directoryContains(allocator, parent_fd, destination, cancel, depth + 1);
}

fn writeData(
    writer: *a.struct_archive,
    fd: c_int,
    initial: c.struct_stat,
    cancel: *const archive.Cancel,
    progress: ?*Progress,
) !void {
    var buffer: [65536]u8 = undefined;
    var total: u64 = 0;

    while (true) {
        try check(cancel);
        const count = c.read(fd, &buffer, buffer.len);
        if (count < 0) {
            if (std.posix.errno(count) == .INTR) continue;
            return error.ReadSourceFailed;
        }
        if (count == 0) break;

        const size: usize = @intCast(count);
        var written: usize = 0;
        while (written < size) {
            try check(cancel);
            const result = a.archive_write_data(
                writer,
                buffer[written..size].ptr,
                size - written,
            );
            if (result <= 0) return error.WriteFailed;
            written += @intCast(result);
        }
        total += @intCast(size);
        if (progress) |p| _ = p.bytes_processed.fetchAdd(
            @intCast(size),
            .release,
        );
    }

    var final: c.struct_stat = undefined;
    if (c.fstat(fd, &final) != 0) return error.StatFailed;
    if (!sameVersion(initial, final) or
        initial.st_size < 0 or
        total != @as(u64, @intCast(initial.st_size)))
    {
        return error.SourceChanged;
    }
}

fn writeNode(
    allocator: Allocator,
    writer: *a.struct_archive,
    parent_fd: c_int,
    name: []const u8,
    member: []const u8,
    cancel: *const archive.Cancel,
    progress: ?*Progress,
    depth: usize,
) !void {
    try check(cancel);
    if (depth >= max_depth) return error.ArchiveTooDeep;
    try validateName(name);
    if (member.len > 4095) return error.InvalidArchiveMemberName;

    const name_z = try allocator.dupeSentinel(u8, name, 0);
    defer allocator.free(name_z);

    var stat: c.struct_stat = undefined;
    if (c.fstatat(parent_fd, name_z, &stat, c.AT_SYMLINK_NOFOLLOW) != 0)
        return error.StatFailed;

    const kind = stat.st_mode & c.S_IFMT;
    if (kind != c.S_IFREG and kind != c.S_IFDIR and kind != c.S_IFLNK)
        return error.UnsupportedArchiveEntry;

    const member_z = if (kind == c.S_IFDIR)
        try std.fmt.allocPrintSentinel(allocator, "{s}/", .{member}, 0)
    else
        try allocator.dupeSentinel(u8, member, 0);
    defer allocator.free(member_z);

    var source_fd: c_int = -1;
    if (kind != c.S_IFLNK) {
        source_fd = c.openat(
            parent_fd,
            name_z,
            c.O_RDONLY | c.O_NOFOLLOW | c.O_CLOEXEC |
                (if (kind == c.S_IFDIR) c.O_DIRECTORY else c.O_NONBLOCK),
        );
        if (source_fd < 0) return error.OpenSourceFailed;
    }
    defer {
        if (source_fd >= 0) _ = c.close(source_fd);
    }

    if (source_fd >= 0) {
        var opened: c.struct_stat = undefined;
        if (c.fstat(source_fd, &opened) != 0) return error.StatFailed;
        if (!sameVersion(stat, opened)) return error.SourceChanged;
        stat = opened;
    }

    const entry = a.archive_entry_new() orelse return error.OutOfMemory;
    defer a.archive_entry_free(entry);

    a.archive_entry_set_pathname(entry, member_z);
    a.archive_entry_set_filetype(entry, kind);
    a.archive_entry_set_perm(entry, stat.st_mode & 0o7777);
    a.archive_entry_set_mtime(entry, stat.st_mtim.tv_sec, stat.st_mtim.tv_nsec);
    a.archive_entry_set_size(entry, if (kind == c.S_IFREG)
        stat.st_size
    else
        0);

    if (kind == c.S_IFREG and stat.st_size < 0)
        return error.InvalidFileSize;

    if (kind == c.S_IFLNK) {
        var target: [4096]u8 = undefined;
        const count = c.readlinkat(parent_fd, name_z, &target, target.len);
        if (count <= 0 or count >= target.len)
            return error.ReadLinkFailed;
        const target_z = try allocator.dupeSentinel(
            u8,
            target[0..@intCast(count)],
            0,
        );
        defer allocator.free(target_z);

        var current: c.struct_stat = undefined;
        if (c.fstatat(parent_fd, name_z, &current, c.AT_SYMLINK_NOFOLLOW) != 0)
            return error.StatFailed;
        if (!sameVersion(stat, current)) return error.SourceChanged;

        a.archive_entry_set_symlink(entry, target_z);
        if (a.archive_write_header(writer, entry) != a.ARCHIVE_OK)
            return error.WriteFailed;
    } else {
        if (a.archive_write_header(writer, entry) != a.ARCHIVE_OK)
            return error.WriteFailed;

        if (kind == c.S_IFREG) {
            try writeData(writer, source_fd, stat, cancel, progress);
        }
    }

    if (a.archive_write_finish_entry(writer) != a.ARCHIVE_OK)
        return error.WriteFailed;
    if (progress) |p| _ = p.entries_completed.fetchAdd(1, .release);

    if (kind != c.S_IFDIR) return;

    const iterator_fd = c.fcntl(
        source_fd,
        c.F_DUPFD_CLOEXEC,
        @as(c_int, 0),
    );
    if (iterator_fd < 0) return error.OpenDirectoryFailed;
    const dir = c.fdopendir(iterator_fd) orelse {
        _ = c.close(iterator_fd);
        return error.OpenDirectoryFailed;
    };
    defer _ = c.closedir(dir);

    while (true) {
        try check(cancel);
        std.c._errno().* = 0;
        const child = c.readdir(dir) orelse {
            if (std.c._errno().* != 0) return error.ReadDirectoryFailed;
            break;
        };
        const child_name = std.mem.span(
            @as([*:0]const u8, @ptrCast(&child.*.d_name)),
        );
        if (std.mem.eql(u8, child_name, ".") or
            std.mem.eql(u8, child_name, "..")) continue;

        const child_member = try std.fmt.allocPrint(
            allocator,
            "{s}/{s}",
            .{ member, child_name },
        );
        defer allocator.free(child_member);
        try writeNode(
            allocator,
            writer,
            source_fd,
            child_name,
            child_member,
            cancel,
            progress,
            depth + 1,
        );
    }
}

fn destinationInsideSource(
    source: []const u8,
    destination_parent: []const u8,
) bool {
    return std.mem.eql(u8, source, destination_parent) or
        (destination_parent.len > source.len and
            std.mem.startsWith(u8, destination_parent, source) and
            destination_parent[source.len] == '/');
}

/// Creates a complete ZIP under a private temporary name.
///
/// `sources` contains absolute paths. Each root is stored using its basename;
/// nested paths retain their structure. The destination must not be inside a
/// selected directory. A successful caller owns the path and must unlink it
/// unless publication succeeds.
///
/// This function performs blocking I/O and must never run on the UI thread.
pub fn createTemporary(
    allocator: Allocator,
    destination_parent: []const u8,
    sources: []const []const u8,
    compression: Compression,
    cancel: *const archive.Cancel,
    progress: ?*Progress,
) ![]u8 {
    if (!std.fs.path.isAbsolute(destination_parent) or sources.len == 0 or
        std.mem.indexOfScalar(u8, destination_parent, 0) != null)
        return error.InvalidArchiveInput;

    var names: std.StringHashMapUnmanaged(void) = .empty;
    defer names.deinit(allocator);
    for (sources) |source| {
        if (!std.fs.path.isAbsolute(source) or
            std.mem.indexOfScalar(u8, source, 0) != null)
            return error.InvalidArchiveInput;
        const name = std.fs.path.basename(source);
        try validateName(name);
        const slot = try names.getOrPut(allocator, name);
        if (slot.found_existing) return error.DuplicateArchiveMember;
        slot.value_ptr.* = {};
        if (destinationInsideSource(source, destination_parent))
            return error.ArchiveDestinationInsideSource;
    }
    try check(cancel);

    const destination_z = try allocator.dupeSentinel(
        u8,
        destination_parent,
        0,
    );
    defer allocator.free(destination_z);
    const destination_fd = c.open(
        destination_z,
        c.O_RDONLY | c.O_DIRECTORY | c.O_CLOEXEC,
    );
    if (destination_fd < 0) return error.OpenDestinationFailed;
    defer _ = c.close(destination_fd);
    var destination_stat: c.struct_stat = undefined;
    if (c.fstat(destination_fd, &destination_stat) != 0)
        return error.StatFailed;

    // Check actual directory identities, not only lexical path prefixes.
    // This also catches alternative spellings reached through symlinks.
    for (sources) |source| {
        const source_z = try allocator.dupeSentinel(u8, source, 0);
        defer allocator.free(source_z);
        var stat: c.struct_stat = undefined;
        if (c.lstat(source_z, &stat) != 0) return error.StatFailed;
        if ((stat.st_mode & c.S_IFMT) != c.S_IFDIR) continue;
        const source_fd = c.open(
            source_z,
            c.O_RDONLY | c.O_DIRECTORY | c.O_NOFOLLOW | c.O_CLOEXEC,
        );
        if (source_fd < 0) return error.OpenSourceFailed;
        defer _ = c.close(source_fd);
        if (try directoryContains(
            allocator,
            destination_fd,
            blk: {
                var source_stat: c.struct_stat = undefined;
                if (c.fstat(source_fd, &source_stat) != 0)
                    return error.StatFailed;
                break :blk source_stat;
            },
            cancel,
            0,
        )) return error.ArchiveDestinationInsideSource;
    }

    const temp = try std.fmt.allocPrintSentinel(
        allocator,
        "{s}/.rediwm-create-XXXXXX",
        .{destination_parent},
        0,
    );
    defer allocator.free(temp);

    const fd = c.mkstemp(temp);
    if (fd < 0) return error.WriteFailed;
    errdefer _ = c.unlink(temp);
    defer _ = c.close(fd);

    const writer = a.archive_write_new() orelse return error.OutOfMemory;
    defer _ = a.archive_write_free(writer);

    if (a.archive_write_set_format_zip(writer) != a.ARCHIVE_OK or
        a.archive_write_set_format_option(
            writer,
            "zip",
            "compression-level",
            compression.level(),
        ) != a.ARCHIVE_OK)
    {
        return error.WriteFailed;
    }
    if (a.archive_write_open_fd(writer, fd) != a.ARCHIVE_OK)
        return error.WriteFailed;

    for (sources) |source| {
        try check(cancel);
        const parent = std.fs.path.dirname(source) orelse
            return error.InvalidArchiveInput;
        const parent_z = try allocator.dupeSentinel(u8, parent, 0);
        defer allocator.free(parent_z);

        const parent_fd = c.open(
            parent_z,
            c.O_RDONLY | c.O_DIRECTORY | c.O_CLOEXEC,
        );
        if (parent_fd < 0) return error.OpenSourceFailed;
        defer _ = c.close(parent_fd);

        const name = std.fs.path.basename(source);
        try writeNode(
            allocator,
            writer,
            parent_fd,
            name,
            name,
            cancel,
            progress,
            0,
        );
    }

    try check(cancel);
    if (a.archive_write_close(writer) != a.ARCHIVE_OK)
        return error.WriteFailed;

    if (c.fsync(fd) != 0) return error.WriteFailed;
    try check(cancel);

    return allocator.dupe(u8, temp);
}
