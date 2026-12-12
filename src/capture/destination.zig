//! Capture destinations shared by screenshots and screen recordings: the
//! XDG user directory with its `Screenshots`/`Recordings` subdirectory, one
//! local-time filename policy, and collision-safe destination allocation.
//! Nothing here touches a compositor — callers pass their environment and
//! I/O and own the returned paths — so both capture types name and reserve
//! their destinations through the same code and never drift.
const std = @import("std");
const platform = @import("platform");
const c = @import("c");

/// The longest destination path built or accepted here, matching the paths
/// `screenshot/save.zig` writes and the IPC screenshot command allows.
pub const max_path = 4096;
/// Collision suffixes run `-001` … `-999` before the extension.
pub const max_suffix = 999;
/// `Recording-YYYY-MM-DD_HH-MM-SS.mp4` (33) plus suffix headroom: long
/// enough that a directory fitting beside it fits every candidate of it.
const name_headroom = 64;
/// `YYYY-MM-DD_HH-MM-SS`.
const timestamp_len = "0000-00-00_00-00-00".len;

pub const Kind = struct {
    /// The `user-dirs.dirs` entry naming the parent directory.
    key: []const u8,
    /// Used when the entry is missing or invalid.
    fallback: []const u8,
    /// Created under the parent directory.
    subdirectory: []const u8,
    prefix: []const u8,
    extension: []const u8,
};

pub const screenshot = Kind{
    .key = "XDG_PICTURES_DIR",
    .fallback = "Pictures",
    .subdirectory = "Screenshots",
    .prefix = "Screenshot-",
    .extension = ".png",
};

pub const recording = Kind{
    .key = "XDG_VIDEOS_DIR",
    .fallback = "Videos",
    .subdirectory = "Recordings",
    .prefix = "Recording-",
    .extension = ".mp4",
};

pub const Error = error{
    NoHomeDirectory,
    OutOfMemory,
    NameTooLong,
} || std.Io.Dir.CreateDirPathError;

/// Local calendar fields of a wall-clock instant. The numbers come back raw
/// from libc `localtime_r` (`/etc/localtime`, `TZ`); no locale formats them.
pub const Civil = struct {
    year: i32,
    month: u8,
    day: u8,
    hour: u8,
    minute: u8,
    second: u8,
};

pub fn localFields(epoch_sec: i64) Civil {
    var raw: c.time_t = epoch_sec;
    var tm: c.struct_tm = std.mem.zeroes(c.struct_tm);
    // POSIX: localtime_r cannot fail on a valid pointer; a sandbox that
    // refuses it anyway gets the epoch instead of a panic.
    if (c.localtime_r(&raw, &tm) == null)
        return .{ .year = 1970, .month = 1, .day = 1, .hour = 0, .minute = 0, .second = 0 };
    return .{
        .year = @as(i32, @intCast(tm.tm_year)) + 1900,
        .month = @intCast(tm.tm_mon + 1),
        .day = @intCast(tm.tm_mday),
        .hour = @intCast(tm.tm_hour),
        .minute = @intCast(tm.tm_min),
        .second = @intCast(tm.tm_sec),
    };
}

/// `YYYY-MM-DD_HH-MM-SS`: local time, zero-padded, never Unix timestamps.
/// The buffer must be at least `timestamp_len` bytes.
pub fn formatTimestamp(fields: Civil, buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}_{d:0>2}-{d:0>2}-{d:0>2}", .{
        @as(u32, @intCast(@max(0, fields.year))), fields.month, fields.day, fields.hour, fields.minute, fields.second,
    }) catch unreachable;
}

/// The default capture filename for `kind` at local calendar `fields`.
pub fn baseName(kind: Kind, fields: Civil, buf: []u8) error{NameTooLong}![]const u8 {
    var stamp: [timestamp_len]u8 = undefined;
    const timestamp = formatTimestamp(fields, &stamp);
    return std.fmt.bufPrint(buf, "{s}{s}{s}", .{ kind.prefix, timestamp, kind.extension }) catch error.NameTooLong;
}

/// The destination directory for `kind`, created if missing: the XDG user
/// directory — or `$HOME/<fallback>` when the entry is missing or invalid —
/// plus the subdirectory. Creation and permission failures propagate to the
/// caller's error reporting; a capture is never silently redirected.
pub fn prepareDirectory(a: std.mem.Allocator, io: std.Io, env: std.process.Environ, kind: Kind) Error![]u8 {
    const home = env.getPosix("HOME") orelse return error.NoHomeDirectory;
    if (home.len == 0) return error.NoHomeDirectory;
    const parent = (try platform.user_dirs.resolve(a, io, env, kind.key)) orelse
        try std.fs.path.join(a, &.{ home, kind.fallback });
    var parent_freed = false;
    defer if (!parent_freed) a.free(parent);
    const dir = try std.fs.path.join(a, &.{ parent, kind.subdirectory });
    parent_freed = true;
    a.free(parent);
    errdefer a.free(dir);
    if (dir.len + name_headroom > max_path) return error.NameTooLong;
    try std.Io.Dir.cwd().createDirPath(io, dir);
    return dir;
}

