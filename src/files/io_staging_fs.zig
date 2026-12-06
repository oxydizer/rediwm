//! Cleanup of a staging directory pinned when it was created.
const std = @import("std");
const c = @import("c.zig").api;
const platform = @import("platform");
const dirwalk = platform.dirwalk;

const directory_flags = c.O_RDONLY | c.O_DIRECTORY | c.O_NOFOLLOW | c.O_CLOEXEC;
// Cover every tree depth addressable by the former absolute-path cleanup.
const max_depth = std.fs.max_path_bytes / 2;
const quarantine_prefix = ".rediwm-cleanup-";
const quarantine_name_len = quarantine_prefix.len + 32;

const Quarantine = struct {
    fd: c_int,
    name: [quarantine_name_len + 1]u8,

    fn basename(self: *const Quarantine) [:0]const u8 {
        return self.name[0..quarantine_name_len :0];
    }
};

pub const Temporary = struct { path: []u8, root: Root };

pub fn createTemporary(allocator: std.mem.Allocator, parent: []const u8) !Temporary {
    var random: [16]u8 = undefined;
    try @import("io_staging_key.zig").entropy(&random);
    const hex = std.fmt.bytesToHex(random, .lower);
    var basename_buffer: [64]u8 = undefined;
    const basename = try std.fmt.bufPrintSentinel(&basename_buffer, ".rediwm-extract-{s}", .{&hex}, 0);
    return createNamed(allocator, parent, basename);
}

pub fn createNamed(allocator: std.mem.Allocator, parent: []const u8, basename: [:0]const u8) !Temporary {
    return createNamedForParent(allocator, parent, basename, null);
}

/// Signed staging must be created in the exact directory opened at service
/// initialization. Check its identity before creating any entries.
pub fn createNamedPinned(
    allocator: std.mem.Allocator,
    parent: []const u8,
    basename: [:0]const u8,
    expected_parent: @import("io_staging_admission.zig").ObjectIdentity,
) !Temporary {
    return createNamedForParent(allocator, parent, basename, expected_parent);
}

fn createNamedForParent(
    allocator: std.mem.Allocator,
    parent: []const u8,
    basename: [:0]const u8,
    expected_parent: ?@import("io_staging_admission.zig").ObjectIdentity,
) !Temporary {
    if (basename.len == 0 or std.mem.indexOfAny(u8, basename, "/\x00") != null or
        std.mem.eql(u8, basename, ".") or std.mem.eql(u8, basename, "..")) return error.InvalidStagingName;
    const path = try std.fs.path.join(allocator, &.{ parent, basename });
    errdefer allocator.free(path);
    const parent_z = try allocator.dupeSentinel(u8, parent, 0);
    defer allocator.free(parent_z);
    var parent_flags: c_int = c.O_RDONLY | c.O_DIRECTORY | c.O_CLOEXEC;
    if (expected_parent != null) parent_flags |= c.O_NOFOLLOW;
    const parent_fd = c.open(parent_z, parent_flags);
    if (parent_fd < 0) return error.StagingOpenFailed;
    errdefer _ = c.close(parent_fd);
    if (expected_parent) |identity| {
        const opened_parent = dirwalk.statFd(parent_fd) orelse return error.StagingStatFailed;
        if (opened_parent.kind != .directory or
            opened_parent.dev != identity.device or opened_parent.ino != identity.inode)
            return error.StagingParentChanged;
    }

    const quarantine = try createQuarantine(parent_fd);
    errdefer {
        removeQuarantine(parent_fd, &quarantine) catch {};
        _ = c.close(quarantine.fd);
    }

    if (c.mkdirat(parent_fd, basename, @as(c_uint, 0o700)) != 0)
        return if (std.posix.errno(@as(c_int, -1)) == .NOSPC) error.InsufficientSpace else error.StagingCreateFailed;

    const expected = dirwalk.statAt(parent_fd, basename) orelse return error.StagingStatFailed;
    if (expected.kind != .directory or expected.mount_root) return error.StagingIdentityChanged;
    const dir_fd = c.openat(parent_fd, basename, directory_flags);
    if (dir_fd < 0) return error.StagingOpenFailed;
    errdefer _ = c.close(dir_fd);
    const opened = dirwalk.statFd(dir_fd) orelse return error.StagingStatFailed;
    if (opened.ino != expected.ino or opened.dev != expected.dev or opened.mount_root)
        return error.StagingIdentityChanged;
    return .{ .path = path, .root = .{
        .parent_fd = parent_fd,
        .dir_fd = dir_fd,
        .identity = .{ .device = opened.dev, .inode = opened.ino },
        .quarantine = quarantine,
    } };
}

