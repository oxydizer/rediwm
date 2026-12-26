//! Optional rootless Xwayland owned by the native desktop. Xwayland
//! allocates a free display and listens only on local transports.
const std = @import("std");
const c = @import("c_xserver");
const Launch = @This();
const Error = error{ XwaylandStartFailed, XauthorityFailed };

pub const cookie_size = 16;
/// Descriptors of the child. Xwayland reads its Wayland socket from the
/// environment and the others from its arguments.
pub const wayland_fd = 3;
const wm_fd = 4;
const display_fd = 5;
const first_spare = 6;

/// The private Xauthority file, removed by `closeAuthority`.
authority: ?[*:0]u8 = null,
/// Our ends of a running server's connections. The caller owns them.
wayland: c_int = -1,
wm: c_int = -1,
ready: c_int = -1,
glamor: bool = false,

pub fn closeAuthority(self: *Launch) void {
    const path = self.authority orelse return;
    _ = c.unlink(path);
    c.free(path);
    self.authority = null;
}

// The stream keeps no copy of the cookie.
fn openStream(fd: c_int, mode: [*:0]const u8) Error!*c.FILE {
    const file = c.fdopen(fd, mode) orelse {
        _ = c.close(fd);
        return error.XauthorityFailed;
    };
    c.setbuf(file, null);
    return file;
}

fn writeAuthority(self: *Launch, cookie: *const [cookie_size]u8) Error!void {
    var hostname: [256]u8 = undefined;
    if (c.gethostname(&hostname, hostname.len) < 0) return error.XauthorityFailed;
    hostname[hostname.len - 1] = 0;
    // run_server verified ownership and mode and set a private umask.
    const runtime = c.getenv("XDG_RUNTIME_DIR") orelse return error.XauthorityFailed;
    const path = std.fmt.allocPrintSentinel(std.heap.c_allocator, "{s}/native-xauth-XXXXXX", .{std.mem.span(runtime)}, 0) catch return error.XauthorityFailed;
    const fd = c.mkostemp(path.ptr, c.O_CLOEXEC);
    if (fd < 0) {
        c.free(path.ptr);
        return error.XauthorityFailed;
    }
    self.authority = path.ptr;
    const file = try openStream(fd, "wb");
    var protocol = "MIT-MAGIC-COOKIE-1".*;
    var record: c.Xauth = .{
        .family = c.FamilyLocal,
        .address_length = @intCast(c.strlen(&hostname)),
        .address = &hostname,
        .name_length = protocol.len,
        .name = &protocol,
        .data_length = cookie_size,
        .data = @ptrCast(@constCast(cookie)),
    };
    const written = c.XauWriteAuth(file, &record) != 0;
    if (c.fclose(file) != 0 or !written) return error.XauthorityFailed;
}

/// Limit matching to the allocated local display before publishing the path.
pub fn scopeAuthority(self: *Launch, number: [*:0]const u8) Error!void {
    const path = self.authority orelse return error.XauthorityFailed;
    const fd = c.open(path, c.O_RDWR | c.O_CLOEXEC | c.O_NOFOLLOW);
    if (fd < 0) return error.XauthorityFailed;
    const file = try openStream(fd, "r+b");
    const scoped = scopeRecord(file, number);
    if (c.fclose(file) != 0 or !scoped) return error.XauthorityFailed;
}

fn scopeRecord(file: *c.FILE, number: [*:0]const u8) bool {
    const record = c.XauReadAuth(file) orelse return false;
    defer c.XauDisposeAuth(record);
    if (record.*.number_length != 0 or record.*.data_length != cookie_size) return false;
    if (c.fseek(file, 0, c.SEEK_SET) != 0) return false;
    var scoped = record.*;
    scoped.number = @constCast(number);
    scoped.number_length = @intCast(c.strlen(number));
    return c.XauWriteAuth(file, &scoped) != 0;
}