/// The complete default destination *base* for `kind` at a wall-clock
/// instant: the created directory joined with the timestamped filename.
/// Collisions add a suffix at allocation time; this path is only the first
/// candidate.
pub fn defaultDestination(a: std.mem.Allocator, io: std.Io, env: std.process.Environ, kind: Kind, epoch_sec: i64) Error![]u8 {
    const dir = try prepareDirectory(a, io, env, kind);
    var dir_freed = false;
    defer if (!dir_freed) a.free(dir);
    var name_buf: [name_headroom]u8 = undefined;
    const name = try baseName(kind, localFields(epoch_sec), &name_buf);
    const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, name });
    dir_freed = true;
    a.free(dir);
    return path;
}

/// Candidate `attempt` of `base`: the name itself, then `-001` … `-999`
/// inserted before the extension. Attempt 0 is the plain name.
fn candidate(buf: []u8, base: []const u8, attempt: usize) error{NameTooLong}![:0]u8 {
    if (attempt == 0) return std.fmt.bufPrintSentinel(buf, "{s}", .{base}, 0) catch error.NameTooLong;
    const extension = std.fs.path.extension(base);
    const stem = base[0 .. base.len - extension.len];
    return std.fmt.bufPrintSentinel(buf, "{s}-{d:0>3}{s}", .{ stem, attempt, extension }, 0) catch error.NameTooLong;
}

pub const ClaimError = error{
    OutOfMemory,
    NameTooLong,
    /// Every candidate name from `base` to `base-999` is taken.
    DestinationTaken,
    /// The destination directory refused the exclusive create.
    DestinationUnavailable,
};

/// Reserves a destination exclusively: the first free candidate of `base`
/// (plain name, then `-001` … `-999` before the extension) is created empty
/// and mode 0600 with `O_EXCL`, and its path is returned. The reservation
/// marks the name as owned — a recording publishes onto it, and the owner
/// removes it (`platform.fs.removeEmptyFile`) when the capture fails or is
/// cancelled. A name that is taken, by an existing capture or a concurrent
/// one, is never touched: the next suffix is tried instead.
pub fn claimExclusive(a: std.mem.Allocator, base: []const u8) ClaimError![]u8 {
    var attempt: usize = 0;
    while (attempt <= max_suffix) : (attempt += 1) {
        var buf: [max_path]u8 = undefined;
        const path = try candidate(&buf, base, attempt);
        const fd = std.posix.openat(std.posix.AT.FDCWD, path, .{
            .ACCMODE = .WRONLY,
            .CREAT = true,
            .EXCL = true,
            .CLOEXEC = true,
        }, 0o600) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return error.DestinationUnavailable,
        };
        _ = std.posix.system.close(fd);
        return try a.dupe(u8, path);
    }
    return error.DestinationTaken;
}

pub const PublishError = error{
    OutOfMemory,
    NameTooLong,
    /// The staging file could not be published onto any candidate.
    PublishFailed,
};

/// Publishes a fully written staging file onto the first free candidate of
/// `base` with an atomic no-replace rename, and returns the actual
/// destination, collision suffix included — the name consumers must use.
/// On success the staging file is gone; on failure it is left for the
/// caller's cleanup and no destination was touched.
pub fn publishStaged(a: std.mem.Allocator, staging: [*:0]const u8, base: []const u8) PublishError![]u8 {
    var attempt: usize = 0;
    while (attempt <= max_suffix) : (attempt += 1) {
        var buf: [max_path]u8 = undefined;
        const path = try candidate(&buf, base, attempt);
        platform.fs.renameNoReplace(staging, path.ptr) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return error.PublishFailed,
        };
        return try a.dupe(u8, path);
    }
    return error.PublishFailed;
}

const t = std.testing;

/// Pins libc to UTC so epoch-based expectations never depend on the machine
/// the test runs on. Restoring is the caller's `defer` through `restoreUtc`.
fn pinUtc() ?[*:0]const u8 {
    const saved = c.getenv("TZ");
    _ = c.setenv("TZ", "UTC", 1);
    c.tzset();
    return saved;
}

