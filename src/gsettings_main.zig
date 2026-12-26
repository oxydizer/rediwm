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
        // Noted before anything is stored. If this process ends halfway, an
        // older value still cannot follow.
        if (!try order.take(applied)) return;
        return proxy.write(&config);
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
    fd: c_int,

    /// Held until this process ends. Without a runtime directory nothing could
    /// tell which value is newer, so nothing is stored.
    fn enter(environ: std.process.Environ) !Order {
        const runtime = environ.getPosix("XDG_RUNTIME_DIR") orelse return error.NoRuntimeDirectory;
        var path: [4096]u8 = undefined;
        const name = try std.fmt.bufPrintSentinel(&path, "{s}/rediwm-proxy.lock", .{runtime}, 0);
        const fd = std.c.open(name, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true, .NOFOLLOW = true }, @as(c_uint, 0o600));
        if (fd < 0) return error.LockFailed;
        while (std.c.flock(fd, std.posix.LOCK.EX) != 0) if (std.posix.errno(-1) != .INTR) return error.LockFailed;
        return .{ .fd = fd };
    }

    const digits = 20;

    /// False when a newer value was applied already. The note has one size, so
    /// a new one replaces the old one whole; anything else in the file is an
    /// error, and not an empty file.
    fn take(self: Order, applied: u64) !bool {
        var text: [digits + 1]u8 = undefined;
        const got = std.c.pread(self.fd, &text, text.len, 0);
        if (got < 0) return error.LockFailed;
        if (got != 0) {
            if (got != digits) return error.InvalidNote;
            for (text[0..digits]) |digit| if (!std.ascii.isDigit(digit)) return error.InvalidNote;
            const last = try std.fmt.parseInt(u64, text[0..digits], 10);
            if (last > applied) return false;
        }
        const line = try std.fmt.bufPrint(&text, "{d:0>20}", .{applied});
        if (std.c.pwrite(self.fd, line.ptr, line.len, 0) != line.len) return error.LockFailed;
        return true;
    }
};
