//! Noninstalled worker fixture. It can access only a disposable directory
//! created for the transport test. No user vault or service activation.
const std = @import("std");
const platform = @import("platform");
const items = @import("secret_service/vault_items.zig");
const local = @import("secret_service/local_prompt.zig");
const channel = @import("secret_service/prompt_channel.zig");

pub fn main(init: std.process.Init) !void {
    try platform.process.denyDumps();
    platform.process.ignoreBrokenPipes();
    if (std.c.geteuid() == 0) return error.RunAsDesktopUser;
    const args = init.minimal.args.vector;
    if ((args.len < 4 or args.len > 7) or !std.mem.eql(u8, std.mem.span(args[1]), "--fixture-pipe")) return error.ExplicitFixtureRequired;
    const fd = try std.fmt.parseInt(c_int, std.mem.span(args[2]), 10);
    if (fd <= 2) return error.ExplicitFixtureRequired;
    const stat = platform.fs.statFd(fd) orelse return error.ExplicitFixtureRequired;
    if (stat.mode & std.posix.S.IFMT != std.posix.S.IFIFO or stat.uid != std.c.geteuid()) return error.ExplicitFixtureRequired;
    const mode_arg = std.mem.span(args[3]);
    const mode: local.Mode = if (std.mem.eql(u8, mode_arg, "--setup")) .setup else if (std.mem.eql(u8, mode_arg, "--unlock")) .unlock else return error.ExplicitFixtureRequired;
    const runtime = init.minimal.environ.getPosix("XDG_RUNTIME_DIR") orelse return error.ExplicitFixtureRequired;
    if (!std.fs.path.isAbsolute(runtime) or !std.mem.startsWith(u8, std.fs.path.basename(runtime), "rediwm-prompt-transport-"))
        return error.ExplicitFixtureRequired;
    const name = try std.fs.path.join(init.gpa, &.{ runtime, "vault" });
    defer init.gpa.free(name);
    const dir = try std.Io.Dir.cwd().openDir(init.io, name, .{ .follow_symlinks = false });
    defer dir.close(init.io);
    var store = try items.ItemStore.init(dir, init.io, init.gpa);
    defer store.deinit();
    var controller = try local.Controller.init();
    defer controller.deinit();
    const interactive = args.len >= 5 and std.mem.eql(u8, std.mem.span(args[4]), "--interactive-fixture");
    const offset: usize = if (interactive) 5 else 4;
    if (args.len != offset and args.len != offset + 2) return error.ExplicitFixtureRequired;
    const status_fd: ?c_int = if (args.len == offset + 2) blk: {
        if (!std.mem.eql(u8, std.mem.span(args[offset]), "--status-fd")) return error.ExplicitFixtureRequired;
        const result_fd = try std.fmt.parseInt(c_int, std.mem.span(args[offset + 1]), 10);
        if (result_fd <= 2 or result_fd == fd) return error.ExplicitFixtureRequired;
        const result_stat = platform.fs.statFd(result_fd) orelse return error.ExplicitFixtureRequired;
        if (result_stat.mode & std.posix.S.IFMT != std.posix.S.IFIFO or result_stat.uid != std.c.geteuid()) return error.ExplicitFixtureRequired;
        const flags_raw = std.c.fcntl(result_fd, std.posix.F.GETFL);
        if (flags_raw < 0) return error.ExplicitFixtureRequired;
        const flags: std.posix.O = @bitCast(@as(u32, @intCast(flags_raw)));
        if (flags.ACCMODE != .WRONLY) return error.ExplicitFixtureRequired;
        break :blk result_fd;
    } else null;
    defer if (status_fd) |out| {
        _ = std.c.close(out);
    };
    var status: channel.Status = .failed;
    defer if (status_fd) |out| {
        const packet = channel.encodeStatus(1, status);
        channel.writeAll(out, &packet) catch {};
    };
    const now = channel.nowMs(init.io);
    const ticket = try controller.begin(&store, mode, now);
    const result = channel.receive(fd, init.io, &controller, &store, ticket, now + (if (interactive) local.lifetime_ms else @as(u64, 2_000))) catch |err| {
        status = channel.statusForError(err);
        return err;
    };
    status = if (result) .success else .cancelled;
    if (!result) return error.FixtureCancelled;
}