fn restoreUtc(saved: ?[*:0]const u8) void {
    if (saved) |zone| {
        _ = c.setenv("TZ", zone, 1);
    } else {
        _ = c.unsetenv("TZ");
    }
    c.tzset();
}

/// An environ built from `"KEY=VALUE"` strings and owned by the test.
const TestEnviron = struct {
    env: std.process.Environ,
    storage: []?[*:0]const u8,

    fn init(a: std.mem.Allocator, entries: []const []const u8) !TestEnviron {
        const storage = try a.alloc(?[*:0]const u8, entries.len + 1);
        for (entries, storage[0..entries.len]) |entry, *slot| slot.* = try a.dupeSentinel(u8, entry, 0);
        storage[entries.len] = null;
        return .{ .env = .{ .block = .{ .slice = storage[0..entries.len :null] } }, .storage = storage };
    }

    fn deinit(self: *TestEnviron, a: std.mem.Allocator) void {
        for (self.storage[0 .. self.storage.len - 1]) |slot| a.free(std.mem.span(slot.?));
        a.free(self.storage);
    }
};

test "timestamps are zero-padded and carry no Unix values" {
    var buf: [timestamp_len]u8 = undefined;
    try t.expectEqualStrings("2026-12-12_16-46-00", formatTimestamp(.{ .year = 2026, .month = 12, .day = 12, .hour = 16, .minute = 46, .second = 0 }, &buf));
    try t.expectEqualStrings("1970-01-01_00-00-09", formatTimestamp(.{ .year = 1970, .month = 1, .day = 1, .hour = 0, .minute = 0, .second = 9 }, &buf));
    try t.expectEqualStrings("0009-03-04_05-06-07", formatTimestamp(.{ .year = 9, .month = 3, .day = 4, .hour = 5, .minute = 6, .second = 7 }, &buf));
    var wide: [timestamp_len + 1]u8 = undefined;
    try t.expectEqualStrings("10000-01-01_00-00-00", formatTimestamp(.{ .year = 10000, .month = 1, .day = 1, .hour = 0, .minute = 0, .second = 0 }, &wide));
}

test "filenames carry the capture's format extension" {
    var buf: [name_headroom]u8 = undefined;
    const fields = Civil{ .year = 2026, .month = 12, .day = 12, .hour = 16, .minute = 46, .second = 0 };
    try t.expectEqualStrings("Screenshot-2026-12-12_16-46-00.png", try baseName(screenshot, fields, &buf));
    try t.expectEqualStrings("Recording-2026-12-12_16-46-00.mp4", try baseName(recording, fields, &buf));
}

test "local fields cross midnight and year boundaries under a fixed zone" {
    const saved = pinUtc();
    defer restoreUtc(saved);

    try t.expectEqual(Civil{ .year = 1970, .month = 1, .day = 1, .hour = 0, .minute = 0, .second = 0 }, localFields(0));
    // One second each side of 2024-01-01 00:00:00 UTC: the midnight and the
    // year roll together, and every field stays zero-padded.
    try t.expectEqual(Civil{ .year = 2023, .month = 12, .day = 31, .hour = 23, .minute = 59, .second = 59 }, localFields(1704067199));
    try t.expectEqual(Civil{ .year = 2024, .month = 1, .day = 1, .hour = 0, .minute = 0, .second = 0 }, localFields(1704067200));
}

test "the default destination honors a configured XDG directory" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const saved = pinUtc();
    defer restoreUtc(saved);
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    try tmp.dir.createDirPath(t.io, "cfg");
    try tmp.dir.writeFile(t.io, .{
        .sub_path = "cfg/user-dirs.dirs",
        .data = "XDG_PICTURES_DIR=\"$HOME/Snap pics\"\nXDG_VIDEOS_DIR=\"$HOME\"\n",
    });
    var home_buf: [max_path]u8 = undefined;
    var config_buf: [max_path]u8 = undefined;
    var env = try TestEnviron.init(t.allocator, &.{
        try std.fmt.bufPrint(&home_buf, "HOME={s}", .{root}),
        try std.fmt.bufPrint(&config_buf, "XDG_CONFIG_HOME={s}/cfg", .{root}),
    });
    defer env.deinit(t.allocator);

    const pictures = try defaultDestination(t.allocator, t.io, env.env, screenshot, 1704067200);
    defer t.allocator.free(pictures);
    var expected_buf: [max_path]u8 = undefined;
    try t.expectEqualStrings(
        try std.fmt.bufPrint(&expected_buf, "{s}/Snap pics/Screenshots/Screenshot-2024-01-01_00-00-00.png", .{root}),
        pictures,
    );

    const videos = try defaultDestination(t.allocator, t.io, env.env, recording, 1704067200);
    defer t.allocator.free(videos);
    try t.expectEqualStrings(
        try std.fmt.bufPrint(&expected_buf, "{s}/Recordings/Recording-2024-01-01_00-00-00.mp4", .{root}),
        videos,
    );
}

