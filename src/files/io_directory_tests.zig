const std = @import("std");
const c = @import("c.zig").api;
const directory = @import("io_directory.zig");
const executor = @import("io_executor.zig");

fn allocZ(allocator: std.mem.Allocator, value: []const u8) ![:0]u8 {
    const result = try allocator.allocSentinel(u8, value.len, 0);
    @memcpy(result, value);
    return result;
}

fn makeTempDir(buffer: []u8) ![]const u8 {
    const template = "/tmp/rediwm_io_directory_XXXXXX\x00";
    @memcpy(buffer[0..template.len], template);
    const result = c.mkdtemp(@ptrCast(buffer.ptr)) orelse return error.MkdtempFailed;
    return std.mem.span(@as([*:0]const u8, @ptrCast(result)));
}

fn join(
    allocator: std.mem.Allocator,
    parent: []const u8,
    name: []const u8,
) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ parent, name });
}

fn cleanupDirectory(path: []const u8) void {
    const zpath = allocZ(std.heap.page_allocator, path) catch return;
    defer std.heap.page_allocator.free(zpath);
    _ = c.rmdir(zpath);
}

fn cleanupFile(path: []const u8) void {
    const zpath = allocZ(std.heap.page_allocator, path) catch return;
    defer std.heap.page_allocator.free(zpath);
    _ = c.unlink(zpath);
}

fn runDirectory(
    allocator: std.mem.Allocator,
    source: []const u8,
    destination: []const u8,
) !executor.WorkCompletion {
    return runDirectoryWithMerge(allocator, source, destination, false);
}

fn runDirectoryWithMerge(
    allocator: std.mem.Allocator,
    source: []const u8,
    destination: []const u8,
    merge_existing_directory: bool,
) !executor.WorkCompletion {
    return runDirectoryWithMode(
        allocator,
        source,
        destination,
        merge_existing_directory,
        null,
    );
}

fn runDirectoryWithMode(
    allocator: std.mem.Allocator,
    source: []const u8,
    destination: []const u8,
    merge_existing_directory: bool,
    source_mode: ?u32,
) !executor.WorkCompletion {
    return directory.execute(allocator, .{
        .token = .{ .job_id = 1, .operation_id = 1, .generation = 1 },
        .operation_kind = .create_directory,
        .input = try directory.makeInput(
            allocator,
            source,
            destination,
            merge_existing_directory,
            source_mode,
        ),
    });
}

test "directory creation creates a new destination directory" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    defer cleanupDirectory(temp);

    const source = try join(allocator, temp, "source");
    defer allocator.free(source);
    defer cleanupDirectory(source);
    const destination = try join(allocator, temp, "destination");
    defer allocator.free(destination);
    defer cleanupDirectory(destination);
    const source_z = try allocZ(allocator, source);
    defer allocator.free(source_z);
    try std.testing.expectEqual(@as(c_int, 0), c.mkdir(source_z, 0o700));
    try std.testing.expectEqual(@as(c_int, 0), c.chmod(source_z, 0o751));

    var completion = try runDirectory(allocator, source, destination);
    defer {
        directory.complete(null, completion.token, completion.outcome, completion.result);
        completion.input.deinit();
    }
    try std.testing.expectEqual(executor.WorkResult.completed, completion.outcome);
    try std.testing.expect(completion.result != null);
    const permission = directory.permissionResult(&completion.result.?) orelse
        return error.MissingDirectoryPermissionResult;
    try std.testing.expectEqual(@as(u32, 0o751), permission.mode);
    try std.testing.expect(permission.origin == .created);

    const destination_z = try allocZ(allocator, destination);
    defer allocator.free(destination_z);
    const fd = c.open(destination_z, c.O_RDONLY | c.O_DIRECTORY | c.O_CLOEXEC | c.O_NOFOLLOW);
    try std.testing.expect(fd >= 0);
    var destination_stat: c.struct_stat = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.fstat(fd, &destination_stat));
    try std.testing.expectEqual(
        @as(u64, @intCast(destination_stat.st_dev)),
        permission.device_id,
    );
    try std.testing.expectEqual(
        @as(u64, @intCast(destination_stat.st_ino)),
        permission.inode_id,
    );
    _ = c.close(fd);
}