fn createQuarantine(parent: c_int) !Quarantine {
    var seed: [16]u8 = undefined;
    try @import("io_staging_key.zig").entropy(&seed);
    const hex = std.fmt.bytesToHex(seed, .lower);
    var quarantine: Quarantine = undefined;
    const name = try std.fmt.bufPrintSentinel(&quarantine.name, "{s}{s}", .{ quarantine_prefix, &hex }, 0);
    if (c.mkdirat(parent, name, @as(c_uint, 0o700)) != 0) return error.StagingQuarantineFailed;
    const expected = dirwalk.statAt(parent, name) orelse return error.StagingStatFailed;
    if (expected.kind != .directory or expected.mount_root) return error.StagingIdentityChanged;
    const fd = c.openat(parent, name, directory_flags);
    if (fd < 0) return error.StagingQuarantineFailed;
    errdefer _ = c.close(fd);
    const opened = dirwalk.statFd(fd) orelse return error.StagingStatFailed;
    if (opened.dev != expected.dev or opened.ino != expected.ino or opened.mount_root)
        return error.StagingIdentityChanged;
    quarantine.fd = fd;
    return quarantine;
}

fn removeQuarantine(parent: c_int, quarantine: *const Quarantine) !void {
    const entry = dirwalk.statFd(quarantine.fd) orelse return error.StagingStatFailed;
    if (entry.nlink == 0) return;
    try verifyEntry(parent, quarantine.basename(), entry);
    if (c.unlinkat(parent, quarantine.basename(), c.AT_REMOVEDIR) != 0) return error.StagingQuarantineFailed;
}

pub const Root = struct {
    parent_fd: c_int,
    dir_fd: c_int,
    identity: ?@import("io_staging_admission.zig").ObjectIdentity = null,
    quarantine: Quarantine,

    pub fn deinit(self: Root) void {
        _ = c.close(self.quarantine.fd);
        _ = c.close(self.dir_fd);
        _ = c.close(self.parent_fd);
    }

    pub fn removePath(self: Root, path: []const u8) !void {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const basename = try std.fmt.bufPrintSentinel(&buffer, "{s}", .{std.fs.path.basename(path)}, 0);
        try self.remove(basename);
    }

    /// Borrows the handles. The cleanup owner retains them across retries.
    pub fn remove(self: Root, basename: [:0]const u8) !void {
        if (basename.len == 0 or std.mem.indexOfAny(u8, basename, "/\x00") != null or
            std.mem.eql(u8, basename, ".") or std.mem.eql(u8, basename, ".."))
            return error.InvalidStagingName;
        const root = dirwalk.statFd(self.dir_fd) orelse return error.StagingStatFailed;
        if (root.kind != .directory) return error.StagingIdentityChanged;
        if (root.nlink != 0) {
            if (dirwalk.statAt(self.quarantine.fd, "tree") == null) {
                try verifyEntry(self.parent_fd, basename, root);
                try self.capture(basename, root);
            } else try verifyEntry(self.quarantine.fd, "tree", root);

            // A new open file description starts at the beginning on retry.
            const scan_fd = c.openat(self.dir_fd, ".", directory_flags);
            if (scan_fd < 0) return error.StagingOpenFailed;
            defer _ = c.close(scan_fd);
            try removeContents(scan_fd, root.dev, 0);

            try verifyEntry(self.quarantine.fd, "tree", root);
            if (c.unlinkat(self.quarantine.fd, "tree", c.AT_REMOVEDIR) != 0)
                return error.StagingUnlinkFailed;
        }
        try removeQuarantine(self.parent_fd, &self.quarantine);
    }

    fn capture(self: Root, basename: [:0]const u8, root: dirwalk.Entry) !void {
        try platform.fs.renameNoReplaceAt(self.parent_fd, basename, self.quarantine.fd, "tree");
        verifyEntry(self.quarantine.fd, "tree", root) catch |err| {
            // A racing replacement was moved. Restore it if the public name
            // is free. Otherwise preserve it in quarantine for recovery.
            platform.fs.renameNoReplaceAt(self.quarantine.fd, "tree", self.parent_fd, basename) catch
                return error.StagingReplacementQuarantined;
            return err;
        };
    }
};