// Two ends of one connection. The child gets `theirs`.
const Link = struct {
    ours: c_int,
    theirs: c_int,

    fn socket() Error!Link {
        var fds: [2]c_int = undefined;
        if (c.socketpair(c.AF_UNIX, c.SOCK_STREAM | c.SOCK_CLOEXEC, 0, &fds) != 0) return error.XwaylandStartFailed;
        return .{ .ours = fds[0], .theirs = fds[1] };
    }

    fn pipe() Error!Link {
        var fds: [2]c_int = undefined;
        if (c.pipe2(&fds, c.O_CLOEXEC) != 0) return error.XwaylandStartFailed;
        return .{ .ours = fds[0], .theirs = fds[1] };
    }

    fn close(self: Link) void {
        _ = c.close(self.ours);
    }

    // Move the end away from the fixed numbers first, so that no dup2 in
    // the child replaces a descriptor that a later one still needs.
    fn inherit(self: *Link, actions: *c.posix_spawn_file_actions_t, destination: c_int) Error!void {
        if (self.theirs < first_spare) {
            const replacement = c.fcntl(self.theirs, c.F_DUPFD_CLOEXEC, @as(c_int, first_spare));
            if (replacement < 0) return error.XwaylandStartFailed;
            _ = c.close(self.theirs);
            self.theirs = replacement;
        }
        try check(c.posix_spawn_file_actions_adddup2(actions, self.theirs, destination));
    }
};

fn check(status: c_int) Error!void {
    if (status != 0) return error.XwaylandStartFailed;
}

/// Starts the server. On an error nothing is left behind.
pub fn spawn(self: *Launch, cookie: *const [cookie_size]u8, env: [*:null]const ?[*:0]const u8) Error!c.pid_t {
    errdefer self.closeAuthority();
    try self.writeAuthority(cookie);
    var wayland: Link = try .socket();
    errdefer wayland.close();
    defer _ = c.close(wayland.theirs);
    var wm: Link = try .socket();
    errdefer wm.close();
    defer _ = c.close(wm.theirs);
    var ready: Link = try .pipe();
    errdefer ready.close();
    defer _ = c.close(ready.theirs);

    var actions: c.posix_spawn_file_actions_t = undefined;
    try check(c.posix_spawn_file_actions_init(&actions));
    defer _ = c.posix_spawn_file_actions_destroy(&actions);
    try wayland.inherit(&actions, wayland_fd);
    try wm.inherit(&actions, wm_fd);
    try ready.inherit(&actions, display_fd);
    // Duplicate the three authorized connections first, then close every
    // other non-stdio descriptor in the child. Do not depend on unrelated
    // libraries or callers setting FD_CLOEXEC.
    try check(c.posix_spawn_file_actions_addclosefrom_np(&actions, first_spare));

    const pid = try self.execute(&actions, env);
    self.wayland = wayland.ours;
    self.wm = wm.ours;
    self.ready = ready.ours;
    return pid;
}

fn execute(self: *const Launch, actions: *const c.posix_spawn_file_actions_t, env: [*:null]const ?[*:0]const u8) Error!c.pid_t {
    var attributes: c.posix_spawnattr_t = undefined;
    try check(c.posix_spawnattr_init(&attributes));
    defer _ = c.posix_spawnattr_destroy(&attributes);
    var mask: c.sigset_t = undefined;
    var defaults: c.sigset_t = undefined;
    _ = c.sigemptyset(&mask);
    _ = c.sigemptyset(&defaults);
    _ = c.sigaddset(&defaults, c.SIGPIPE);
    try check(c.posix_spawnattr_setsigmask(&attributes, &mask));
    try check(c.posix_spawnattr_setsigdefault(&attributes, &defaults));
    try check(c.posix_spawnattr_setflags(&attributes, c.POSIX_SPAWN_SETSIGMASK | c.POSIX_SPAWN_SETSIGDEF));
    // Keep indirect contexts disabled even when enabling direct rendering.
    const rendering: [3][*:0]const u8 = if (self.glamor) .{ "-glamor", "gl", "-iglx" } else .{ "-shm", "-extension", "GLX" };
    const argv = [_:null]?[*:0]const u8{
        "Xwayland",   "-rootless",
        rendering[0], rendering[1],
        rendering[2], "-nolisten",
        "tcp",        "-noreset",
        "-auth",      self.authority,
        "-wm",        std.fmt.comptimePrint("{d}", .{wm_fd}),
        "-displayfd", std.fmt.comptimePrint("{d}", .{display_fd}),
    };
    var pid: c.pid_t = undefined;
    const status = c.posix_spawnp(&pid, argv[0], actions, &attributes, @ptrCast(&argv), @ptrCast(env));
    if (status == 0) return pid;
    std.debug.print("cannot start Xwayland: {s}\n", .{std.mem.span(c.strerror(status))});
    return error.XwaylandStartFailed;
}
