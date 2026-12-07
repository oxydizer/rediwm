//! Read-only archive indexing and extraction. No process cwd changes and no
//! archive-controlled programs. All output walks are relative to an owned dirfd.
const std = @import("std");
const tr = @import("i18n").tr;
const c = @import("c_gfx");
const a = @import("c_archive");
const Allocator = std.mem.Allocator;
pub const Cancel = std.atomic.Value(bool);

/// Optional diagnostics for the archive extraction benchmark.
/// Production extraction passes no metrics and performs no timing calls.
pub const ExtractMetrics = struct {
    header_calls: u64 = 0,
    header_ns: u64 = 0,
    directory_cache_hits: u64 = 0,
    directory_cache_misses: u64 = 0,
    directory_cache_evictions: u64 = 0,
    directory_lookup_ns: u64 = 0,
    directory_components: u64 = 0,
    mkdir_calls: u64 = 0,
    mkdir_existing: u64 = 0,
    directory_open_calls: u64 = 0,
    directory_component_ns: u64 = 0,
    file_create_calls: u64 = 0,
    file_create_ns: u64 = 0,
    chmod_calls: u64 = 0,
    chmod_ns: u64 = 0,
    extracted_bytes: u64 = 0,
};

const benchmarkNowNs = @import("platform").clock.monotonicNs;

fn addElapsed(target: *u64, started: u64) void {
    target.* += benchmarkNowNs() - started;
}

pub fn candidate(path: []const u8) bool {
    for (@import("ui").filename_selection.compound_suffixes) |suffix| {
        if (std.ascii.endsWithIgnoreCase(path, suffix)) return true;
    }
    inline for (.{
        ".zip",
        ".tar",
        ".tgz",
        ".tbz2",
        ".txz",
        ".7z",
        ".iso",
        ".rar",
        ".cbr",
        ".cab",
        ".lha",
        ".lzh",
        ".cpio",
        ".ar",
        ".a",
        ".deb",
        ".xar",
        ".warc",
        ".mtree",
    }) |suffix| {
        if (std.ascii.endsWithIgnoreCase(path, suffix)) return true;
    }
    return false;
}

pub fn message(err: anyerror) []const u8 {
    return switch (err) {
        error.Cancelled => tr("Extraction cancelled"),
        error.EncryptedArchive => tr("Archive requires a password"),
        error.InvalidPassphrase => tr("Incorrect archive password"),
        error.UnsafeArchivePath => tr("Archive contains an unsafe path"),
        error.UnsupportedArchiveEntry => tr("Archive contains unsupported links or special files"),
        error.ArchiveTooLarge => tr("Archive has too many entries"),
        error.InsufficientSpace => tr("Not enough free disk space to safely extract this archive"),
        error.OpenArchiveFailed => tr("Could not open archive"),
        error.InvalidArchive => tr("Archive is corrupt or unsupported"),
        error.WriteFailed => tr("Could not write extracted file (check space and permissions)"),
        error.MemberNotFound => tr("File no longer exists in the archive"),
        else => tr("Could not extract archive"),
    };
}

/// Keep free space available for the rest of the desktop while allowing
/// arbitrarily large extractions when the destination has room.
const min_space_reserve: u64 = 256 * 1024 * 1024;
const max_space_reserve: u64 = 1024 * 1024 * 1024;
const max_archive_entries: usize = 250_000;
const max_archive_path_bytes: usize = 32 * 1024 * 1024;
const metadata_reserve_per_component: u64 = 16 * 1024;

/// Bounds metadata work independently of decompressed payload bytes. Empty
/// files and directory-only archives still consume inodes and filesystem
/// metadata, so the byte budget alone cannot bound their resource use.
const ArchiveEntryBudget = struct {
    entries: usize = 0,
    path_bytes: usize = 0,

    fn account(self: *ArchiveEntryBudget, path_len: usize) !void {
        self.entries = std.math.add(usize, self.entries, 1) catch
            return error.ArchiveTooLarge;
        if (self.entries > max_archive_entries) return error.ArchiveTooLarge;
        self.path_bytes = std.math.add(usize, self.path_bytes, path_len) catch
            return error.ArchiveTooLarge;
        if (self.path_bytes > max_archive_path_bytes) return error.ArchiveTooLarge;
    }
};

