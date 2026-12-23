// Starts a stand-in Xwayland that reports what it inherited, and checks the
// Xauthority records with libXau. The original C passed the same test
// through an adapter.
const std = @import("std");
const Launch = @import("launch");
const c = @import("c_xserver");
const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;
const a = std.testing.allocator;

// Reports arguments, environment, signal state and descriptors on stdout
// (the Wayland socket) and answers like the real server on the others.
const program =
    \\#!/bin/sh
    \\exec 7>&3
    \\printf '%s\n' "$@" "environment $FIXTURE" >&7
    \\sed -n 's/^SigBlk:[^0-9a-f]*/blocked /p;s/^SigIgn:[^0-9a-f]*/ignored /p' /proc/self/status >&7
    \\for fd in /proc/$$/fd/*; do [ -L $fd ] || continue; case ${fd##*/} in 3|4|5) echo "open ${fd##*/} $(readlink $fd | cut -d: -f1)";; 0|1|2|7|10|255) ;; *) echo "leaked ${fd##*/}";; esac; done >&7
    \\printf wm >&4
    \\echo 42 >&5
;

fn descriptors() usize {
    var count: usize = 0;
    for (0..64) |fd| count += @intFromBool(c.fcntl(@intCast(fd), c.F_GETFD) >= 0);
    return count;
}

fn readAll(fd: c_int, buffer: []u8) []u8 {
    defer _ = c.close(fd);
    var size: usize = 0;
    while (true) {
        const count = c.read(fd, buffer[size..].ptr, buffer.len - size);
        if (count <= 0) return buffer[0..size];
        size += @intCast(count);
    }
}

fn expectRecord(path: [*:0]const u8, number: []const u8, cookie: []const u8) !void {
    const file = c.fopen(path, "rb").?;
    defer _ = c.fclose(file);
    const record = c.XauReadAuth(file) orelse return error.NoRecord;
    defer c.XauDisposeAuth(record);
    var hostname: [256]u8 = undefined;
    _ = c.gethostname(&hostname, hostname.len);
    try expect(record.*.family == c.FamilyLocal);
    try expectEqualStrings(std.mem.sliceTo(&hostname, 0), record.*.address[0..record.*.address_length]);
    try expectEqualStrings(number, if (record.*.number_length == 0) "" else record.*.number[0..record.*.number_length]);
    try expectEqualStrings("MIT-MAGIC-COOKIE-1", record.*.name[0..record.*.name_length]);
    try expectEqualStrings(cookie, record.*.data[0..record.*.data_length]);
    try expect(c.XauReadAuth(file) == null);
}

fn start(glamor: bool) !void {
    const before = descriptors();
    var launch: Launch = .{ .glamor = glamor };
    const cookie = "\x00\x01cookie of 16\xff\n".*;
    const env = [_:null]?[*:0]const u8{ "FIXTURE=kept", "PATH=/usr/bin:/bin" };
    const pid = try launch.spawn(&cookie, &env);
    try expect(descriptors() == before + 3);
    const path = launch.authority.?;
    const info = try std.Io.Dir.cwd().statFile(std.testing.io, std.mem.span(path), .{});
    try expect(info.permissions.toMode() & 0o777 == 0o600);
    try expectRecord(path, "", &cookie);

    var buffer: [2048]u8 = undefined;
    var expected: [2048]u8 = undefined;
    try expectEqualStrings(try std.fmt.bufPrint(&expected,
        \\-rootless
        \\{s}
        \\-nolisten
        \\tcp
        \\-noreset
        \\-auth
        \\{s}
        \\-wm
        \\4
        \\-displayfd
        \\5
        \\environment kept
        \\blocked 0000000000000000
        \\ignored 0000000000000000
        \\open 3 socket
        \\open 4 socket
        \\open 5 pipe
        \\
    , .{ if (glamor) "-glamor\ngl\n-iglx" else "-shm\n-extension\nGLX", path }), readAll(launch.wayland, &buffer));
    try expectEqualStrings("wm", readAll(launch.wm, &buffer));
    try expectEqualStrings("42\n", readAll(launch.ready, &buffer));
    var status: c_int = undefined;
    try expect(std.c.waitpid(pid, &status, 0) == pid and status == 0);

    try launch.scopeAuthority("42");
    try expectRecord(path, "42", &cookie);
    // A scoped record is never widened to another display.
    try std.testing.expectError(error.XauthorityFailed, launch.scopeAuthority("43"));
    try expectRecord(path, "42", &cookie);
    const copy = try a.dupeSentinel(u8, std.mem.span(path), 0);
    defer a.free(copy);
    launch.closeAuthority();
    launch.closeAuthority();
    try expect(launch.authority == null and c.access(copy, c.F_OK) != 0);
    try expect(descriptors() == before);
}

fn expectFailure(reason: anyerror) !void {
    const before = descriptors();
    var launch: Launch = .{};
    const env = [_:null]?[*:0]const u8{};
    try std.testing.expectError(reason, launch.spawn(&@splat(1), &env));
    try expect(launch.authority == null and descriptors() == before);
}

test "the X server inherits only its own connections and leaves nothing behind" {
    var template = "/tmp/rediwm-xlaunch-XXXXXX".*;
    const root: [*:0]u8 = c.mkdtemp(&template) orelse return error.SkipZigTest;
    defer _ = c.rmdir(root);
    const binary = try std.fmt.allocPrintSentinel(a, "{s}/Xwayland", .{std.mem.span(root)}, 0);
    defer a.free(binary);
    const fd = c.open(binary, c.O_WRONLY | c.O_CREAT | c.O_CLOEXEC, @as(c_int, 0o700));
    try expect(c.write(fd, program, program.len) == program.len and c.close(fd) == 0);
    defer _ = c.unlink(binary);
    _ = c.setenv("XDG_RUNTIME_DIR", root, 1);
    _ = c.setenv("PATH", root, 1);

    // Whatever ran the test may have left descriptors open.
    for (3..256) |inherited| _ = c.fcntl(@intCast(inherited), c.F_SETFD, c.FD_CLOEXEC);

    // A background shell job starts with these ignored.
    for ([_]c_int{ c.SIGINT, c.SIGQUIT }) |signal| _ = c.signal(signal, null);
    // The child must not see the ignored and blocked signals of the desktop.
    _ = c.signal(c.SIGPIPE, @ptrFromInt(1));
    var blocked: c.sigset_t = undefined;
    _ = c.sigemptyset(&blocked);
    _ = c.sigaddset(&blocked, c.SIGCHLD);
    _ = c.sigprocmask(c.SIG_BLOCK, &blocked, null);

    // Once with the connections in the fixed range, once far above it.
    try start(false);
    var spare: [10]c_int = undefined;
    for (&spare) |*slot| slot.* = c.fcntl(2, c.F_DUPFD_CLOEXEC, @as(c_int, 3));
    try start(true);
    for (spare) |slot| _ = c.close(slot);

    _ = c.setenv("PATH", "/nonexistent", 1);
    try expectFailure(error.XwaylandStartFailed);
    _ = c.setenv("XDG_RUNTIME_DIR", "/nonexistent", 1);
    try expectFailure(error.XauthorityFailed);
    // Every authority file is gone, or this would fail.
    _ = c.unlink(binary);
    try expect(c.rmdir(root) == 0);
}
