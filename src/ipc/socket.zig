//! What every IPC listener checks before a client may speak: the socket's
//! directory is private, the peer has our uid, and a sandboxed peer is known
//! as one. Shared by the wlroots and native backends; no compositor imports.
const std = @import("std");
const platform = @import("platform");

const log = std.log.scoped(.ipc);
const c = std.posix.system;

pub fn closeFd(fd: std.posix.fd_t) void {
    _ = c.close(fd);
}

fn fileExists(path: []const u8) bool {
    var buf: [108:0]u8 = undefined;
    if (path.len >= buf.len) return false;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return c.access(&buf, 0) == 0;
}

pub fn unlinkFile(path: []const u8) void {
    var buf: [108:0]u8 = undefined;
    if (path.len >= buf.len) return;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    _ = c.unlink(&buf);
}

pub const IpcError = error{
    NoRuntimeDir,
    RuntimeDirNotPrivate,
    SocketPathTooLong,
    SocketPathCollision,
    SocketCreateFailed,
    BindFailed,
    ListenFailed,
    EventLoopFailed,
    OutOfMemory,
};

/// Binds and listens at `socket_path`, which must be free, in a private directory.
pub fn listen(socket_path: []const u8) IpcError!std.posix.fd_t {
    if (socket_path.len >= 107) return error.SocketPathTooLong;
    try requirePrivateDir(std.fs.path.dirname(socket_path) orelse ".");

    if (fileExists(socket_path)) {
        log.err("socket path already exists: {s}", .{socket_path});
        return error.SocketPathCollision;
    }

    const sock_type = std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC;
    const listener_fd = c.socket(std.posix.AF.UNIX, sock_type, 0);
    if (listener_fd < 0) return error.SocketCreateFailed;
    errdefer closeFd(listener_fd);

    var addr: std.posix.sockaddr.un = .{ .family = std.posix.AF.UNIX, .path = undefined };
    @memset(&addr.path, 0);
    @memcpy(addr.path[0..socket_path.len], socket_path);

    const path_len = socket_path.len;
    const addr_len = @as(std.posix.socklen_t, @intCast(@offsetOf(std.posix.sockaddr.un, "path") + path_len + 1));
    // Create the socket 0600 rather than chmod it afterwards, which would
    // leave it connectable with the umask's mode in between.
    const old_umask = std.c.umask(0o177);
    const bound = c.bind(listener_fd, @ptrCast(&addr), addr_len);
    _ = std.c.umask(old_umask);
    if (bound < 0) return error.BindFailed;
    errdefer unlinkFile(socket_path);

    if (c.listen(listener_fd, 16) < 0) return error.ListenFailed;

    return listener_fd;
}

/// The socket's directory must belong to this uid and deny group and others,
/// as `$XDG_RUNTIME_DIR` does; the socket mode alone does not stop another
/// user from replacing it between sessions.
fn requirePrivateDir(dir: []const u8) IpcError!void {
    var buf: [108:0]u8 = undefined;
    if (dir.len >= buf.len) return error.SocketPathTooLong;
    @memcpy(buf[0..dir.len], dir);
    buf[dir.len] = 0;
    const info = platform.fs.stat(&buf) orelse return error.NoRuntimeDir;
    if (info.uid != c.getuid() or info.mode & 0o077 != 0) {
        log.err("IPC socket directory {s} is not private to this uid", .{dir});
        return error.RuntimeDirNotPrivate;
    }
}

pub const SandboxCaller = struct {
    app_id: ?[]const u8 = null,
    engine: ?[]const u8 = "org.flatpak",
};

