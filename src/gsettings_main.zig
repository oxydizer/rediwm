//! GSettings access for the compositor's optional desktop integrations.
const std = @import("std");
const controls = @import("config_runtime/gtk_window_controls.zig");
const proxy = @import("network/proxy_gsettings.zig");
const bridge = @import("settings_bridge.zig");

extern fn alarm(seconds: c_uint) c_uint;

pub fn main(init: std.process.Init) !void {
    // The settings service can hang. SIGALRM ends this process.
    _ = alarm(bridge.helper_seconds);
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len == 3 and std.mem.eql(u8, args[1], "write-proxy")) {
        const applied = try std.fmt.parseInt(u64, args[2], 10);
        var buffer: [4096]u8 = undefined;
        var input = std.Io.File.stdin().readerStreaming(init.io, &buffer);
        const bytes = try input.interface.allocRemaining(arena, .limited(bridge.limit));
        const config = try bridge.decode(arena, bytes);
        const order = try Order.enter(init.minimal.environ);
        if (order.newer(applied)) return;
        try proxy.write(&config);
        return order.written(applied);
    }
    if (args.len == 3) {
        const border = if (std.mem.eql(u8, args[2], "border")) true else if (std.mem.eql(u8, args[2], "buttons")) false else return error.InvalidMode;
        return controls.apply(init.io, args[1], border);
    }
    if (args.len != 2) return error.InvalidArguments;
    if (std.mem.eql(u8, args[1], "read-proxy")) {
        if (!proxy.available()) return;
        const bytes = try std.json.Stringify.valueAlloc(arena, proxy.read(), .{});
        try std.Io.File.stdout().writeStreamingAll(init.io, bytes);
    } else return error.InvalidMode;
}

/// One write at a time in this session, and none that is older than the last
/// one. A Settings window that is closing can still have some to do while the
/// next window is already open.
const Order = struct {
    fd: c_int = -1,

    /// Held until this process ends.
    fn enter(environ: std.process.Environ) !Order {
        const runtime = environ.getPosix("XDG_RUNTIME_DIR") orelse return .{};
        var path: [4096]u8 = undefined;
        const name = try std.fmt.bufPrintSentinel(&path, "{s}/rediwm-proxy.lock", .{runtime}, 0);
        const fd = std.c.open(name, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true, .NOFOLLOW = true }, @as(c_uint, 0o600));
        if (fd < 0) return error.LockFailed;
        while (std.c.flock(fd, std.posix.LOCK.EX) != 0) if (std.posix.errno(-1) != .INTR) return error.LockFailed;
        return .{ .fd = fd };
    }

    fn newer(self: Order, applied: u64) bool {
        var text: [32]u8 = undefined;
        const got = if (self.fd < 0) return false else std.c.pread(self.fd, &text, text.len, 0);
        if (got <= 0) return false;
        const last = std.fmt.parseInt(u64, std.mem.trim(u8, text[0..@intCast(got)], " \n"), 10) catch return false;
        return last > applied;
    }

    fn written(self: Order, applied: u64) !void {
        if (self.fd < 0) return;
        var text: [32]u8 = undefined;
        const line = try std.fmt.bufPrint(&text, "{d: <20}\n", .{applied});
        if (std.c.pwrite(self.fd, line.ptr, line.len, 0) != line.len) return error.LockFailed;
    }
};
