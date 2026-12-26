//! Native desktop terminal launches must not inherit the compositor's
//! private socket directory. Classic and explicit directory launches keep
//! their existing semantics; do not change RediTerm's general CLI policy.
const std = @import("std");

fn rediTermDirectory(argv: []const []const u8) bool {
    var index: usize = 1;
    while (index < argv.len) : (index += 1) {
        const arg = argv[index];
        // RediTerm stops parsing its own options at -e.
        if (std.mem.eql(u8, arg, "-e")) break;
        if (std.mem.eql(u8, arg, "--working-directory") or std.mem.startsWith(u8, arg, "--working-directory=")) return true;
        // A title or application ID can itself contain the option spelling.
        if (std.mem.eql(u8, arg, "--title") or std.mem.eql(u8, arg, "--app-id")) index += 1;
    }
    return false;
}

/// A bare explicitly selected emulator is also a terminal launch. For other
/// emulators with arguments we do not guess their directory-option syntax.
fn wantsHome(native: bool, bare_terminal: bool, options: std.process.SpawnOptions) bool {
    if (!native or options.cwd != .inherit or options.argv.len == 0) return false;
    // An explicitly relative executable must be resolved in the old cwd.
    // Moving the child could otherwise execute a different file under HOME.
    const executable = options.argv[0];
    if (!std.fs.path.isAbsolute(executable) and std.mem.indexOfScalar(u8, executable, '/') != null) return false;
    if (std.mem.eql(u8, std.fs.path.basename(executable), "rediwm-terminal"))
        return !rediTermDirectory(options.argv);
    return bare_terminal;
}

/// Use the session's original HOME, not a mutable child environment or PWD.
/// Keep the verified opened directory only through spawn. If HOME is missing,
/// invalid or inaccessible, retain the old launch instead of losing the app.
/// No parent-process chdir, argv rewrite, environment change or retry.
pub fn spawn(io: std.Io, native: bool, bare_terminal: bool, home: ?[]const u8, options: std.process.SpawnOptions) !std.process.Child {
    if (!wantsHome(native, bare_terminal, options)) return std.process.spawn(io, options);
    const path = home orelse return std.process.spawn(io, options);
    if (!std.fs.path.isAbsolute(path) or std.mem.indexOfScalar(u8, path, 0) != null)
        return std.process.spawn(io, options);
    var dir = std.Io.Dir.openDirAbsolute(io, path, .{}) catch |err| switch (err) {
        error.Canceled => return err,
        else => return std.process.spawn(io, options),
    };
    defer dir.close(io);
    dir.access(io, ".", .{ .execute = true }) catch |err| switch (err) {
        error.Canceled => return err,
        else => return std.process.spawn(io, options),
    };
    var child_options = options;
    child_options.cwd = .{ .dir = dir };
    return std.process.spawn(io, child_options);
}

test "only native implicit RediTerm or bare selected terminal uses HOME" {
    const expect = std.testing.expect;
    const plain: std.process.SpawnOptions = .{ .argv = &.{"/usr/bin/rediwm-terminal"} };
    try expect(wantsHome(true, false, plain));
    try expect(!wantsHome(false, false, plain));
    try expect(!wantsHome(true, false, .{ .argv = plain.argv, .cwd = .{ .path = "/tmp" } }));
    try expect(!wantsHome(true, false, .{ .argv = &.{ "rediwm-terminal", "--working-directory", "relative" } }));
    try expect(!wantsHome(true, false, .{ .argv = &.{ "rediwm-terminal", "--working-directory=relative" } }));
    try expect(wantsHome(true, false, .{ .argv = &.{ "rediwm-terminal", "--title", "--working-directory" } }));
    try expect(wantsHome(true, false, .{ .argv = &.{ "rediwm-terminal", "-e", "tool", "--working-directory", "relative" } }));
    try expect(wantsHome(true, true, .{ .argv = &.{"foot"} }));
    try expect(!wantsHome(true, false, .{ .argv = &.{"./rediwm-terminal"} }));
    try expect(!wantsHome(true, false, .{ .argv = &.{"bin/rediwm-terminal"} }));
    try expect(!wantsHome(true, true, .{ .argv = &.{"./foot"} }));
    try expect(wantsHome(true, true, .{ .argv = &.{"/usr/bin/foot"} }));
    try expect(!wantsHome(true, false, .{ .argv = &.{ "foot", "-D", "relative" } }));
    try expect(!wantsHome(true, false, .{ .argv = &.{ "/bin/sh", "-c", "rediwm-terminal" } }));
    try expect(!wantsHome(true, false, .{ .argv = &.{"rediwm-editor"} }));
}

