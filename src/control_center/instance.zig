//! One Settings window per session. A second launch hands its request (a
//! page, and the activation token that lets the window take focus) to the
//! first over a socket in `$XDG_RUNTIME_DIR` and exits.
const std = @import("std");
const wl = @import("wayland").server.wl;
const c = @import("c");
const platform = @import("platform");
const Host = @import("Host.zig");
const ControlCenter = @import("ControlCenter.zig");
const Page = @import("search_index.zig").Page;
const log = std.log.scoped(.settings);
const max_line = 1024;

pub const usage =
    \\Usage: rediwm-settings [--page PAGE | --zone N | --welcome]
    \\
    \\Open RediWM Settings, or show PAGE in the window that is already open:
    \\general, input, displays, audio, network, appearance, shortcuts, desktop,
    \\bluetooth, region, users, printers, services, power, keys, system_info.
    \\--zone shows one hybrid zone's wallpaper (n + 32 for the first zone of
    \\workspace n). --welcome shows the first-run welcome.
    \\
;

pub const Request = struct {
    page: union(enum) { current, page: Page, zone: u8, welcome } = .current,

    pub fn parse(args: anytype) ?Request {
        if (args.len == 1) return .{};
        const option = std.mem.span(args[1]);
        if (args.len == 2 and std.mem.eql(u8, option, "--welcome")) return .{ .page = .welcome };
        if (args.len != 3) return null;
        return parseParts(option, std.mem.span(args[2]));
    }

    fn parseParts(option: []const u8, value: []const u8) ?Request {
        if (std.mem.eql(u8, option, "--page")) return .{ .page = .{ .page = std.meta.stringToEnum(Page, value) orelse return null } };
        if (std.mem.eql(u8, option, "--zone")) {
            const zone = std.fmt.parseInt(u8, value, 10) catch return null;
            return if (zone == 0 or zone > 64) null else .{ .page = .{ .zone = zone } };
        }
        return null;
    }

    pub fn show(request: Request, cc: *ControlCenter) void {
        switch (request.page) {
            .current, .welcome => cc.scheduleFrame(),
            .page => |page| if (cc.is_welcome) {
                cc.leaveWelcome();
                cc.selectPage(page);
            } else cc.selectPage(page),
            .zone => |zone| {
                cc.leaveWelcome();
                @import("sections/zone_wallpaper.zig").show(cc, zone);
            },
        }
    }

    fn write(request: Request, buf: []u8, token: []const u8) ![]const u8 {
        return switch (request.page) {
            .current => std.fmt.bufPrint(buf, "show - {s}\n", .{token}),
            .welcome => std.fmt.bufPrint(buf, "welcome - {s}\n", .{token}),
            .page => |page| std.fmt.bufPrint(buf, "--page {s} {s}\n", .{ @tagName(page), token }),
            .zone => |zone| std.fmt.bufPrint(buf, "--zone {d} {s}\n", .{ zone, token }),
        };
    }
};