test "directory creation prefers the discovered source mode" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    defer cleanupDirectory(temp);

    const source = try join(allocator, temp, "source");
    defer allocator.free(source);
    defer cleanupDirectory(source);
    const destination = try join(allocator, temp, "destination");
    defer allocator.free(destination);
    defer cleanupDirectory(destination);
    const source_z = try allocZ(allocator, source);
    defer allocator.free(source_z);
    try std.testing.expectEqual(@as(c_int, 0), c.mkdir(source_z, 0o700));
    try std.testing.expectEqual(@as(c_int, 0), c.chmod(source_z, 0o751));

    var completion = try runDirectoryWithMode(
        allocator,
        source,
        destination,
        false,
        0o700,
    );
    defer {
        directory.complete(null, completion.token, completion.outcome, completion.result);
        completion.input.deinit();
    }

    try std.testing.expectEqual(executor.WorkResult.completed, completion.outcome);
    const permission = directory.permissionResult(&completion.result.?) orelse
        return error.MissingDirectoryPermissionResult;
    try std.testing.expectEqual(@as(u32, 0o700), permission.mode);
}

test "directory creation rejects a source replaced after discovery" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    defer cleanupDirectory(temp);

    const source = try join(allocator, temp, "source");
    defer allocator.free(source);
    const displaced = try join(allocator, temp, "displaced");
    defer allocator.free(displaced);
    const destination = try join(allocator, temp, "destination");
    defer allocator.free(destination);
    defer cleanupDirectory(source);
    defer cleanupDirectory(displaced);
    defer cleanupDirectory(destination);

    const source_z = try allocZ(allocator, source);
    defer allocator.free(source_z);
    const displaced_z = try allocZ(allocator, displaced);
    defer allocator.free(displaced_z);

    try std.testing.expectEqual(@as(c_int, 0), c.mkdir(source_z, 0o700));
    var discovered_stat: c.struct_stat = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.stat(source_z, &discovered_stat));

    // Replace the discovered directory with a different inode at the same
    // pathname before the operation opens it.
    try std.testing.expectEqual(@as(c_int, 0), c.rename(source_z, displaced_z));
    try std.testing.expectEqual(@as(c_int, 0), c.mkdir(source_z, 0o700));

    const completion = directory.execute(allocator, .{
        .token = .{ .job_id = 1, .operation_id = 1, .generation = 1 },
        .operation_kind = .create_directory,
        .input = try directory.makeInputWithIdentity(
            allocator,
            source,
            destination,
            false,
            0o751,
            .{
                .device_id = @intCast(discovered_stat.st_dev),
                .inode_id = @intCast(discovered_stat.st_ino),
            },
        ),
    });
    defer {
        directory.discard(
            null,
            completion.operation_kind,
            completion.input,
            completion.continuation,
            completion.result,
        );
    }

    try std.testing.expectEqual(executor.WorkResult.failed, completion.outcome);

    const destination_z = try allocZ(allocator, destination);
    defer allocator.free(destination_z);
    var destination_stat: c.struct_stat = undefined;
    try std.testing.expect(c.lstat(destination_z, &destination_stat) != 0);
}