fn verifyEntry(parent: c_int, name: [*:0]const u8, expected: dirwalk.Entry) !void {
    const actual = dirwalk.statAt(parent, name) orelse return error.StagingIdentityChanged;
    if (actual.ino != expected.ino or actual.dev != expected.dev or actual.kind != expected.kind or actual.mount_root)
        return error.StagingIdentityChanged;
}

fn removeContents(dir: c_int, device: u64, depth: usize) !void {
    if (depth == max_depth) return error.StagingTooDeep;
    var buffer: [1024]u8 align(dirwalk.buffer_align) = undefined;
    var reader = try dirwalk.Reader.init(dir, &buffer);
    defer reader.deinit();
    while (try reader.next()) |name| {
        const entry = dirwalk.statAt(dir, name) orelse return error.StagingStatFailed;
        if (entry.dev != device or entry.mount_root) return error.StagingMountBoundary;
        if (entry.kind == .directory) {
            const child = c.openat(dir, name, directory_flags);
            if (child < 0) return error.StagingOpenFailed;
            defer _ = c.close(child);
            const opened = dirwalk.statFd(child) orelse return error.StagingStatFailed;
            if (opened.dev != entry.dev or opened.ino != entry.ino or opened.mount_root)
                return error.StagingIdentityChanged;
            try removeContents(child, device, depth + 1);
        }
        try verifyEntry(dir, name, entry);
        const flags: c_int = if (entry.kind == .directory) c.AT_REMOVEDIR else 0;
        if (c.unlinkat(dir, name, flags) != 0) return error.StagingUnlinkFailed;
    }
}

test "staging cleanup removes captured tree and its private quarantine" {
    if (!platform.fs.hasAtomicRenameNoReplace()) return error.SkipZigTest;
    var template = "/tmp/rediwm-staging-empty-XXXXXX".*;
    const parent = c.mkdtemp(&template) orelse return error.MkdtempFailed;
    defer _ = c.rmdir(parent);
    const stage = try createNamed(std.testing.allocator, std.mem.span(parent), "staging");
    defer std.testing.allocator.free(stage.path);
    defer stage.root.deinit();
    const member = "member.txt";
    const fd = c.openat(stage.root.dir_fd, member, c.O_CREAT | c.O_EXCL | c.O_WRONLY | c.O_CLOEXEC, @as(c_uint, 0o600));
    if (fd < 0) return error.StagingCreateFailed;
    _ = c.close(fd);

    try stage.root.remove("staging");
    try std.testing.expect(dirwalk.statAt(stage.root.parent_fd, "staging") == null);
    try std.testing.expect(dirwalk.statAt(stage.root.parent_fd, stage.root.quarantine.basename()) == null);
}

