//! Literal symlink creation for the Files I/O executor.
//!
//! The input payload contains a NUL-terminated target followed by a
//! NUL-terminated absolute destination path. The target is never resolved.
const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("c_gfx");
const executor = @import("io_executor.zig");
const syncDescriptor = @import("io_common.zig").syncDescriptor;

const collision_tag: u8 = 1;
const created_tag: u8 = 2;
const authorized_source_tag: u8 = 3;

const Paths = struct {
    target: [*:0]const u8,
    destination: []const u8,
    deferred_sync: bool,
    source: ?[*:0]const u8 = null,
};

/// Build immutable operation input. Targets remain literal byte strings.
pub fn makeInput(
    allocator: Allocator,
    target: []const u8,
    destination_path: []const u8,
) !executor.OwnedPayload {
    if (target.len == 0 or destination_path.len == 0) return error.InvalidPath;
    if (std.mem.indexOfScalar(u8, target, 0) != null or
        std.mem.indexOfScalar(u8, destination_path, 0) != null)
    {
        return error.InvalidPath;
    }
    if (destination_path[0] != '/') return error.InvalidPath;

    const bytes = try allocator.alloc(
        u8,
        target.len + 1 + destination_path.len + 2,
    );
    errdefer allocator.free(bytes);
    @memcpy(bytes[0..target.len], target);
    bytes[target.len] = 0;
    const destination_start = target.len + 1;
    @memcpy(bytes[destination_start..][0..destination_path.len], destination_path);
    // The last byte is the deferred-sync flag.
    bytes[bytes.len - 2] = 0;
    bytes[bytes.len - 1] = 0;
    return .{ .allocator = allocator, .bytes = bytes };
}

/// Authorization-bound copies retain the source pathname for worker checking.
/// Ordinary symlink copies keep the existing compact payload format.
pub fn makeInputWithSourceAuthorization(
    allocator: Allocator,
    target: []const u8,
    destination_path: []const u8,
    source_path: []const u8,
    deferred_sync: bool,
) !executor.OwnedPayload {
    if (source_path.len == 0 or source_path[0] != '/' or
        std.mem.indexOfScalar(u8, source_path, 0) != null)
        return error.InvalidPath;
    var input = if (deferred_sync)
        try makeDeferredInput(allocator, target, destination_path)
    else
        try makeInput(allocator, target, destination_path);
    errdefer input.deinit();
    const original = input.slice();
    const prefix_len = original.len - 1;
    const new_bytes = try allocator.alloc(u8, original.len + source_path.len + 2);
    @memcpy(new_bytes[0..prefix_len], original[0..prefix_len]);
    new_bytes[prefix_len] = authorized_source_tag;
    @memcpy(new_bytes[prefix_len + 1 ..][0..source_path.len], source_path);
    new_bytes[new_bytes.len - 2] = 0;
    new_bytes[new_bytes.len - 1] = original[original.len - 1];
    input.deinit();
    return .{ .allocator = allocator, .bytes = new_bytes };
}

/// As `makeInput`, for a job that syncs its destination once at its end
/// (`io_finalize`): the link's parent is not synced on its own.
pub fn makeDeferredInput(
    allocator: Allocator,
    target: []const u8,
    destination_path: []const u8,
) !executor.OwnedPayload {
    const input = try makeInput(allocator, target, destination_path);
    input.bytes.?[input.bytes.?.len - 1] = 1;
    return input;
}

