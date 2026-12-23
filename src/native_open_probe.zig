//! Noninstalled application-open fixture. It uses production discovery and
//! launch and collects its synthetic child before exiting.
const std = @import("std");
const assoc = @import("files/associations.zig");
const native_open = @import("start_menu/open_files.zig");

const Result = struct { failed: bool = false };

fn adopt(context: ?*anyopaque, pid: std.posix.pid_t, _: []const u8) !void {
    const result_state: *Result = @ptrCast(@alignCast(context.?));
    var status: c_int = 0;
    while (true) {
        const result = std.c.waitpid(pid, &status, 0);
        if (result == pid) break;
        if (std.posix.errno(result) == .INTR) continue;
        result_state.failed = true;
        return;
    }
    const raw: u32 = @bitCast(status);
    if (!std.posix.W.IFEXITED(raw) or std.posix.W.EXITSTATUS(raw) != 0) result_state.failed = true;
}

fn testTerminalPrefix(a: std.mem.Allocator, _: std.Io, env: std.process.Environ) ![]const []const u8 {
    const executable = env.getPosix("REDIWM_TEST_NATIVE_TERMINAL") orelse return error.TerminalUnavailable;
    return a.dupe([]const u8, &.{executable});
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 3) return error.InvalidArguments;
    var result: Result = .{};
    const host: native_open.Host = .{ .io = init.io, .environ = init.minimal.environ, .context = &result, .adopt = adopt, .terminal_prefix = testTerminalPrefix, .ignore_stdin = true };
    var why: assoc.Why = .{};
    if (std.mem.eql(u8, args[1], "default")) {
        try assoc.launchDefault(host, args[2], &why);
        if (result.failed) return error.ChildFailed;
        return;
    }
    var picker = try assoc.Applications.discover(a, init.io, init.minimal.environ, args[2..], "C");
    for (picker.entries.items, 0..) |item, index| {
        if (!std.mem.eql(u8, item.id, args[1])) continue;
        var intent = try picker.launchIntent(index, true);
        picker.deinit();
        defer intent.deinit();
        try intent.execute(host, &why);
        if (result.failed) return error.ChildFailed;
        return;
    }
    picker.deinit();
    return error.ApplicationUnavailable;
}
