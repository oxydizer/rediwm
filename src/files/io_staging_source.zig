//! Worker-side staging evidence for paths carried by windows and SubmitJob.
const std = @import("std");
const c = @import("c.zig").api;
const platform = @import("platform");
const ns = @import("io_staging_namespace.zig");
const ObjectIdentity = @import("io_staging_admission.zig").ObjectIdentity;
const dirwalk = platform.dirwalk;

const directory_flags = c.O_RDONLY | c.O_DIRECTORY | c.O_NOFOLLOW | c.O_CLOEXEC;
const max_symlinks = 40;

pub const Evidence = union(enum) {
    ordinary,
    managed: struct { root: []const u8, id: u64, identity: ObjectIdentity },
};

pub const ObjectLookup = struct {
    context: *anyopaque,
    contains: *const fn (*anyopaque, ObjectIdentity) bool,
};

const Inspection = struct {
    key: ?*const ns.Key,
    epoch: ns.Epoch,
    mounts: ?*const platform.mounts.Table,
    objects: ?ObjectLookup,

    fn checkAlias(self: Inspection, entry: dirwalk.Entry) !void {
        if (entry.kind != .directory) return;
        if (self.objects) |lookup| {
            if (lookup.contains(lookup.context, objectOf(entry))) return error.StagingAlias;
        }
    }

    fn checkMount(self: Inspection, fd: c_int) !void {
        const table = self.mounts orelse return;
        const id = platform.mounts.idOfFd(fd) orelse return error.StagingEvidenceUnavailable;
        var scratch: [std.fs.max_path_bytes]u8 = undefined;
        const backing = table.rootForId(id, &scratch) orelse return error.StagingEvidenceUnavailable;
        if (ns.classifyPath(backing, self.key, self.epoch) != .ordinary)
            return error.StagingAlias;
    }
};

fn objectOf(entry: dirwalk.Entry) ObjectIdentity {
    return .{ .device = entry.dev, .inode = entry.ino };
}

/// Ordinary paths keep their spelling. Follow the final link only when the
/// operation uses its target. A staging candidate still needs validation.
pub fn inspect(
    path: []const u8,
    key: ?*const ns.Key,
    epoch: ns.Epoch,
    mounts: ?*const platform.mounts.Table,
    objects: ?ObjectLookup,
    follow_leaf: bool,
) !Evidence {
    const candidate = switch (ns.classifyPath(path, key, epoch)) {
        .ordinary => null,
        .ambiguous, .stale => return error.StagingUnavailable,
        .current => |candidate| candidate,
    };
    if (path.len == 0 or path[0] != '/' or std.mem.indexOfScalar(u8, path, 0) != null)
        return error.InvalidSourcePath;

    var pending: [std.fs.max_path_bytes]u8 = undefined;
    if (path.len > pending.len) return error.InvalidSourcePath;
    @memcpy(pending[0..path.len], path);
    var remaining = std.mem.tokenizeScalar(u8, pending[0..path.len], '/');
    const check: Inspection = .{ .key = key, .epoch = epoch, .mounts = mounts, .objects = objects };
    var directory = c.open("/", directory_flags);
    if (directory < 0) return error.SourceInspectionFailed;
    defer _ = c.close(directory);
    var evidence: Evidence = .ordinary;
    var symlinks: usize = 0;

    while (remaining.next()) |component| {
        const end = remaining.index;
        // Signed candidates fail closed on symlinks before reaching their root.
        // The root offset therefore still refers to the original path.
        const candidate_root = if (candidate) |managed| end == managed.root.len else false;
        const leaf = end == remaining.buffer.len;
        var name_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const name = try std.fmt.bufPrintSentinel(&name_buffer, "{s}", .{component}, 0);
        if (leaf and !candidate_root) {
            if (dirwalk.statAt(directory, name)) |entry| {
                try check.checkAlias(entry);
                if (entry.mount_root) {
                    const fd = c.openat(directory, name, c.O_RDONLY | c.O_NOFOLLOW | c.O_CLOEXEC | c.O_NONBLOCK);
                    if (fd < 0) return error.SourceInspectionFailed;
                    defer _ = c.close(fd);
                    try check.checkMount(fd);
                }
                // A non-link leaf does not need directory traversal.
                // dirwalk groups symlinks with other special file types,
                // so test the two known non-link kinds here.
                if (entry.kind == .regular or entry.kind == .directory) break;
            }
            if (!follow_leaf) break;
        }

        const next = c.openat(directory, name, directory_flags);
        if (next < 0) {
            var target: [std.fs.max_path_bytes]u8 = undefined;
            const length = c.readlinkat(directory, name, &target, target.len);
            if (length < 0) {
                // Missing paths are valid for some new destinations, but an
                // unreadable or non-directory ancestor is not evidence that
                // a source is ordinary. Fail closed instead of skipping it.
                if (std.posix.errno(length) == .NOENT) break;
                return error.SourceInspectionFailed;
            }
            if (candidate != null or symlinks == max_symlinks or length == 0 or length == target.len)
                return error.StagingAlias;
            symlinks += 1;
            const link = target[0..@intCast(length)];
            if (ns.classifyPath(link, key, epoch) != .ordinary) return error.StagingAlias;

            var expanded: [std.fs.max_path_bytes]u8 = undefined;
            const suffix = remaining.buffer[end..];
            const work = if (suffix.len == 0 or suffix[0] == '/')
                try std.fmt.bufPrint(&expanded, "{s}{s}", .{ link, suffix })
            else
                try std.fmt.bufPrint(&expanded, "{s}/{s}", .{ link, suffix });
            @memcpy(pending[0..work.len], work);
            remaining = std.mem.tokenizeScalar(u8, pending[0..work.len], '/');
            if (link[0] == '/') {
                const root = c.open("/", directory_flags);
                if (root < 0) return error.SourceInspectionFailed;
                _ = c.close(directory);
                directory = root;
            }
            continue;
        }

        _ = c.close(directory);
        directory = next;
        const entry = dirwalk.statFd(directory) orelse return error.SourceInspectionFailed;
        if (entry.mount_root) try check.checkMount(directory);
        if (candidate_root) {
            if (entry.mount_root) return error.StagingAlias;
            const managed = candidate.?;
            evidence = .{ .managed = .{ .root = managed.root, .id = managed.identity.id, .identity = objectOf(entry) } };
        } else {
            try check.checkAlias(entry);
        }
    }

    if (candidate != null and evidence == .ordinary) return error.StagingUnavailable;
    return evidence;
}