pub fn reserveForAvailableBytes(available: u64) u64 {
    return @min(max_space_reserve, @max(min_space_reserve, available / 10));
}

const ExtractionBudget = struct {
    destination_fd: c_int,
    reserve: u64,
    remaining: u64,

    fn init(destination_fd: c_int, test_limit: ?u64) !ExtractionBudget {
        const available = try availableBytes(destination_fd);
        const reserve = reserveForAvailableBytes(available);
        if (available <= reserve) return error.InsufficientSpace;
        return .{
            .destination_fd = destination_fd,
            .reserve = reserve,
            .remaining = @min(available - reserve, test_limit orelse std.math.maxInt(u64)),
        };
    }

    /// Recheck the destination filesystem before every write. This accounts
    /// for unrelated processes consuming space during extraction as well as
    /// our own cumulative decompressed output.
    fn ensure(self: *ExtractionBudget, amount: u64) !void {
        if (amount > self.remaining) return error.InsufficientSpace;
        const available = try availableBytes(self.destination_fd);
        if (available <= self.reserve or amount > available - self.reserve)
            return error.InsufficientSpace;
    }

    fn consume(self: *ExtractionBudget, amount: u64) void {
        std.debug.assert(amount <= self.remaining);
        self.remaining -= amount;
    }
};

fn metadataReservationBytes(path: []const u8) !u64 {
    const separators: u64 = @intCast(std.mem.count(u8, path, "/"));
    const components = std.math.add(u64, separators, 1) catch
        return error.ArchiveTooLarge;
    return std.math.mul(u64, components, metadata_reserve_per_component) catch
        error.ArchiveTooLarge;
}

fn availableBytes(fd: c_int) !u64 {
    var stats: c.struct_statvfs = undefined;
    if (c.fstatvfs(fd, &stats) != 0) return error.DiskSpaceQueryFailed;
    const blocks: u64 = @intCast(stats.f_bavail);
    const fragment_size: u64 = @intCast(if (stats.f_frsize != 0) stats.f_frsize else stats.f_bsize);
    return std.math.mul(u64, blocks, fragment_size) catch std.math.maxInt(u64);
}

fn check(cancel: *const Cancel) !void {
    if (cancel.load(.acquire)) return error.Cancelled;
}

/// Canonical member names never contain absolute paths, '..', or backslashes.
/// Empty names describe the archive root (a common tar './' or ZIP '/' entry).
pub fn normalize(mem: Allocator, raw: []const u8) ![]const u8 {
    if (raw.len > 4095 or (std.mem.startsWith(u8, raw, "/") and !std.mem.eql(u8, raw, "/")) or std.mem.indexOfAny(u8, raw, "\\\x00") != null) return error.UnsafeArchivePath;
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(mem);
    var parts = std.mem.splitScalar(u8, raw, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..") or std.mem.indexOfScalar(u8, part, ':') != null) return error.UnsafeArchivePath;
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (result.items.len > 0) try result.append(mem, '/');
        try result.appendSlice(mem, part);
    }
    return result.toOwnedSlice(mem);
}