fn assertChildCwd(program: ?[]const u8, dir: std.Io.Dir, home: ?[]const u8, native: bool, bare_terminal: bool, argv: []const []const u8, cwd: std.process.Child.Cwd, expected: []const u8) !void {
    const t = std.testing;
    const io = t.io;
    const report = try dir.realPathFileAlloc(io, ".", t.allocator);
    defer t.allocator.free(report);
    const output = try std.fs.path.join(t.allocator, &.{ report, "cwd.txt" });
    defer t.allocator.free(output);
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put("TEST_CWD_REPORT", output);
    var options: std.process.SpawnOptions = .{ .argv = argv, .cwd = cwd, .environ_map = &env };
    if (program) |path| options.exe = .{ .explicit = .{ .dir = .cwd(), .path = path } };
    var child = try spawn(io, native, bare_terminal, home, options);
    errdefer child.kill(io);
    try t.expect((try child.wait(io)).success());
    const actual = try dir.readFileAlloc(io, "cwd.txt", t.allocator, .limited(4096));
    defer t.allocator.free(actual);
    try t.expectEqualStrings(expected, std.mem.trimEnd(u8, actual, "\n"));
}

test "native terminal child gets HOME without changing the parent or explicit cwd" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home");
    try tmp.dir.createDirPath(io, "explicit");
    try tmp.dir.writeFile(io, .{
        .sub_path = "probe",
        .data = "#!/bin/sh\npwd -P > \"$TEST_CWD_REPORT\"\n",
        .flags = .{ .permissions = .fromMode(0o700) },
    });
    const probe = try tmp.dir.realPathFileAlloc(io, "probe", t.allocator);
    defer t.allocator.free(probe);
    const home = try tmp.dir.realPathFileAlloc(io, "home", t.allocator);
    defer t.allocator.free(home);
    const explicit = try tmp.dir.realPathFileAlloc(io, "explicit", t.allocator);
    defer t.allocator.free(explicit);
    const inherited = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", t.allocator);
    defer t.allocator.free(inherited);
    try t.expect(!std.mem.eql(u8, inherited, home));
    const argv = &.{"rediwm-terminal"};
    try assertChildCwd(probe, tmp.dir, home, true, false, argv, .inherit, home);
    try assertChildCwd(probe, tmp.dir, home, false, false, argv, .inherit, inherited);
    try assertChildCwd(probe, tmp.dir, home, true, false, argv, .{ .path = explicit }, explicit);
    try assertChildCwd(probe, tmp.dir, home, true, false, &.{ "rediwm-terminal", "--working-directory=relative" }, .inherit, inherited);
    try assertChildCwd(probe, tmp.dir, home, true, false, &.{"rediwm-editor"}, .inherit, inherited);
    try assertChildCwd(probe, tmp.dir, home, true, true, &.{"foot"}, .inherit, home);
    try assertChildCwd(probe, tmp.dir, null, true, false, argv, .inherit, inherited);
    try assertChildCwd(probe, tmp.dir, "relative", true, false, argv, .inherit, inherited);
    try assertChildCwd(probe, tmp.dir, probe, true, false, argv, .inherit, inherited);
    const unchanged = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", t.allocator);
    defer t.allocator.free(unchanged);
    try t.expectEqualStrings(inherited, unchanged);
}

test "relative executable retains its identity even when HOME contains a different binary" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home");
    const inherited = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", t.allocator);
    defer t.allocator.free(inherited);
    const probe_dir = try tmp.dir.realPathFileAlloc(io, ".", t.allocator);
    defer t.allocator.free(probe_dir);
    const home = try tmp.dir.realPathFileAlloc(io, "home", t.allocator);
    defer t.allocator.free(home);
    try t.expect(std.mem.startsWith(u8, probe_dir, inherited));
    try t.expect(probe_dir[inherited.len] == '/');
    const relative = probe_dir[inherited.len + 1 ..];
    var home_dir = try tmp.dir.openDir(io, "home", .{});
    defer home_dir.close(io);
    try home_dir.createDirPath(io, relative);
    for ([_][]const u8{ "rediwm-terminal", "foot" }, 0..) |name, index| {
        try tmp.dir.writeFile(io, .{
            .sub_path = name,
            .data = "#!/bin/sh\npwd -P > \"$TEST_CWD_REPORT\"\n",
            .flags = .{ .permissions = .fromMode(0o700) },
        });
        const executable = try std.fs.path.join(t.allocator, &.{ relative, name });
        defer t.allocator.free(executable);
        try home_dir.writeFile(io, .{
            .sub_path = executable,
            .data = "#!/bin/sh\nprintf 'wrong executable\\n' > \"$TEST_CWD_REPORT\"\n",
            .flags = .{ .permissions = .fromMode(0o700) },
        });
        try assertChildCwd(null, tmp.dir, home, true, index == 1, &.{executable}, .inherit, inherited);
        const dotted = try std.fmt.allocPrint(t.allocator, "./{s}", .{executable});
        defer t.allocator.free(dotted);
        try assertChildCwd(null, tmp.dir, home, true, index == 1, &.{dotted}, .inherit, inherited);
    }
}
