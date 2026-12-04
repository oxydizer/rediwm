//! ZIP archive creation. Runs only on a Files I/O worker.
//!
//! Output is a private file in the destination filesystem. The caller owns
//! the returned path and must publish it without replacement, or unlink it.
//! This module never exposes a partially written archive under its final name.
const std = @import("std");
const c = @import("c.zig").api;
const a = @import("c_archive");
const archive = @import("archive.zig");
const io_thread_guard = @import("io_thread_guard.zig");

const Allocator = std.mem.Allocator;
const max_depth = 128;
const Links = std.StringHashMapUnmanaged([]const u8);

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

pub const Format = enum {
    zip,
    tar_gz,

    pub fn extension(self: Format) []const u8 {
        return switch (self) {
            .zip => ".zip",
            .tar_gz => ".tar.gz",
        };
    }
};

/// A request for one archive that owns its strings: what the Service queues and
/// what the Manager keeps for the worker.
pub const Request = struct {
    destination: []u8,
    final_name: []u8,
    sources: [][]u8,
    compression: Compression,
    format: Format = .zip,
    passphrase: ?[]u8 = null,

    /// Wipes the passphrase before freeing it.
    pub fn deinit(self: *Request, allocator: std.mem.Allocator) void {
        allocator.free(self.destination);
        allocator.free(self.final_name);
        for (self.sources) |source| allocator.free(source);
        allocator.free(self.sources);
        if (self.passphrase) |value| {
            std.crypto.secureZero(u8, value);
            allocator.free(value);
        }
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
        std.mem.indexOfAny(u8, name, "/\\\x00:") != null or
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
    return directoryContains(parent_fd, destination, cancel, depth + 1);
}

// Match archive.zig's extraction-side link resolution rules.
// Targets are interpreted relative to the directory containing the link.
fn resolveLink(
    allocator: Allocator,
    links: *const Links,
    path: []const u8,
    resolved: *std.ArrayList(u8),
    followed: *usize,
) anyerror!void {
    if (path.len == 0 or path.len > 4095 or path[0] == '/' or
        std.mem.indexOfAny(u8, path, "\\\x00:") != null)
        return error.UnsafeArchivePath;

    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (resolved.items.len == 0) return error.UnsafeArchivePath;
            resolved.shrinkRetainingCapacity(
                std.mem.lastIndexOfScalar(u8, resolved.items, '/') orelse 0,
            );
            continue;
        }

        const parent_len = resolved.items.len;
        if (parent_len > 0) try resolved.append(allocator, '/');
        try resolved.appendSlice(allocator, part);
        if (resolved.items.len > 4095) return error.UnsafeArchivePath;

        if (links.get(resolved.items)) |target| {
            followed.* += 1;
            if (followed.* > 40) return error.UnsafeArchivePath;
            resolved.shrinkRetainingCapacity(parent_len);
            try resolveLink(allocator, links, target, resolved, followed);
        }
    }
}

fn validateLinks(
    allocator: Allocator,
    links: *const Links,
    cancel: *const archive.Cancel,
) !void {
    var resolved: std.ArrayList(u8) = .empty;
    defer resolved.deinit(allocator);

    var iterator = links.iterator();
    while (iterator.next()) |link| {
        try check(cancel);
        resolved.clearRetainingCapacity();
        var followed: usize = 0;
        try resolveLink(
            allocator,
            links,
            link.key_ptr.*,
            &resolved,
            &followed,
        );
    }
}

fn writeData(
    writer: *a.struct_archive,
    fd: c_int,
    initial: c.struct_stat,
    cancel: *const archive.Cancel,
    progress: ?*Progress,
) !void {
    if (initial.st_size < 0) return error.InvalidFileSize;
    const expected: u64 = @intCast(initial.st_size);
    var buffer: [65536]u8 = undefined;
    var total: u64 = 0;

    // Never read beyond the size advertised in the ZIP entry header.
    while (total < expected) {
        try check(cancel);
        const remaining: usize = @intCast(@min(
            expected - total,
            @as(u64, buffer.len),
        ));
        const count = c.read(fd, &buffer, remaining);
        if (count < 0) {
            if (std.posix.errno(count) == .INTR) continue;
            return error.ReadSourceFailed;
        }
        if (count == 0) return error.SourceChanged;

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
        if (progress) |counters| _ = counters.bytes_processed.fetchAdd(
            @intCast(size),
            .release,
        );
    }

    var final: c.struct_stat = undefined;
    if (c.fstat(fd, &final) != 0) return error.StatFailed;
    if (!sameVersion(initial, final) or total != expected) {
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
    staged_file: c.struct_stat,
    links: *Links,
    link_allocator: Allocator,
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
    if (sameIdentity(stat, staged_file))
        return error.ArchiveIncludesOwnOutput;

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
    a.archive_entry_set_filetype(entry, @intCast(kind));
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

        const link_slot = try links.getOrPut(
            link_allocator,
            try link_allocator.dupe(u8, member),
        );
        if (link_slot.found_existing) return error.DuplicateArchiveMember;
        link_slot.value_ptr.* = try link_allocator.dupe(
            u8,
            target[0..@intCast(count)],
        );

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
    if (progress) |counters| _ = counters.entries_completed.fetchAdd(1, .release);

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
            staged_file,
            links,
            link_allocator,
        );
    }

    // Detect additions, removals and metadata changes during traversal.
    // Such a directory cannot be represented as a consistent snapshot.
    var final_directory: c.struct_stat = undefined;
    if (c.fstat(source_fd, &final_directory) != 0)
        return error.StatFailed;
    if (!sameVersion(stat, final_directory))
        return error.SourceChanged;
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