test "directory collision waits and preserves the existing destination" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    defer cleanupDirectory(temp);

    const source = try join(allocator, temp, "source");
    defer allocator.free(source);
    defer cleanupDirectory(source);
    const destination = try join(allocator, temp, "destination");
    defer allocator.free(destination);
    defer cleanupDirectory(destination);
    const source_z = try allocZ(allocator, source);
    defer allocator.free(source_z);
    const destination_z = try allocZ(allocator, destination);
    defer allocator.free(destination_z);
    try std.testing.expectEqual(@as(c_int, 0), c.mkdir(source_z, 0o700));
    try std.testing.expectEqual(@as(c_int, 0), c.mkdir(destination_z, 0o700));

    var completion = try runDirectory(allocator, source, destination);
    defer {
        directory.complete(null, completion.token, completion.outcome, completion.result);
        completion.input.deinit();
    }
    try std.testing.expectEqual(executor.WorkResult.waiting, completion.outcome);
    try std.testing.expect(completion.result != null);

    const fd = c.open(destination_z, c.O_RDONLY | c.O_DIRECTORY | c.O_CLOEXEC | c.O_NOFOLLOW);
    try std.testing.expect(fd >= 0);
    _ = c.close(fd);
}

test "explicit directory merge accepts and preserves an existing directory" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    defer cleanupDirectory(temp);

    const source = try join(allocator, temp, "source");
    defer allocator.free(source);
    defer cleanupDirectory(source);
    const destination = try join(allocator, temp, "destination");
    defer allocator.free(destination);
    defer cleanupDirectory(destination);
    const marker = try join(allocator, destination, "keep.txt");
    defer allocator.free(marker);
    defer cleanupFile(marker);
    const source_z = try allocZ(allocator, source);
    defer allocator.free(source_z);
    const destination_z = try allocZ(allocator, destination);
    defer allocator.free(destination_z);
    const marker_z = try allocZ(allocator, marker);
    defer allocator.free(marker_z);
    try std.testing.expectEqual(@as(c_int, 0), c.mkdir(source_z, 0o700));
    try std.testing.expectEqual(@as(c_int, 0), c.mkdir(destination_z, 0o700));
    try std.testing.expectEqual(@as(c_int, 0), c.chmod(source_z, 0o751));
    try std.testing.expectEqual(@as(c_int, 0), c.chmod(destination_z, 0o770));
    const marker_fd = c.open(marker_z, c.O_WRONLY | c.O_CREAT | c.O_EXCL | c.O_CLOEXEC, @as(c_uint, 0o600));
    try std.testing.expect(marker_fd >= 0);
    _ = c.close(marker_fd);

    var completion = try runDirectoryWithMerge(allocator, source, destination, true);
    defer {
        directory.complete(null, completion.token, completion.outcome, completion.result);
        completion.input.deinit();
    }
    try std.testing.expectEqual(executor.WorkResult.completed, completion.outcome);
    try std.testing.expect(completion.result != null);
    const permission = directory.permissionResult(&completion.result.?) orelse
        return error.MissingDirectoryPermissionResult;
    try std.testing.expectEqual(@as(u32, 0o750), permission.mode);
    try std.testing.expect(permission.origin == .merged);
    var destination_stat: c.struct_stat = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.lstat(destination_z, &destination_stat));
    try std.testing.expectEqual(
        @as(u32, 0o770),
        @as(u32, @intCast(destination_stat.st_mode & 0o777)),
    );
    const preserved_fd = c.open(marker_z, c.O_RDONLY | c.O_CLOEXEC);
    try std.testing.expect(preserved_fd >= 0);
    _ = c.close(preserved_fd);
}

test "explicit directory merge refuses an existing symlink" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    defer cleanupDirectory(temp);

    const source = try join(allocator, temp, "source");
    defer allocator.free(source);
    defer cleanupDirectory(source);
    const target = try join(allocator, temp, "target");
    defer allocator.free(target);
    defer cleanupDirectory(target);
    const destination = try join(allocator, temp, "destination-link");
    defer allocator.free(destination);
    defer cleanupFile(destination);
    const source_z = try allocZ(allocator, source);
    defer allocator.free(source_z);
    const target_z = try allocZ(allocator, target);
    defer allocator.free(target_z);
    const destination_z = try allocZ(allocator, destination);
    defer allocator.free(destination_z);
    try std.testing.expectEqual(@as(c_int, 0), c.mkdir(source_z, 0o700));
    try std.testing.expectEqual(@as(c_int, 0), c.mkdir(target_z, 0o700));
    try std.testing.expectEqual(@as(c_int, 0), c.symlink(target_z, destination_z));

    const completion = try runDirectoryWithMerge(allocator, source, destination, true);
    defer directory.discard(
        null,
        completion.operation_kind,
        completion.input,
        completion.continuation,
        completion.result,
    );
    try std.testing.expectEqual(executor.WorkResult.failed, completion.outcome);
}