const Reader = struct {
    handle: *a.struct_archive,
    input: *Input,
    allocator: Allocator,
    passphrase: ?[:0]u8 = null,
    const Input = struct { fd: c_int, cancel: *const Cancel, buffer: [65536]u8 = undefined };

    fn readCallback(handle: ?*a.struct_archive, data: ?*anyopaque, output: [*c]?*const anyopaque) callconv(.c) isize {
        const input: *Input = @ptrCast(@alignCast(data.?));
        if (input.cancel.load(.acquire)) {
            a.archive_set_error(handle, c.ECANCELED, "Cancelled");
            return -1;
        }
        output[0] = &input.buffer;
        while (true) {
            const got = c.read(input.fd, &input.buffer, input.buffer.len);
            if (got < 0 and std.posix.errno(got) == .INTR) continue;
            return got;
        }
    }
    fn seekCallback(_: ?*a.struct_archive, data: ?*anyopaque, offset: i64, whence: c_int) callconv(.c) i64 {
        const input: *Input = @ptrCast(@alignCast(data.?));
        if (input.cancel.load(.acquire)) return -1;
        return c.lseek(input.fd, offset, whence);
    }
    fn skipCallback(handle: ?*a.struct_archive, data: ?*anyopaque, amount: i64) callconv(.c) i64 {
        const before = seekCallback(handle, data, 0, c.SEEK_CUR);
        if (before < 0) return -1;
        const after = seekCallback(handle, data, amount, c.SEEK_CUR);
        return if (after < 0) -1 else after - before;
    }

    fn open(mem: Allocator, path: []const u8, cancel: *const Cancel) !Reader {
        return openWithPassphrase(mem, path, cancel, null);
    }

    fn openWithPassphrase(
        mem: Allocator,
        path: []const u8,
        cancel: *const Cancel,
        passphrase: ?[]const u8,
    ) !Reader {
        var passphrase_z: ?[:0]u8 = null;
        errdefer if (passphrase_z) |value| {
            std.crypto.secureZero(u8, value);
            mem.free(value);
        };
        if (passphrase) |value| {
            if (value.len == 0 or value.len > 4096 or
                std.mem.indexOfScalar(u8, value, 0) != null)
                return error.InvalidPassphrase;
            passphrase_z = try mem.dupeSentinel(u8, value, 0);
        }
        const handle = a.archive_read_new() orelse return error.OutOfMemory;
        var fd: c_int = -1;
        var input: ?*Input = null;
        errdefer {
            // Keep callback data and its descriptor alive until libarchive
            // has released the reader and can no longer reference either.
            _ = a.archive_read_free(handle);
            if (passphrase_z) |value| {
                std.crypto.secureZero(u8, value);
                mem.free(value);
                passphrase_z = null;
            }
            if (fd >= 0) _ = c.close(fd);
            if (input) |value| mem.destroy(value);
        }
        // Only built-in decoders; do not enable filters that spawn programs.
        _ = a.archive_read_support_filter_none(handle);
        _ = a.archive_read_support_filter_gzip(handle);
        _ = a.archive_read_support_filter_bzip2(handle);
        _ = a.archive_read_support_filter_xz(handle);
        _ = a.archive_read_support_filter_zstd(handle);
        // Enable every format provided by the linked libarchive build.
        // Raw data is deliberately excluded: arbitrary files must not
        // become one-entry archives merely because they can be read.
        _ = a.archive_read_support_format_all(handle);
        const zpath = try mem.dupeSentinel(u8, path, 0);
        defer mem.free(zpath);
        fd = c.open(zpath, c.O_RDONLY | c.O_NONBLOCK | c.O_CLOEXEC);
        if (fd < 0) return error.OpenArchiveFailed;
        var stat: c.struct_stat = undefined;
        if (c.fstat(fd, &stat) != 0 or stat.st_mode & c.S_IFMT != c.S_IFREG) return error.OpenArchiveFailed;
        input = try mem.create(Input);
        input.?.* = .{ .fd = fd, .cancel = cancel };
        _ = a.archive_read_set_callback_data(handle, input.?);
        _ = a.archive_read_set_read_callback(handle, readCallback);
        _ = a.archive_read_set_seek_callback(handle, seekCallback);
        _ = a.archive_read_set_skip_callback(handle, skipCallback);
        if (passphrase_z) |value| {
            if (a.archive_read_add_passphrase(handle, value.ptr) != a.ARCHIVE_OK)
                return error.PassphraseUnsupported;
        }
        const result = a.archive_read_open1(handle);
        try check(cancel);
        if (result != a.ARCHIVE_OK) return error.OpenArchiveFailed;
        return .{ .handle = handle, .input = input.?, .allocator = mem, .passphrase = passphrase_z };
    }
    fn close(self: Reader) void {
        _ = a.archive_read_free(self.handle);
        if (self.passphrase) |value| {
            std.crypto.secureZero(u8, value);
            self.allocator.free(value);
        }
        _ = c.close(self.input.fd);
        self.allocator.destroy(self.input);
    }
    fn next(self: Reader, cancel: *const Cancel) !?*a.struct_archive_entry {
        try check(cancel);
        var entry: ?*a.struct_archive_entry = null;
        const result = a.archive_read_next_header(self.handle, &entry);
        try check(cancel);
        if (result == a.ARCHIVE_EOF) return null;
        if (result != a.ARCHIVE_OK) return if (a.archive_read_has_encrypted_entries(self.handle) > 0) error.EncryptedArchive else error.InvalidArchive;
        return entry orelse error.InvalidArchive;
    }
};