test "the default destination falls back without XDG configuration" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const saved = pinUtc();
    defer restoreUtc(saved);
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    var home_buf: [max_path]u8 = undefined;
    var env = try TestEnviron.init(t.allocator, &.{try std.fmt.bufPrint(&home_buf, "HOME={s}", .{root})});
    defer env.deinit(t.allocator);

    const path = try defaultDestination(t.allocator, t.io, env.env, screenshot, 1704067200);
    defer t.allocator.free(path);
    var expected_buf: [max_path]u8 = undefined;
    try t.expectEqualStrings(
        try std.fmt.bufPrint(&expected_buf, "{s}/Pictures/Screenshots/Screenshot-2024-01-01_00-00-00.png", .{root}),
        path,
    );
    try t.expectError(error.NoHomeDirectory, defaultDestination(t.allocator, t.io, .empty, recording, 0));
}

test "an exclusive claim suffixes around an existing file and never touches it" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    const base = try std.fmt.allocPrint(t.allocator, "{s}/Recording-2026-12-12_16-46-00.mp4", .{root});
    defer t.allocator.free(base);

    try tmp.dir.writeFile(t.io, .{ .sub_path = "Recording-2026-12-12_16-46-00.mp4", .data = "existing capture" });
    const first = try claimExclusive(t.allocator, base);
    defer t.allocator.free(first);
    const second = try claimExclusive(t.allocator, base);
    defer t.allocator.free(second);
    // The base name is occupied by an existing capture, so claims suffix
    // past it, in order, without ever touching the file.
    const first_suffix = try std.fmt.allocPrint(t.allocator, "{s}/Recording-2026-12-12_16-46-00-001.mp4", .{root});
    defer t.allocator.free(first_suffix);
    const second_suffix = try std.fmt.allocPrint(t.allocator, "{s}/Recording-2026-12-12_16-46-00-002.mp4", .{root});
    defer t.allocator.free(second_suffix);
    try t.expectEqualStrings(first_suffix, first);
    try t.expectEqualStrings(second_suffix, second);

    var kept: [16]u8 = undefined;
    try t.expectEqualStrings("existing capture", try tmp.dir.readFile(t.io, "Recording-2026-12-12_16-46-00.mp4", &kept));
}

test "a claim is empty and mode 0600, and exhausts the suffixes" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    const base = try std.fmt.allocPrint(t.allocator, "{s}/Screenshot-2026-12-12_16-46-00.png", .{root});
    defer t.allocator.free(base);

    var attempt: usize = 0;
    while (attempt <= max_suffix) : (attempt += 1) {
        const claimed = try claimExclusive(t.allocator, base);
        defer t.allocator.free(claimed);
        const claimed_z = try std.fmt.allocPrintSentinel(t.allocator, "{s}", .{claimed}, 0);
        defer t.allocator.free(claimed_z);
        const info = platform.fs.stat(claimed_z.ptr) orelse return error.TestUnexpectedResult;
        try t.expect(info.size == 0);
        try t.expect(info.mode & 0o777 == 0o600);
    }
    try t.expectError(error.DestinationTaken, claimExclusive(t.allocator, base));
}

test "a staged publish lands on the first free name and reports it" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    const base = try std.fmt.allocPrint(t.allocator, "{s}/Screenshot-2026-12-12_16-46-00.png", .{root});
    defer t.allocator.free(base);

    try tmp.dir.writeFile(t.io, .{ .sub_path = "Screenshot-2026-12-12_16-46-00.png", .data = "existing capture" });
    const staging_z = try std.fmt.allocPrintSentinel(t.allocator, "{s}/.rediwm-screenshot-XXXXXX", .{root}, 0);
    defer t.allocator.free(staging_z);
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".rediwm-screenshot-XXXXXX", .data = "new capture" });

    const published = try publishStaged(t.allocator, staging_z.ptr, base);
    defer t.allocator.free(published);
    const suffix = try std.fmt.allocPrint(t.allocator, "{s}/Screenshot-2026-12-12_16-46-00-001.png", .{root});
    defer t.allocator.free(suffix);
    try t.expectEqualStrings(suffix, published);

    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, ".rediwm-screenshot-XXXXXX", .{}));
    var kept: [16]u8 = undefined;
    try t.expectEqualStrings("existing capture", try tmp.dir.readFile(t.io, "Screenshot-2026-12-12_16-46-00.png", &kept));
    try t.expectEqualStrings("new capture", try tmp.dir.readFile(t.io, "Screenshot-2026-12-12_16-46-00-001.png", &kept));
}

