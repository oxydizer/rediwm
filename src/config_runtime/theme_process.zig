//! Bound the isolated theme helper in Classic, Settings and Clint.
const std = @import("std");

pub fn command(mem: std.mem.Allocator, io: std.Io, args: []const []const u8) ![]const []const u8 {
    const exe = try std.process.executableDirPathAlloc(io, mem);
    const argv = try mem.alloc([]const u8, args.len + 1);
    argv[0] = try std.fs.path.join(mem, &.{ exe, "rediwm-theme" });
    for (args, argv[1..]) |arg, *dst| {
        if (std.mem.indexOfScalar(u8, arg, 0) != null) return error.InvalidRequest;
        dst.* = try mem.dupe(u8, arg);
    }
    return argv;
}

pub fn run(mem: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, argv: []const []const u8) !std.process.RunResult {
    return std.process.run(mem, io, .{
        .argv = argv,
        .environ_map = env,
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(16384),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } },
    });
}