pub const Entry = struct {
    path: []const u8,
    directory: bool,
    link: bool = false,
    bytes: i64 = 0,
    mtime: i64 = 0,
};

pub const Index = struct {
    arena: std.heap.ArenaAllocator,
    entries: []Entry,

    pub fn deinit(self: *Index) void {
        self.arena.deinit();
    }

    pub fn read(mem: Allocator, path: []const u8, cancel: *const Cancel) !Index {
        var arena = std.heap.ArenaAllocator.init(mem);
        errdefer arena.deinit();
        const alloc = arena.allocator();
        const reader = try Reader.open(mem, path, cancel);
        defer reader.close();
        var entries: std.ArrayList(Entry) = .empty;
        var seen: std.StringHashMapUnmanaged(usize) = .empty;
        var entry_budget: ArchiveEntryBudget = .{};
        while (try reader.next(cancel)) |entry| {
            const raw = a.archive_entry_pathname(entry) orelse return error.InvalidArchive;
            const raw_name = std.mem.span(raw);
            try entry_budget.account(raw_name.len);
            const name = try normalize(alloc, raw_name);
            if (name.len == 0) {
                if (a.archive_entry_filetype(entry) != c.S_IFDIR or a.archive_entry_hardlink(entry) != null) return error.UnsupportedArchiveEntry;
                continue;
            }
            var parts = std.mem.splitScalar(u8, name, '/');
            var end: usize = 0;
            while (parts.next()) |part| {
                if (end > 0) end += 1;
                end += part.len;
                const key = name[0..end];
                const directory = end < name.len or a.archive_entry_filetype(entry) == c.S_IFDIR;
                const slot = try seen.getOrPut(alloc, key);
                if (!slot.found_existing) {
                    if (entries.items.len >= max_archive_entries) return error.ArchiveTooLarge;
                    slot.value_ptr.* = entries.items.len;
                    try entries.append(alloc, .{ .path = key, .directory = directory });
                } else if (entries.items[slot.value_ptr.*].directory != directory) return error.InvalidArchive;
                if (end == name.len) {
                    const item = &entries.items[slot.value_ptr.*];
                    item.bytes = @max(0, a.archive_entry_size(entry));
                    item.mtime = a.archive_entry_mtime(entry);
                    item.link = a.archive_entry_filetype(entry) != c.S_IFREG and !directory or a.archive_entry_hardlink(entry) != null;
                }
            }
        }
        return .{ .arena = arena, .entries = try entries.toOwnedSlice(alloc) };
    }
};

pub fn temporary(mem: Allocator, parent: []const u8) ![]u8 {
    const template = try std.fmt.allocPrintSentinel(mem, "{s}/.rediwm-extract-XXXXXX", .{parent}, 0);
    defer mem.free(template);
    if (c.mkdtemp(template) == null)
        return if (std.c._errno().* == c.ENOSPC) error.InsufficientSpace else error.WriteFailed;
    return mem.dupe(u8, template) catch |err| {
        _ = c.rmdir(template);
        return err;
    };
}

fn openDirectory(root: c_int, path: []const u8, metrics: ?*ExtractMetrics) !c_int {
    var fd = c.fcntl(root, c.F_DUPFD_CLOEXEC, @as(c_int, 0));
    if (fd < 0) return if (std.c._errno().* == c.ENOSPC) error.InsufficientSpace else error.WriteFailed;
    errdefer _ = c.close(fd);
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0) continue;
        var buf: [4096]u8 = undefined;
        const name = try std.fmt.bufPrintSentinel(&buf, "{s}", .{part}, 0);
        const component_started = if (metrics != null) benchmarkNowNs() else 0;
        if (metrics) |counters| {
            counters.directory_components += 1;
            counters.mkdir_calls += 1;
        }
        if (c.mkdirat(fd, name, @as(c_uint, 0o700)) != 0) {
            const errno = std.c._errno().*;
            if (errno == c.ENOSPC) return error.InsufficientSpace;
            if (errno != c.EEXIST) return error.WriteFailed;
            if (metrics) |counters| counters.mkdir_existing += 1;
        }
        if (metrics) |counters| counters.directory_open_calls += 1;
        const next = c.openat(fd, name, c.O_RDONLY | c.O_DIRECTORY | c.O_NOFOLLOW | c.O_CLOEXEC);
        if (next < 0) return if (std.c._errno().* == c.ENOSPC) error.InsufficientSpace else error.UnsafeArchivePath;
        if (metrics) |counters| addElapsed(&counters.directory_component_ns, component_started);
        _ = c.close(fd);
        fd = next;
    }
    return fd;
}