/// Creates a complete archive under a private temporary name.
///
/// `sources` contains absolute paths. Each root is stored using its basename;
/// nested paths retain their structure. The destination must not be inside a
/// selected directory. A successful caller owns the path and must unlink it
/// unless publication succeeds.
///
/// This function performs blocking I/O and must never run on the UI thread.
pub fn createTemporaryFormat(
    allocator: Allocator,
    destination_parent: []const u8,
    sources: []const []const u8,
    format: Format,
    compression: Compression,
    cancel: *const archive.Cancel,
    progress: ?*Progress,
) ![]u8 {
    return createTemporaryFormatWithPassphrase(
        allocator,
        destination_parent,
        sources,
        format,
        compression,
        null,
        cancel,
        progress,
    );
}

/// Creates an archive with optional WinZip AES-256 encryption. TAR.GZ has no
/// standard password-encryption layer and rejects a supplied passphrase.
pub fn createTemporaryFormatWithPassphrase(
    allocator: Allocator,
    destination_parent: []const u8,
    sources: []const []const u8,
    format: Format,
    compression: Compression,
    passphrase: ?[]const u8,
    cancel: *const archive.Cancel,
    progress: ?*Progress,
) ![]u8 {
    io_thread_guard.blocking("archive_create.createTemporary");
    if (!std.fs.path.isAbsolute(destination_parent) or sources.len == 0 or
        std.mem.indexOfScalar(u8, destination_parent, 0) != null)
        return error.InvalidArchiveInput;
    if (passphrase) |value| {
        if (format != .zip) return error.PasswordProtectionUnsupported;
        if (value.len == 0 or value.len > 4096 or
            std.mem.indexOfScalar(u8, value, 0) != null)
            return error.InvalidPassphrase;
    }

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

    var staged_file: c.struct_stat = undefined;
    if (c.fstat(fd, &staged_file) != 0) return error.StatFailed;

    var link_arena = std.heap.ArenaAllocator.init(allocator);
    defer link_arena.deinit();
    const link_allocator = link_arena.allocator();
    var links: Links = .empty;

    var passphrase_z: ?[:0]u8 = null;
    defer if (passphrase_z) |value| {
        std.crypto.secureZero(u8, value);
        allocator.free(value);
    };
    if (passphrase) |value| {
        passphrase_z = try allocator.dupeSentinel(u8, value, 0);
    }

    const writer = a.archive_write_new() orelse return error.OutOfMemory;
    defer _ = a.archive_write_free(writer);

    switch (format) {
        .zip => {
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
            if (passphrase_z) |value| {
                if (a.archive_write_set_options(writer, "zip:experimental") != a.ARCHIVE_OK or
                    a.archive_write_set_options(writer, "zip:encryption=aes256") != a.ARCHIVE_OK or
                    a.archive_write_set_passphrase(writer, value.ptr) != a.ARCHIVE_OK)
                {
                    return error.EncryptionUnavailable;
                }
            }
        },
        .tar_gz => {
            if (passphrase_z != null) return error.PasswordProtectionUnsupported;
            if (a.archive_write_set_format_pax_restricted(writer) != a.ARCHIVE_OK or
                a.archive_write_add_filter_gzip(writer) != a.ARCHIVE_OK or
                a.archive_write_set_filter_option(
                    writer,
                    "gzip",
                    "compression-level",
                    compression.level(),
                ) != a.ARCHIVE_OK)
            {
                return error.WriteFailed;
            }
        },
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
            staged_file,
            &links,
            link_allocator,
        );
    }

    // A chain may become unsafe only when all symbolic links are considered.
    try validateLinks(link_allocator, &links, cancel);
    try check(cancel);
    if (a.archive_write_close(writer) != a.ARCHIVE_OK)
        return error.WriteFailed;

    if (c.fsync(fd) != 0) return error.WriteFailed;
    try check(cancel);

    return allocator.dupe(u8, temp);
}

/// Backwards-compatible ZIP creation entry point.
pub fn createTemporary(
    allocator: Allocator,
    destination_parent: []const u8,
    sources: []const []const u8,
    compression: Compression,
    cancel: *const archive.Cancel,
    progress: ?*Progress,
) ![]u8 {
    return createTemporaryFormat(
        allocator,
        destination_parent,
        sources,
        .zip,
        compression,
        cancel,
        progress,
    );
}