test "source inspection recognizes directory aliases and preserves a selected symlink" {
    const key: ns.Key = @splat(1);
    const epoch: ns.Epoch = @splat(2);
    const name = try ns.encode(&key, .{ .epoch = epoch, .id = 3 });
    var template = "/tmp/rediwm-staging-source-XXXXXX".*;
    const directory = c.mkdtemp(&template) orelse return error.MkdtempFailed;
    defer _ = c.rmdir(directory);
    var buf: [512]u8 = undefined;
    const stage = try std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ std.mem.span(directory), &name }, 0);
    try std.testing.expectEqual(@as(c_int, 0), c.mkdir(stage, @as(c_uint, 0o700)));
    defer _ = c.rmdir(stage);
    var link_buf: [512]u8 = undefined;
    const alias = try std.fmt.bufPrintSentinel(&link_buf, "{s}/alias", .{std.mem.span(directory)}, 0);
    try std.testing.expectEqual(@as(c_int, 0), c.symlink(stage, alias));
    defer _ = c.unlink(alias);
    var outer_buf: [512]u8 = undefined;
    const outer = try std.fmt.bufPrintSentinel(&outer_buf, "{s}/outer", .{std.mem.span(directory)}, 0);
    try std.testing.expectEqual(@as(c_int, 0), c.symlink("alias", outer));
    defer _ = c.unlink(outer);

    var source_buf: [512]u8 = undefined;
    const candidate = try std.fmt.bufPrint(&source_buf, "{s}/missing/file", .{stage});
    const source = (try inspect(candidate, &key, epoch, null, null, false)).managed;
    try std.testing.expectEqualStrings(stage, source.root);
    try std.testing.expectEqual(@as(u64, 3), source.id);
    try std.testing.expectError(error.StagingUnavailable, inspect(candidate, &key, @splat(0), null, null, false));
    try std.testing.expect(try inspect(alias, &key, epoch, null, null, false) == .ordinary);
    try std.testing.expectError(error.StagingAlias, inspect(alias, &key, epoch, null, null, true));
    const indirect = try std.fmt.bufPrint(&source_buf, "{s}/missing", .{outer});
    try std.testing.expectError(error.StagingAlias, inspect(indirect, &key, epoch, null, null, false));

    // An ordinary regular-file ancestor cannot be traversed. Earlier the
    // failed readlink was treated like a missing path and returned ordinary.
    var file_buf: [512]u8 = undefined;
    const file = try std.fmt.bufPrintSentinel(&file_buf, "{s}/regular", .{std.mem.span(directory)}, 0);
    const file_fd = c.open(file, c.O_WRONLY | c.O_CREAT | c.O_EXCL | c.O_CLOEXEC, @as(c_uint, 0o600));
    try std.testing.expect(file_fd >= 0);
    _ = c.close(file_fd);
    defer _ = c.unlink(file);
    var invalid_buf: [512]u8 = undefined;
    const invalid = try std.fmt.bufPrint(&invalid_buf, "{s}/child", .{file});
    try std.testing.expectError(error.SourceInspectionFailed, inspect(invalid, &key, epoch, null, null, false));

    // A regular symlink whose target is a directory must not hide a
    // signed staging ancestor when the request continues beneath it.
    var alias_child_buffer: [512]u8 = undefined;
    const alias_child = try std.fmt.bufPrint(
        &alias_child_buffer, "{s}/member.txt", .{alias},
    );
    try std.testing.expectError(
        error.StagingAlias,
        inspect(alias_child, &key, epoch, null, null, false),
    );

    try std.testing.expectEqual(@as(c_int, 0), c.rmdir(stage));
    try std.testing.expectError(error.StagingAlias, inspect(indirect, &key, epoch, null, null, false));
    try std.testing.expectError(error.StagingUnavailable, inspect(stage, &key, epoch, null, null, false));
}

test "mount inspection rejects missing mount identity evidence" {
    const allocator = std.testing.allocator;
    const bytes = try allocator.dupe(u8, "");
    var table: platform.mounts.Table = .{ .allocator = allocator, .bytes = bytes };
    defer table.deinit();
    const fd = c.open("/", directory_flags);
    if (fd < 0) return error.SourceInspectionFailed;
    defer _ = c.close(fd);
    const check: Inspection = .{
        .key = null,
        .epoch = @splat(0),
        .mounts = &table,
        .objects = null,
    };
    try std.testing.expectError(error.StagingEvidenceUnavailable, check.checkMount(fd));
}