const directory_fd_cache_max = 64;

const DirectoryFdCache = struct {
    const Slot = struct {
        path: ?[]u8 = null,
        fd: c_int = -1,
        last_used: u64 = 0,
    };

    allocator: Allocator,
    root: c_int,
    capacity: usize,
    metrics: ?*ExtractMetrics = null,
    clock: u64 = 0,
    slots: [directory_fd_cache_max]Slot = blk: {
        var result: [directory_fd_cache_max]Slot = undefined;
        for (&result) |*slot| slot.* = .{};
        break :blk result;
    },

    fn get(self: *DirectoryFdCache, path: []const u8) !c_int {
        const started = if (self.metrics != null) benchmarkNowNs() else 0;
        for (self.slots[0..self.capacity]) |*slot| {
            if (slot.path) |cached_path| {
                if (!std.mem.eql(u8, cached_path, path)) continue;
                self.clock +%= 1;
                slot.last_used = self.clock;
                if (self.metrics) |metrics| {
                    metrics.directory_cache_hits += 1;
                    addElapsed(&metrics.directory_lookup_ns, started);
                }
                return slot.fd;
            }
        }

        if (self.metrics) |metrics| metrics.directory_cache_misses += 1;
        const next_path = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(next_path);

        var victim: usize = 0;
        var oldest: u64 = std.math.maxInt(u64);
        for (self.slots[0..self.capacity], 0..) |*slot, index| {
            if (slot.path == null) {
                victim = index;
                oldest = 0;
                break;
            }
            if (slot.last_used < oldest) {
                oldest = slot.last_used;
                victim = index;
            }
        }

        const slot = &self.slots[victim];
        if (slot.path) |old_path| {
            _ = c.close(slot.fd);
            self.allocator.free(old_path);
            if (self.metrics) |metrics| metrics.directory_cache_evictions += 1;
        }
        slot.path = null;
        slot.fd = -1;

        const next_fd = try openDirectory(self.root, path, self.metrics);
        errdefer _ = c.close(next_fd);
        self.clock +%= 1;
        slot.path = next_path;
        slot.fd = next_fd;
        slot.last_used = self.clock;
        if (self.metrics) |metrics| addElapsed(&metrics.directory_lookup_ns, started);
        return next_fd;
    }

    fn deinit(self: *DirectoryFdCache) void {
        for (&self.slots) |*slot| {
            if (slot.path) |path| {
                _ = c.close(slot.fd);
                self.allocator.free(path);
                slot.path = null;
                slot.fd = -1;
            }
        }
    }
};

const Links = std.StringHashMapUnmanaged([]const u8);

/// Resolve archive links component by component, including links before '..'.
/// Lexical normalization alone can miss escapes through another symlink.
fn resolveLink(mem: Allocator, links: *const Links, path: []const u8, resolved: *std.ArrayList(u8), followed: *usize) anyerror!void {
    if (path.len == 0 or path.len > 4095 or path[0] == '/' or std.mem.indexOfAny(u8, path, "\\\x00:") != null) return error.UnsafeArchivePath;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (resolved.items.len == 0) return error.UnsafeArchivePath;
            resolved.shrinkRetainingCapacity(std.mem.lastIndexOfScalar(u8, resolved.items, '/') orelse 0);
            continue;
        }
        const parent_len = resolved.items.len;
        if (parent_len > 0) try resolved.append(mem, '/');
        try resolved.appendSlice(mem, part);
        if (resolved.items.len > 4095) return error.UnsafeArchivePath;
        if (links.get(resolved.items)) |target| {
            followed.* += 1;
            if (followed.* > 40) return error.UnsafeArchivePath;
            resolved.shrinkRetainingCapacity(parent_len);
            try resolveLink(mem, links, target, resolved, followed);
        }
    }
}

/// Destination must be a private, newly created staging directory. Publication
/// into the user's folder is handled by the service's no-overwrite transfer path.
pub fn extract(mem: Allocator, path: []const u8, destination: []const u8, member: ?[]const u8, cancel: *const Cancel) !void {
    return extractSelected(mem, path, destination, null, member, cancel, null, null, directory_fd_cache_max, null);
}