fn parsePaths(input: *const executor.OwnedPayload) !Paths {
    const bytes = input.slice();
    const separator = std.mem.indexOfScalar(u8, bytes, 0) orelse return error.InvalidInput;
    if (separator == 0 or bytes.len <= separator + 3 or
        bytes[bytes.len - 2] != 0 or bytes[bytes.len - 1] > 1)
    {
        return error.InvalidInput;
    }
    const extra = std.mem.indexOfScalar(u8, bytes[separator + 1 .. bytes.len - 2], 0);
    var destination_end = bytes.len - 2;
    var source: ?[*:0]const u8 = null;
    if (extra) |relative_end| {
        destination_end = separator + 1 + relative_end;
        const marker_index = destination_end + 1;
        if (marker_index >= bytes.len - 2 or bytes[marker_index] != authorized_source_tag)
            return error.InvalidInput;
        const source_start = marker_index + 1;
        if (source_start >= bytes.len - 3 or bytes[source_start] != '/' or
            std.mem.indexOfScalar(u8, bytes[source_start .. bytes.len - 3], 0) != null)
            return error.InvalidInput;
        source = @ptrCast(bytes[source_start..].ptr);
    }
    const destination = bytes[separator + 1 .. destination_end];
    if (destination.len == 0 or destination[0] != '/' or
        std.mem.indexOfScalar(u8, destination, 0) != null)
    {
        return error.InvalidInput;
    }
    return .{
        .target = @ptrCast(bytes.ptr),
        .destination = destination,
        .source = source,
        .deferred_sync = bytes[bytes.len - 1] == 1,
    };
}

fn splitDestination(
    allocator: Allocator,
    destination: []const u8,
) !struct { parent: [:0]u8, name: [:0]u8 } {
    const separator = std.mem.lastIndexOfScalar(u8, destination, '/') orelse
        return error.InvalidDestination;
    const name = destination[separator + 1 ..];
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) {
        return error.InvalidDestination;
    }
    const parent = if (separator == 0) "/" else destination[0..separator];
    const parent_z = try allocator.dupeSentinel(u8, parent, 0);
    errdefer allocator.free(parent_z);
    const name_z = try allocator.dupeSentinel(u8, name, 0);
    return .{ .parent = parent_z, .name = name_z };
}

fn makeCreatedResult(
    allocator: Allocator,
    parent_fd: c_int,
    name: [:0]const u8,
    device_id: u64,
    inode_id: u64,
) ?executor.OwnedPayload {
    const bytes = allocator.alloc(u8, 21 + name.len + 1) catch return null;
    bytes[0] = created_tag;
    const raw_fd: u32 = @bitCast(parent_fd);
    for (0..4) |index| {
        bytes[1 + index] = @truncate(raw_fd >> @as(u5, @intCast(index * 8)));
    }
    for (0..8) |index| {
        const shift: u6 = @intCast(index * 8);
        bytes[5 + index] = @truncate(device_id >> shift);
        bytes[13 + index] = @truncate(inode_id >> shift);
    }
    @memcpy(bytes[21 .. 21 + name.len], name);
    bytes[bytes.len - 1] = 0;
    return .{ .allocator = allocator, .bytes = bytes };
}

fn unlinkIfOwned(
    parent_fd: c_int,
    name: [*:0]const u8,
    device_id: u64,
    inode_id: u64,
) void {
    var current_stat: c.struct_stat = undefined;
    if (c.fstatat(parent_fd, name, &current_stat, c.AT_SYMLINK_NOFOLLOW) != 0) return;
    if ((current_stat.st_mode & c.S_IFMT) != c.S_IFLNK or
        @as(u64, @intCast(current_stat.st_dev)) != device_id or
        @as(u64, @intCast(current_stat.st_ino)) != inode_id)
    {
        return;
    }
    _ = c.unlinkat(parent_fd, name, 0);
}

fn closeCreatedParent(result: *const executor.OwnedPayload, remove_link: bool) void {
    const bytes = result.slice();
    if (bytes.len < 23 or bytes[0] != created_tag or bytes[bytes.len - 1] != 0) return;

    var raw_fd: u32 = 0;
    for (0..4) |index| {
        raw_fd |= @as(u32, bytes[1 + index]) << @as(u5, @intCast(index * 8));
    }
    const parent_fd: c_int = @bitCast(raw_fd);
    if (parent_fd < 0) return;

    var device_id: u64 = 0;
    var inode_id: u64 = 0;
    for (0..8) |index| {
        const shift: u6 = @intCast(index * 8);
        device_id |= @as(u64, bytes[5 + index]) << shift;
        inode_id |= @as(u64, bytes[13 + index]) << shift;
    }

    if (remove_link) {
        const name: [*:0]const u8 = @ptrCast(bytes[21..].ptr);
        unlinkIfOwned(parent_fd, name, device_id, inode_id);
    }
    _ = c.close(parent_fd);
}

