const std = @import("std");
const c = @import("c_gfx");
const platform = @import("platform");
const trash = @import("../files/trash.zig");
const Monitor = @import("trash_monitor.zig").Monitor;

fn waitFor(monitor: *const Monitor, wanted: trash.Presence) !void {
    const deadline = platform.clock.monotonicMs() + 3000;
    while (monitor.current().presence != wanted) {
        const remaining = deadline - platform.clock.monotonicMs();
        if (remaining <= 0) return error.TrashObservationTimedOut;
        var slot: c.struct_pollfd = .{ .fd = monitor.ready_fd, .events = c.POLLIN, .revents = 0 };
        if (c.poll(@ptrCast(&slot), 1, @intCast(remaining)) > 0) {
            var count: u64 = undefined;
            _ = c.read(monitor.ready_fd, &count, @sizeOf(u64));
        }
    }
}

test "Trash observes empty and full startup and external changes" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "Trash/files");
    const path = try tmp.dir.realPathFileAlloc(io, "Trash/files", a);
    defer a.free(path);
    {
        const monitor = try Monitor.start(path);
        defer monitor.stop();
        try waitFor(monitor, .empty);
        try std.testing.expect(!monitor.current().last_full);
        try tmp.dir.writeFile(io, .{ .sub_path = "Trash/files/item", .data = "" });
        try waitFor(monitor, .full);
        try std.testing.expect(monitor.current().last_full);
    }
    const monitor = try Monitor.start(path);
    defer monitor.stop();
    try waitFor(monitor, .full);
    try tmp.dir.deleteFile(io, "Trash/files/item");
    try waitFor(monitor, .empty);
    try std.testing.expect(!monitor.current().last_full);
}

test "Trash recovers from missing and unreadable directories" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const path = try std.fmt.allocPrintSentinel(a, "{s}/Trash/files", .{root}, 0);
    defer a.free(path);
    try std.testing.expectEqual(trash.Presence.unknown, trash.presence(path));

    const monitor = try Monitor.start(path);
    defer monitor.stop();
    try std.testing.expectEqual(trash.Presence.unknown, monitor.current().presence);
    try tmp.dir.createDirPath(io, "Trash/files");
    try waitFor(monitor, .empty);
    try tmp.dir.writeFile(io, .{ .sub_path = "Trash/files/item", .data = "" });
    try waitFor(monitor, .full);

    if (std.posix.system.getuid() != 0) {
        try std.testing.expectEqual(@as(c_int, 0), c.chmod(path, 0));
        defer _ = c.chmod(path, 0o700);
        try waitFor(monitor, .unknown);
        try std.testing.expect(monitor.current().last_full);
        try std.testing.expectEqual(@as(c_int, 0), c.chmod(path, 0o700));
        try waitFor(monitor, .full);
    }

    try tmp.dir.rename("Trash", tmp.dir, "Moved", io);
    try waitFor(monitor, .unknown);
    try std.testing.expect(monitor.current().last_full);
    try tmp.dir.createDirPath(io, "Trash");
    try tmp.dir.writeFile(io, .{ .sub_path = "Trash/files", .data = "" });
    try std.testing.expectEqual(trash.Presence.unknown, trash.presence(path));
    try tmp.dir.deleteFile(io, "Trash/files");
    try tmp.dir.createDirPath(io, "Trash/files");
    try waitFor(monitor, .empty);
    try std.testing.expect(!monitor.current().last_full);
}

test "Trash path uses an absolute XDG data home" {
    const a = std.testing.allocator;
    const absolute = std.process.Environ{ .block = .{ .slice = &.{"XDG_DATA_HOME=/data"} } };
    const relative = std.process.Environ{ .block = .{ .slice = &.{"XDG_DATA_HOME=relative"} } };
    const custom = try trash.filesPath(a, absolute, "/home/user");
    defer a.free(custom);
    const default = try trash.filesPath(a, relative, "/home/user");
    defer a.free(default);
    try std.testing.expectEqualStrings("/data/Trash/files", custom);
    try std.testing.expectEqualStrings("/home/user/.local/share/Trash/files", default);
}
