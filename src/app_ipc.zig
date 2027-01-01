//! Short, bounded requests from standalone clients. The compositor owns
//! application scopes and checks the session lock and sandbox policy.
const std = @import("std");
const c = @import("c_gfx");
const platform = @import("platform");
const a = std.heap.c_allocator;

pub fn connect(path: []const u8) !c_int {
    var address: c.struct_sockaddr_un = std.mem.zeroes(c.struct_sockaddr_un);
    if (!std.fs.path.isAbsolute(path) or path.len >= address.sun_path.len) return error.InvalidSocketPath;
    address.sun_family = c.AF_UNIX;
    @memcpy(@as([*]u8, @ptrCast(&address.sun_path))[0..path.len], path);
    const fd = c.socket(c.AF_UNIX, c.SOCK_STREAM | c.SOCK_CLOEXEC | c.SOCK_NONBLOCK, 0);
    if (fd < 0) return error.SocketFailed;
    errdefer _ = c.close(fd);
    if (std.c.connect(fd, @ptrCast(&address), @sizeOf(c.struct_sockaddr_un)) != 0) return error.CannotConnect;
    if (c.fcntl(fd, c.F_SETFL, @as(c_int, 0)) != 0) return error.SocketFailed;
    const timeout: std.posix.timeval = .{ .sec = 3, .usec = 0 };
    for ([_]c_int{ c.SO_RCVTIMEO, c.SO_SNDTIMEO }) |option| {
        if (std.c.setsockopt(fd, c.SOL_SOCKET, @intCast(option), @ptrCast(&timeout), @sizeOf(std.posix.timeval)) != 0) return error.SocketFailed;
    }
    return fd;
}

pub fn request(fd: c_int, command: []const u8, params: anytype) !void {
    const bytes = try std.json.Stringify.valueAlloc(a, .{ .version = 1, .id = "app", .command = command, .params = params }, .{});
    defer a.free(bytes);
    try platform.fs.writeAll(fd, bytes);
    try platform.fs.writeAll(fd, "\n");
}

pub fn reply(fd: c_int, buffer: []u8) ![]const u8 {
    var used: usize = 0;
    while (used < buffer.len) {
        const n = c.read(fd, buffer.ptr + used, buffer.len - used);
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        if (n <= 0) return error.NoReply;
        used += @intCast(n);
        if (std.mem.indexOfScalar(u8, buffer[0..used], '\n')) |end| return buffer[0..end];
    }
    return error.ReplyTooLarge;
}

pub fn desktop(env: std.process.Environ) !c_int {
    if (env.getPosix("REDIWM_SOCKET")) |path| return connect(path);
    const runtime = env.getPosix("XDG_RUNTIME_DIR") orelse return error.NoRuntimeDirectory;
    const display = env.getPosix("WAYLAND_DISPLAY") orelse return error.NoDisplay;
    var path: [256]u8 = undefined;
    return connect(try std.fmt.bufPrint(&path, "{s}/rediwm-{s}.sock", .{ runtime, display }));
}

pub fn call(env: std.process.Environ, command: []const u8, params: anytype) !void {
    const fd = try desktop(env);
    defer _ = c.close(fd);
    try request(fd, command, params);
    var buffer: [64 * 1024]u8 = undefined;
    const response = try std.json.parseFromSlice(std.json.Value, a, try reply(fd, &buffer), .{});
    defer response.deinit();
    if (response.value != .object) return error.InvalidReply;
    if (response.value.object.get("Err")) |err| {
        if (err == .string and std.mem.startsWith(u8, err.string, "SessionLocked")) return error.SessionLocked;
        return error.ActionRefused;
    }
    if (!response.value.object.contains("Ok")) return error.InvalidReply;
}

pub fn launch(env: std.process.Environ, argv: []const []const u8) !void {
    try call(env, "spawn", .{ .argv = argv });
}