pub const Instance = struct {
    fd: c_int = -1,
    path: [108]u8 = @splat(0),
    source: ?*wl.EventSource = null,
    server: ?*Host = null,
    pending: ?Request = null,
    token_buf: [256]u8 = undefined,
    token_len: usize = 0,

    /// Null: another window took the request, so this process is done.
    pub fn open(environ: std.process.Environ, request: Request) ?Instance {
        var self: Instance = .{};
        const runtime = environ.getPosix("XDG_RUNTIME_DIR") orelse return self;
        const display = std.fs.path.basename(environ.getPosix("WAYLAND_DISPLAY") orelse "wayland-0");
        var addr: std.posix.sockaddr.un = .{ .family = std.posix.AF.UNIX, .path = @splat(0) };
        _ = std.fmt.bufPrint(addr.path[0 .. addr.path.len - 1], "{s}/settings.rediwm-{s}.sock", .{ runtime, display }) catch return self;
        const size: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.un);
        const kind = std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC;
        const client = c.socket(std.posix.AF.UNIX, kind, 0);
        if (client < 0) return self;
        if (std.c.connect(client, @ptrCast(&addr), size) == 0) {
            defer _ = c.close(client);
            var buf: [max_line]u8 = undefined;
            const line = request.write(&buf, environ.getPosix("XDG_ACTIVATION_TOKEN") orelse "") catch return null;
            _ = c.send(client, line.ptr, line.len, c.MSG_NOSIGNAL);
            // A window that is closing hangs up without the answer; one that
            // is only slow keeps the request.
            var wait = [_]c.struct_pollfd{.{ .fd = client, .events = c.POLLIN, .revents = 0 }};
            if (c.poll(&wait, 1, 1000 * (@import("../settings_bridge.zig").save_seconds + 2)) <= 0) return null;
            var answer: [1]u8 = undefined;
            if (c.recv(client, &answer, 1, 0) == 1) return null;
        } else {
            // Left by a window that died: nobody listens, so it can go.
            const refused = std.posix.errno(-1) == .CONNREFUSED;
            _ = c.close(client);
            if (refused) _ = c.unlink(&addr.path);
        }
        const fd = c.socket(std.posix.AF.UNIX, kind | std.posix.SOCK.NONBLOCK, 0);
        if (fd < 0) return self;
        const old_umask = std.c.umask(0o177);
        const bound = std.c.bind(fd, @ptrCast(&addr), size);
        _ = std.c.umask(old_umask);
        if (bound != 0 or c.listen(fd, 4) != 0) {
            _ = c.close(fd);
            return self;
        }
        self.fd = fd;
        self.path = addr.path;
        return self;
    }

    pub fn attach(self: *Instance, server: *Host) void {
        if (self.fd < 0) return;
        self.server = server;
        self.source = server.wl_server.loop.addFd(*Instance, self.fd, .{ .readable = true }, ready, self) catch null;
    }

    /// Before the event loop goes.
    pub fn detach(self: *Instance) void {
        if (self.source) |source| source.remove();
        self.source = null;
    }

    pub fn close(self: *Instance) void {
        if (self.fd < 0) return;
        _ = c.unlink(&self.path);
        _ = c.close(self.fd);
        self.fd = -1;
    }

    pub fn takeRequest(self: *Instance) ?Request {
        defer self.pending = null;
        return self.pending;
    }

    pub fn takeToken(self: *Instance) ?[:0]const u8 {
        if (self.token_len == 0) return null;
        defer self.token_len = 0;
        self.token_buf[self.token_len] = 0;
        return self.token_buf[0..self.token_len :0];
    }

    fn ready(fd: c_int, _: wl.EventMask, self: *Instance) c_int {
        const client = std.c.accept(fd, null, null);
        if (client < 0) return 0;
        defer _ = c.close(client);
        const peer = platform.peer.of(client) orelse return 0;
        if (peer.uid != c.getuid()) return 0;
        // The launcher writes one short line before anything else runs.
        var wait = [_]c.struct_pollfd{.{ .fd = client, .events = c.POLLIN, .revents = 0 }};
        if (c.poll(&wait, 1, 200) <= 0) return 0;
        var buf: [max_line]u8 = undefined;
        const got = c.recv(client, &buf, buf.len, 0);
        if (got <= 0) return 0;
        var parts = std.mem.splitScalar(u8, std.mem.trimEnd(u8, buf[0..@intCast(got)], "\n"), ' ');
        const option = parts.next() orelse return 0;
        if (std.mem.eql(u8, option, "inspect")) {
            if (self.server) |server| inspect(server, client) catch {};
            return 0;
        }
        const value = parts.next() orelse return 0;
        const token = parts.next() orelse "";
        self.pending = if (std.mem.startsWith(u8, option, "--")) Request.parseParts(option, value) orelse return 0 else .{};
        if (token.len < self.token_buf.len) {
            @memcpy(self.token_buf[0..token.len], token);
            self.token_len = token.len;
        }
        _ = c.send(client, "+", 1, c.MSG_NOSIGNAL);
        return 0;
    }
};

/// The visible page's widget tree, as IPC's `get_widget_tree` describes a
/// panel's: read-only, and never the contents of a field.
fn inspect(server: *Host, client: c_int) !void {
    const cc = server.input.open_control_center orelse return;
    if (server.locker != null) return;
    const tree = @import("../ipc/widget_tree.zig");
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var nodes: std.ArrayList(@import("../ipc/protocol.zig").WidgetNodeData) = .empty;
    try tree.walkWidgetTree(&cc.root, &nodes, a, "control_center", null, 0, 0, null);
    const text = try std.json.Stringify.valueAlloc(a, .{ .panel = "control_center", .page = @tagName(cc.page), .width = cc.panel_box.width, .height = cc.panel_box.height, .settled = cc.settled() and server.idle(), .widgets = nodes.items }, .{});
    // A reader that stops reading must not hold the window.
    const limit: std.posix.timeval = .{ .sec = 1, .usec = 0 };
    _ = std.c.setsockopt(client, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, &limit, @sizeOf(std.posix.timeval));
    var sent: usize = 0;
    while (sent < text.len) {
        const got = c.send(client, text.ptr + sent, text.len - sent, c.MSG_NOSIGNAL);
        if (got <= 0) return;
        sent += @intCast(got);
    }
}

test "requests survive the socket line" {
    var buf: [max_line]u8 = undefined;
    const line = try (Request{ .page = .{ .page = .network } }).write(&buf, "token");
    try std.testing.expectEqualStrings("--page network token\n", line);
    try std.testing.expect(Request.parseParts("--page", "network").?.page.page == .network);
    try std.testing.expect(Request.parseParts("--page", "nothing") == null);
    try std.testing.expect(Request.parseParts("--zone", "65") == null);
}