/// Create one literal symlink without resolving or following its target.
/// An existing destination produces `.waiting` for Manager conflict handling.
pub fn execute(
    allocator: Allocator,
    item_arg: executor.WorkItem,
) executor.WorkCompletion {
    var item = item_arg;
    const operation_paths = parsePaths(&item.input) catch {
        return item.completion(.failed, null);
    };
    if (item.input.expected_incarnation) |expected| {
        const source = operation_paths.source orelse return item.completion(.failed, null);
        const observed = @import("io_discovery.zig").inspectStatAt(
            c.AT_FDCWD,
            source,
        ) orelse return item.completion(.failed, null);
        if ((observed.mode & c.S_IFMT) != c.S_IFLNK or
            !@import("io_discovery.zig").matchesIncarnation(expected, observed))
            return item.completion(.failed, null);
    }
    const split = splitDestination(allocator, operation_paths.destination) catch {
        return item.completion(.failed, null);
    };
    defer allocator.free(split.parent);
    defer allocator.free(split.name);

    const parent_fd = c.open(
        split.parent,
        c.O_RDONLY | c.O_DIRECTORY | c.O_CLOEXEC | c.O_NOFOLLOW,
    );
    if (parent_fd < 0) return item.completion(.failed, null);

    if (c.symlinkat(operation_paths.target, parent_fd, split.name) != 0) {
        const failure_errno = std.c._errno().*;
        _ = c.close(parent_fd);
        if (failure_errno == c.EEXIST) {
            const result = executor.OwnedPayload.copy(allocator, &.{collision_tag}) catch
                return item.completion(.failed, null);
            return item.completion(.waiting, result);
        }
        return item.completion(.failed, null);
    }

    var created_stat: c.struct_stat = undefined;
    if (c.fstatat(parent_fd, split.name, &created_stat, c.AT_SYMLINK_NOFOLLOW) != 0) {
        _ = c.close(parent_fd);
        return item.completion(.failed, null);
    }

    const result = makeCreatedResult(
        allocator,
        parent_fd,
        split.name,
        @intCast(created_stat.st_dev),
        @intCast(created_stat.st_ino),
    ) orelse {
        unlinkIfOwned(
            parent_fd,
            split.name,
            @intCast(created_stat.st_dev),
            @intCast(created_stat.st_ino),
        );
        _ = c.close(parent_fd);
        return item.completion(.failed, null);
    };
    if (!operation_paths.deferred_sync and !syncDescriptor(parent_fd)) {
        closeCreatedParent(&result, true);
        var owned_result = result;
        owned_result.deinit();
        return item.completion(.failed, null);
    }
    return item.completion(.completed, result);
}

/// Dispose of stale operation results, removing only the link this operation created.
pub fn discard(
    _: ?*anyopaque,
    _: executor.OperationKind,
    input: executor.OwnedPayload,
    continuation: ?executor.OwnedPayload,
    result: ?executor.OwnedPayload,
) void {
    var owned_result = result;
    if (owned_result) |*payload| {
        closeCreatedParent(payload, true);
        payload.deinit();
    }
    var owned_continuation = continuation;
    if (owned_continuation) |*payload| payload.deinit();
    var owned_input = input;
    owned_input.deinit();
}

/// Accepted results keep the symlink and release the parent descriptor.
pub fn complete(
    _: ?*anyopaque,
    _: executor.WorkToken,
    _: executor.WorkResult,
    result: ?executor.OwnedPayload,
) void {
    var owned_result = result;
    if (owned_result) |*payload| {
        closeCreatedParent(payload, false);
        payload.deinit();
    }
}