/// Extracts an archive with a caller-supplied passphrase. The reader owns and
/// scrubs its private passphrase copy after libarchive has been closed.
pub fn extractWithPassphrase(
    mem: Allocator,
    path: []const u8,
    destination: []const u8,
    member: ?[]const u8,
    passphrase: []const u8,
    cancel: *const Cancel,
) !void {
    return extractSelected(mem, path, destination, null, member, cancel, passphrase, null, directory_fd_cache_max, null);
}

/// Benchmark-only entry point for comparing bounded directory cache sizes.
pub fn extractWithCacheCapacity(
    mem: Allocator,
    path: []const u8,
    destination: []const u8,
    cancel: *const Cancel,
    capacity: usize,
) !void {
    return extractSelected(mem, path, destination, null, null, cancel, null, null, capacity, null);
}

/// Benchmark-only entry point. Normal callers should use extract().
pub fn extractMeasured(
    mem: Allocator,
    path: []const u8,
    destination: []const u8,
    cancel: *const Cancel,
    metrics: *ExtractMetrics,
) !void {
    metrics.* = .{};
    return extractSelected(mem, path, destination, null, null, cancel, null, metrics, directory_fd_cache_max, null);
}

/// Benchmark-only measured extraction with an explicit directory cache size.
pub fn extractMeasuredWithCacheCapacity(
    mem: Allocator,
    path: []const u8,
    destination: []const u8,
    cancel: *const Cancel,
    metrics: *ExtractMetrics,
    capacity: usize,
) !void {
    metrics.* = .{};
    return extractSelected(mem, path, destination, null, null, cancel, null, metrics, capacity, null);
}

/// Extract selected files and directory subtrees into a private staging
/// directory. Member paths remain relative to the archive root. Links and
/// special files inside selected subtrees are rejected.
pub fn extractMembers(mem: Allocator, path: []const u8, destination: []const u8, members: []const []const u8, cancel: *const Cancel) !void {
    if (members.len == 0) return error.MemberNotFound;
    return extractSelected(mem, path, destination, members, null, cancel, null, null, directory_fd_cache_max, null);
}

/// Extracts selected archive members with a caller-supplied passphrase.
pub fn extractMembersWithPassphrase(
    mem: Allocator,
    path: []const u8,
    destination: []const u8,
    members: []const []const u8,
    passphrase: []const u8,
    cancel: *const Cancel,
) !void {
    if (members.len == 0) return error.MemberNotFound;
    return extractSelected(mem, path, destination, members, null, cancel, passphrase, null, directory_fd_cache_max, null);
}


/// Deterministic byte-budget entry point for extraction regression tests.
pub fn extractWithByteBudgetForTesting(
    mem: Allocator,
    path: []const u8,
    destination: []const u8,
    cancel: *const Cancel,
    byte_limit: u64,
) !void {
    return extractSelected(mem, path, destination, null, null, cancel, null, null, directory_fd_cache_max, byte_limit);
}