pub fn parseFlatpakAppId(content: []const u8) ?[]const u8 {
    var in_application_section = false;
    var line_it = std.mem.splitScalar(u8, content, '\n');
    while (line_it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#' or line[0] == ';') continue;
        if (line[0] == '[' and line[line.len - 1] == ']') {
            const section = std.mem.trim(u8, line[1 .. line.len - 1], " \t");
            in_application_section = std.mem.eql(u8, section, "Application");
            continue;
        }
        if (in_application_section) {
            if (std.mem.indexOfScalar(u8, line, '=')) |eq_idx| {
                const key = std.mem.trim(u8, line[0..eq_idx], " \t");
                if (std.mem.eql(u8, key, "name")) {
                    var val = std.mem.trim(u8, line[eq_idx + 1 ..], " \t\r");
                    if (val.len >= 2 and val[0] == '"' and val[val.len - 1] == '"') {
                        val = val[1 .. val.len - 1];
                    }
                    if (val.len > 0) return val;
                }
            }
        }
    }
    return null;
}

/// Has the process that made the connection exited (a zombie counts), or is it
/// unknown? Without a pidfd from the socket this asks about the credentials'
/// pid, which a reuse could have handed to another process.
fn peerGone(process: ?platform.child.Handle, pid: i32) bool {
    return if (process) |handle| handle.exited() else !platform.child.exists(pid);
}

/// Null means "not sandboxed". `error.Unclassifiable` is a connector that is
/// gone or that this process cannot see: its credentials outlive it, and a
/// child that inherited the socket (and the sandbox) may still be writing, so
/// nothing can be said and the connection is refused.
pub fn detectSandbox(pid: i32, client_fd: c_int, allocator: std.mem.Allocator) error{Unclassifiable}!?SandboxCaller {
    // SO_PEERCRED gives pid 0 for a process in a pid namespace we cannot see.
    if (pid <= 0) return error.Unclassifiable;

    const process: ?platform.child.Handle = platform.child.Handle.peer(client_fd) orelse platform.child.Handle.open(pid) catch null;
    defer if (process) |handle| handle.close();
    if (peerGone(process, pid)) return error.Unclassifiable;

    var proc_buf: [64]u8 = undefined;
    const proc_path = std.fmt.bufPrintSentinel(&proc_buf, "/proc/{d}", .{pid}, 0) catch return null;

    const proc_fd = c.open(proc_path.ptr, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true });
    // Alive but without a /proc entry: no procfs here, so there is nothing to read.
    if (proc_fd < 0) return if (peerGone(process, pid)) error.Unclassifiable else null;
    defer closeFd(proc_fd);

    const file_fd = c.openat(proc_fd, "root/.flatpak-info", .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (file_fd < 0) {
        const err = std.posix.errno(file_fd);
        if (err == .NOENT) return if (peerGone(process, pid)) error.Unclassifiable else null;
        return .{ .app_id = null, .engine = "org.flatpak" };
    }
    defer closeFd(file_fd);

    // The peer must still be the process whose root we read.
    const present = if (process) |handle| handle.alive() else platform.child.exists(pid);
    if (!present) return .{ .app_id = null, .engine = "org.flatpak" };

    var buf: [16 * 1024]u8 = undefined;
    const nread = c.read(file_fd, &buf, buf.len);
    if (nread <= 0) {
        return .{ .app_id = null, .engine = "org.flatpak" };
    }
    const content = buf[0..@intCast(nread)];

    const parsed_id = parseFlatpakAppId(content);
    const app_id = if (parsed_id) |id| (allocator.dupe(u8, id) catch null) else null;
    return .{
        .app_id = app_id,
        .engine = "org.flatpak",
    };
}

test "parseFlatpakAppId parses application name" {
    const info =
        \\# Flatpak info sample
        \\[Application]
        \\name=org.example.App
        \\runtime=runtime/org.freedesktop.Platform/x86_64/23.08
    ;
    try std.testing.expectEqualStrings("org.example.App", parseFlatpakAppId(info).?);

    const quoted =
        \\[Context]
        \\shared=network;
        \\
        \\[Application]
        \\name = "com.obsproject.Studio"
    ;
    try std.testing.expectEqualStrings("com.obsproject.Studio", parseFlatpakAppId(quoted).?);

    const no_app =
        \\[Runtime]
        \\name=org.freedesktop.Platform
    ;
    try std.testing.expect(parseFlatpakAppId(no_app) == null);

    const empty = "";
    try std.testing.expect(parseFlatpakAppId(empty) == null);
}