test "staging cleanup refuses a captured replacement and leaves a new public entry alone" {
    if (!platform.fs.hasAtomicRenameNoReplace()) return error.SkipZigTest;
    var template = "/tmp/rediwm-staging-cleanup-XXXXXX".*;
    const path = c.mkdtemp(&template) orelse return error.MkdtempFailed;
    defer _ = c.rmdir(path);
    const stage = try createNamed(std.testing.allocator, std.mem.span(path), "stage");
    defer std.testing.allocator.free(stage.path);
    const root = stage.root;
    defer root.deinit();
    const parent = root.parent_fd;
    const dir = root.dir_fd;
    defer _ = c.unlinkat(parent, "stage", c.AT_REMOVEDIR);
    defer _ = c.unlinkat(parent, "saved", c.AT_REMOVEDIR);

    defer _ = c.unlinkat(dir, "original", 0);
    try std.testing.expectEqual(@as(c_int, 0), c.symlinkat("missing", dir, "original"));
    const identity = dirwalk.statFd(dir).?;

    try std.testing.expectEqual(@as(c_int, 0), c.renameat(parent, "stage", parent, "saved"));
    try std.testing.expectEqual(@as(c_int, 0), c.mkdirat(parent, "stage", @as(c_uint, 0o700)));
    try std.testing.expectError(error.StagingIdentityChanged, root.remove("stage"));
    // Exercise the swap in the interval after the preliminary check.
    try std.testing.expectError(error.StagingIdentityChanged, root.capture("stage", identity));
    try std.testing.expect(dirwalk.statAt(dir, "original") != null);
    try std.testing.expectEqual(@as(c_int, 0), c.unlinkat(parent, "stage", c.AT_REMOVEDIR));
    try std.testing.expectEqual(@as(c_int, 0), c.renameat(parent, "saved", parent, "stage"));
    try root.capture("stage", identity);
    try std.testing.expectEqual(@as(c_int, 0), c.mkdirat(parent, "stage", @as(c_uint, 0o700)));
    const replacement = dirwalk.statAt(parent, "stage").?;
    try root.remove("stage");
    try verifyEntry(parent, "stage", replacement);
    try std.testing.expect(dirwalk.statAt(dir, "original") == null);
}

test "signed staging rejects a replaced parent before creating any entries" {
    var template = "/tmp/rediwm-staging-parent-XXXXXX".*;
    const parent = c.mkdtemp(&template) orelse return error.MkdtempFailed;
    defer _ = c.rmdir(parent);
    const parent_fd = c.open(parent, directory_flags);
    if (parent_fd < 0) return error.StagingOpenFailed;
    defer _ = c.close(parent_fd);
    const observed = dirwalk.statFd(parent_fd) orelse return error.StagingStatFailed;
    const identity: @import("io_staging_admission.zig").ObjectIdentity = .{
        .device = observed.dev,
        .inode = observed.ino,
    };
    const incorrect = @import("io_staging_admission.zig").ObjectIdentity{
        .device = identity.device,
        .inode = identity.inode ^ 1,
    };
    try std.testing.expectError(
        error.StagingParentChanged,
        createNamedPinned(std.testing.allocator, std.mem.span(parent), "uncreated", incorrect),
    );
    try std.testing.expect(c.openat(parent_fd, "uncreated", directory_flags) < 0);

    const stage = try createNamedPinned(std.testing.allocator, std.mem.span(parent), "created", identity);
    defer std.testing.allocator.free(stage.path);
    defer stage.root.deinit();
    try stage.root.remove("created");

    // The public pathname now designates a different directory. The worker
    // must not publish its signed staging inside that replacement.
    var saved_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const saved = try std.fmt.bufPrintSentinel(
        &saved_buffer, "{s}-saved", .{std.mem.span(parent)}, 0,
    );
    try std.testing.expectEqual(@as(c_int, 0),
        c.renameat(c.AT_FDCWD, parent, c.AT_FDCWD, saved));
    var replacement_created = false;
    defer {
        if (replacement_created) _ = c.rmdir(parent);
        _ = c.renameat(c.AT_FDCWD, saved, c.AT_FDCWD, parent);
    }
    try std.testing.expectEqual(@as(c_int, 0), c.mkdir(parent, @as(c_uint, 0o700)));
    replacement_created = true;
    try std.testing.expectError(
        error.StagingParentChanged,
        createNamedPinned(std.testing.allocator, std.mem.span(parent), "replaced", identity),
    );
    try std.testing.expect(c.openat(parent_fd, "replaced", directory_flags) < 0);
}