test "directory creation rejects a symlink source" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    defer cleanupDirectory(temp);

    const target = try join(allocator, temp, "target");
    defer allocator.free(target);
    defer cleanupDirectory(target);
    const source = try join(allocator, temp, "source-link");
    defer allocator.free(source);
    defer cleanupFile(source);
    const destination = try join(allocator, temp, "destination");
    defer allocator.free(destination);
    const target_z = try allocZ(allocator, target);
    defer allocator.free(target_z);
    const source_z = try allocZ(allocator, source);
    defer allocator.free(source_z);
    try std.testing.expectEqual(@as(c_int, 0), c.mkdir(target_z, 0o700));
    try std.testing.expectEqual(@as(c_int, 0), c.symlink(target_z, source_z));

    const completion = try runDirectory(allocator, source, destination);
    defer {
        directory.discard(null, completion.operation_kind, completion.input, completion.continuation, completion.result);
    }
    try std.testing.expectEqual(executor.WorkResult.failed, completion.outcome);
}

test "stale successful directory completion removes only its empty directory" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    defer cleanupDirectory(temp);

    const source = try join(allocator, temp, "source");
    defer allocator.free(source);
    defer cleanupDirectory(source);
    const destination = try join(allocator, temp, "destination");
    defer allocator.free(destination);
    const source_z = try allocZ(allocator, source);
    defer allocator.free(source_z);
    const destination_z = try allocZ(allocator, destination);
    defer allocator.free(destination_z);
    try std.testing.expectEqual(@as(c_int, 0), c.mkdir(source_z, 0o700));

    const completion = try runDirectory(allocator, source, destination);
    try std.testing.expectEqual(executor.WorkResult.completed, completion.outcome);
    directory.discard(
        null,
        completion.operation_kind,
        completion.input,
        completion.continuation,
        completion.result,
    );

    const fd = c.open(destination_z, c.O_RDONLY | c.O_DIRECTORY | c.O_CLOEXEC);
    try std.testing.expect(fd < 0);
}

test "a deferred-sync directory is created and keeps its merge flag" {
    const allocator = std.testing.allocator;
    var temp_buffer: [256]u8 = undefined;
    const temp = try makeTempDir(&temp_buffer);
    defer cleanupDirectory(temp);

    const source = try join(allocator, temp, "source");
    defer allocator.free(source);
    defer cleanupDirectory(source);
    const destination = try join(allocator, temp, "destination");
    defer allocator.free(destination);
    defer cleanupDirectory(destination);
    const source_z = try allocZ(allocator, source);
    defer allocator.free(source_z);
    try std.testing.expectEqual(@as(c_int, 0), c.mkdir(source_z, 0o700));
    const destination_z = try allocZ(allocator, destination);
    defer allocator.free(destination_z);
    try std.testing.expectEqual(@as(c_int, 0), c.mkdir(destination_z, 0o700));

    // An existing folder is merged only when the input says so.
    var done = directory.execute(allocator, .{
        .token = .{ .job_id = 1, .operation_id = 1, .generation = 1 },
        .operation_kind = .create_directory,
        .input = try directory.makeDeferredInput(allocator, source, destination, true, null),
    });
    defer {
        directory.complete(null, done.token, done.outcome, done.result);
        done.input.deinit();
    }
    try std.testing.expectEqual(executor.WorkResult.completed, done.outcome);
}