fn extractSelected(
    mem: Allocator,
    path: []const u8,
    destination: []const u8,
    members: ?[]const []const u8,
    member: ?[]const u8,
    cancel: *const Cancel,
    passphrase: ?[]const u8,
    metrics: ?*ExtractMetrics,
    cache_capacity: usize,
    test_byte_limit: ?u64,
) !void {
    if (cache_capacity == 0 or cache_capacity > directory_fd_cache_max)
        return error.InvalidDirectoryCacheCapacity;
    const reader = try Reader.openWithPassphrase(mem, path, cancel, passphrase);
    defer reader.close();
    const zdest = try mem.dupeSentinel(u8, destination, 0);
    defer mem.free(zdest);
    const root = c.open(zdest, c.O_RDONLY | c.O_DIRECTORY | c.O_NOFOLLOW | c.O_CLOEXEC);
    if (root < 0) return if (std.c._errno().* == c.ENOSPC) error.InsufficientSpace else error.WriteFailed;
    defer _ = c.close(root);
    var budget = try ExtractionBudget.init(root, test_byte_limit);
    var directory_cache = DirectoryFdCache{
        .allocator = mem,
        .root = root,
        .capacity = cache_capacity,
        .metrics = metrics,
    };
    defer directory_cache.deinit();
    var arena = std.heap.ArenaAllocator.init(mem);
    defer arena.deinit();
    const alloc = arena.allocator();
    const selected_indices = if (members) |selected| blk: {
        var indices: std.StringHashMapUnmanaged(usize) = .empty;
        for (selected, 0..) |raw, i| {
            const normalized = try normalize(alloc, raw);
            if (normalized.len == 0) return error.UnsafeArchivePath;
            const slot = try indices.getOrPut(alloc, normalized);
            if (slot.found_existing) return error.InvalidArchive;
            slot.value_ptr.* = i;
        }
        break :blk indices;
    } else null;
    const selected_found = if (members != null) blk: {
        const found = try alloc.alloc(bool, members.?.len);
        @memset(found, false);
        break :blk found;
    } else null;
    var links: Links = .empty;
    var link_bytes: usize = 0;
    var entry_budget: ArchiveEntryBudget = .{};
    var found = false;
    while (true) {
        const header_started = if (metrics != null) benchmarkNowNs() else 0;
        const next_entry = reader.next(cancel) catch |err| {
            if (metrics) |counters| addElapsed(&counters.header_ns, header_started);
            return err;
        };
        if (metrics) |counters| {
            counters.header_calls += 1;
            addElapsed(&counters.header_ns, header_started);
        }
        const entry = next_entry orelse break;
        if (a.archive_entry_is_encrypted(entry) > 0 and passphrase == null)
            return error.EncryptedArchive;
        const raw = a.archive_entry_pathname(entry) orelse return error.InvalidArchive;
        const raw_name = std.mem.span(raw);
        try entry_budget.account(raw_name.len);
        const name = try normalize(mem, raw_name);
        defer mem.free(name);
        if (name.len == 0) {
            if (a.archive_entry_filetype(entry) != c.S_IFDIR or a.archive_entry_hardlink(entry) != null) return error.UnsupportedArchiveEntry;
            continue;
        }
        if (member) |wanted| if (!std.mem.eql(u8, name, wanted)) continue;
        var selected_entry = members == null;
        if (selected_indices) |selected| {
            // Check only slash-delimited ancestors and the complete path.
            // This preserves component boundaries without scanning every
            // selected member for every archive entry.
            for (name, 0..) |byte, index| {
                if (byte != '/') continue;
                if (selected.get(name[0..index])) |selected_index| {
                    selected_found.?[selected_index] = true;
                    selected_entry = true;
                }
            }
            if (selected.get(name)) |selected_index| {
                selected_found.?[selected_index] = true;
                selected_entry = true;
            }
        }
        if (!selected_entry) continue;
        // Account conservatively for inode/directory metadata as well as
        // payload bytes. Repeated path components are intentionally charged
        // again: avoiding underestimation is more important than maximizing
        // throughput for archives with very large numbers of tiny entries.
        const metadata_bytes = try metadataReservationBytes(name);
        try budget.ensure(metadata_bytes);
        budget.consume(metadata_bytes);
        const kind = a.archive_entry_filetype(entry);
        if (members != null and kind != c.S_IFREG and kind != c.S_IFDIR)
            return error.UnsupportedArchiveEntry;
        if (kind == c.S_IFLNK and a.archive_entry_hardlink(entry) == null and member == null) {
            const target = std.mem.span(a.archive_entry_symlink(entry) orelse return error.InvalidArchive);
            link_bytes += name.len + target.len;
            if (links.count() >= 250_000 or link_bytes > 32 * 1024 * 1024) return error.ArchiveTooLarge;
            const slot = try links.getOrPut(alloc, try alloc.dupe(u8, name));
            if (slot.found_existing) return error.InvalidArchive;
            slot.value_ptr.* = try alloc.dupe(u8, target);
            continue;
        }
        if ((kind != c.S_IFREG and kind != c.S_IFDIR) or a.archive_entry_hardlink(entry) != null) return error.UnsupportedArchiveEntry;
        const parent = try directory_cache.get(
            if (kind == c.S_IFDIR) name else std.fs.path.dirname(name) orelse "",
        );
        if (kind == c.S_IFDIR) continue;
        const zname = try mem.dupeSentinel(u8, std.fs.path.basename(name), 0);
        defer mem.free(zname);
        const create_started = if (metrics != null) benchmarkNowNs() else 0;
        if (metrics) |counters| counters.file_create_calls += 1;
        const fd = c.openat(parent, zname, c.O_WRONLY | c.O_CREAT | c.O_EXCL | c.O_NOFOLLOW | c.O_CLOEXEC, @as(c_uint, 0o600));
        if (fd < 0) return if (std.c._errno().* == c.ENOSPC) error.InsufficientSpace else error.WriteFailed;
        if (metrics) |counters| addElapsed(&counters.file_create_ns, create_started);
        defer _ = c.close(fd);
        var buffer: [65536]u8 = undefined;
        while (true) {
            try check(cancel);
            const got = a.archive_read_data(reader.handle, &buffer, buffer.len);
            try check(cancel);
            if (got == 0) break;
            if (got < 0) return if (a.archive_read_has_encrypted_entries(reader.handle) > 0)
                error.InvalidPassphrase
            else
                error.InvalidArchive;
            if (metrics) |counters| counters.extracted_bytes += @intCast(got);
            var offset: usize = 0;
            while (offset < @as(usize, @intCast(got))) {
                try check(cancel);
                const pending: usize = @as(usize, @intCast(got)) - offset;
                try budget.ensure(@intCast(pending));
                const written = c.write(fd, buffer[offset..].ptr, pending);
                if (written < 0) {
                    const errno = std.c._errno().*;
                    if (errno == c.EINTR) continue;
                    if (errno == c.ENOSPC) return error.InsufficientSpace;
                    return error.WriteFailed;
                }
                if (written == 0) return error.WriteFailed;
                budget.consume(@intCast(written));
                offset += @intCast(written);
            }
        }
        // Keep ordinary executable bits, never set-id or archive ownership.
        if (member == null) {
            const chmod_started = if (metrics != null) benchmarkNowNs() else 0;
            if (metrics) |counters| counters.chmod_calls += 1;
            _ = c.fchmod(fd, @intCast(@as(c_uint, @intCast(a.archive_entry_perm(entry) & 0o777)) | 0o600));
            if (metrics) |counters| addElapsed(&counters.chmod_ns, chmod_started);
        }
        found = true;
        if (member != null) break;
    }
    if (member != null and !found) return error.MemberNotFound;
    if (selected_found) |selected| {
        for (selected) |was_found| {
            if (!was_found) return error.MemberNotFound;
        }
    }
    // Finish all file writes before installing links. Never traverse a link to
    // create archive content, and validate the complete graph before publication.
    var resolved: std.ArrayList(u8) = .empty;
    defer resolved.deinit(mem);
    var iterator = links.iterator();
    while (iterator.next()) |link| {
        try check(cancel);
        resolved.clearRetainingCapacity();
        var followed: usize = 0;
        try resolveLink(mem, &links, link.key_ptr.*, &resolved, &followed);
    }
    iterator = links.iterator();
    while (iterator.next()) |link| {
        try check(cancel);
        const parent = try directory_cache.get(std.fs.path.dirname(link.key_ptr.*) orelse "");
        const name = try mem.dupeSentinel(u8, std.fs.path.basename(link.key_ptr.*), 0);
        defer mem.free(name);
        const target = try mem.dupeSentinel(u8, link.value_ptr.*, 0);
        defer mem.free(target);
        if (c.symlinkat(target, parent, name) != 0)
            return if (std.c._errno().* == c.ENOSPC) error.InsufficientSpace else error.WriteFailed;
    }
}


test "archive entry budget bounds empty entries and aggregate pathname bytes" {
    var entries: ArchiveEntryBudget = .{};
    for (0..max_archive_entries) |_| try entries.account(0);
    try std.testing.expectError(error.ArchiveTooLarge, entries.account(0));

    var names: ArchiveEntryBudget = .{};
    try names.account(max_archive_path_bytes);
    try std.testing.expectError(error.ArchiveTooLarge, names.account(1));
}

test "archive metadata reservation accounts for every path component" {
    try std.testing.expectEqual(
        metadata_reserve_per_component,
        try metadataReservationBytes("file.bin"),
    );
    try std.testing.expectEqual(
        metadata_reserve_per_component * 3,
        try metadataReservationBytes("one/two/file.bin"),
    );
}