test "concurrent staged publishes never overwrite each other" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    const base = try std.fmt.allocPrint(t.allocator, "{s}/Screenshot-2026-12-12_16-46-00.png", .{root});
    defer t.allocator.free(base);

    // Same-second captures racing on one name: each writes its own staging
    // file (libc I/O; the testing allocator is not thread-safe) and publishes
    // onto the shared base. renameNoReplace hands every thread a distinct
    // candidate; a loser moves to the next suffix.
    const publishers = 6;
    const Slot = struct { result: PublishError![]u8 = error.PublishFailed };
    const Worker = struct {
        fn run(slot: *Slot, base_path: []const u8, index: usize) void {
            slot.result = publishOne(base_path, index);
        }

        fn publishOne(base_path: []const u8, index: usize) PublishError![]u8 {
            const a = std.heap.c_allocator;
            const staging = try std.fmt.allocPrintSentinel(a, "{s}/.rediwm-screenshot-{d}", .{ std.fs.path.dirname(base_path).?, index }, 0);
            defer a.free(staging);
            const fd = c.open(staging.ptr, c.O_WRONLY | c.O_CREAT | c.O_TRUNC | c.O_CLOEXEC, @as(c.mode_t, 0o600));
            if (fd < 0) return error.PublishFailed;
            var content_buf: [32]u8 = undefined;
            const content = std.fmt.bufPrint(&content_buf, "capture {d}", .{index}) catch return error.PublishFailed;
            var written: usize = 0;
            while (written < content.len) {
                const wrote = c.write(fd, content.ptr + written, content.len - written);
                if (wrote <= 0) {
                    _ = c.close(fd);
                    return error.PublishFailed;
                }
                written += @intCast(wrote);
            }
            _ = c.close(fd);
            return publishStaged(a, staging.ptr, base_path);
        }
    };
    var slots: [publishers]Slot = @splat(.{});
    var threads: [publishers]std.Thread = undefined;
    for (&threads, &slots, 0..) |*thread, *slot, index| thread.* = try std.Thread.spawn(.{}, Worker.run, .{ slot, base, index });
    for (&threads) |*thread| thread.join();

    // Every publish succeeded, onto a distinct expected name — the base plus
    // five suffixes, in whatever order the race handed them out — and each
    // file still holds its own thread's bytes: no capture overwrote another.
    var names: [publishers][]const u8 = undefined;
    for (&slots, &names) |*slot, *name| name.* = try slot.result;
    defer for (&names) |name| std.heap.c_allocator.free(name);

    var expected_buf: [max_path]u8 = undefined;
    for (&names) |name| {
        const stem = std.fs.path.dirname(base).?;
        const basename = std.fs.path.basename(name);
        var matched = std.mem.eql(u8, basename, std.fs.path.basename(base));
        for (1..publishers) |index| {
            const wanted = try std.fmt.bufPrint(&expected_buf, "Screenshot-2026-12-12_16-46-00-{d:0>3}.png", .{index});
            matched = matched or std.mem.eql(u8, basename, wanted);
        }
        try t.expect(matched);
        try t.expect(std.mem.startsWith(u8, basename, "Screenshot-2026-12-12_16-46-00"));
        _ = stem;
    }
    for (names[1..], names[0 .. names.len - 1]) |later, earlier| try t.expect(!std.mem.eql(u8, later, earlier));

    var contents: [publishers][32]u8 = undefined;
    var lengths: [publishers]usize = undefined;
    for (&names, &contents, &lengths) |name, *content, *length| {
        const name_z = try std.fmt.allocPrintSentinel(t.allocator, "{s}", .{name}, 0);
        defer t.allocator.free(name_z);
        const fd = c.open(name_z.ptr, c.O_RDONLY | c.O_CLOEXEC);
        try t.expect(fd >= 0);
        defer _ = c.close(fd);
        const read = c.read(fd, content, content.len);
        try t.expect(read > 0);
        length.* = @intCast(read);
        try t.expect(std.mem.startsWith(u8, content[0..length.*], "capture "));
    }
    var sorted: [publishers][]const u8 = undefined;
    for (&contents, &lengths, &sorted) |*content, *length, *view| view.* = content[0..length.*];
    std.mem.sort([]const u8, &sorted, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    for (sorted[1..], sorted[0 .. sorted.len - 1]) |later, earlier| try t.expect(!std.mem.eql(u8, later, earlier));
}
