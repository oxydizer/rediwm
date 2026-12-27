//! Asynchronous FileChooser backend. The browser runs out of process; its
//! request is an anonymous stdin file and its only output is a bounded JSON
//! result. No filesystem access or directory scan runs on the compositor loop.
const std = @import("std");
const wl = @import("wayland").server.wl;
const dbus = @import("dbus");
const wire = dbus.wire;
const model = @import("../files/chooser.zig");
const protocol = @import("file_chooser_protocol.zig");
const settings = @import("settings_portal_protocol.zig");
const c = @import("c");
const platform = @import("platform");
const a = std.heap.c_allocator;
const interface = "org.freedesktop.impl.portal.FileChooser";

/// What the compositor lends the service. Classic and Clint each have one.
pub const Host = struct {
    context: *anyopaque,
    io: std.Io,
    loop: *wl.EventLoop,
    /// False while the session is locked, and always in the greeter.
    available: *const fn (*anyopaque) bool,
    /// The environment of a new app; the caller frees it.
    environment: *const fn (*anyopaque) anyerror!std.process.Environ.Map,

    fn open(host: Host) bool {
        return host.available(host.context);
    }
};

const Request = struct {
    manager: *Manager,
    arena: std.heap.ArenaAllocator,
    handle: []const u8,
    options: model.Options,
    deferred: dbus.Connection.Deferred,
    fd: c_int,
    process: platform.child.Handle,
    source: ?*wl.EventSource = null,
    output: std.ArrayList(u8) = .empty,

    fn destroy(self: *Request) void {
        const conn = self.manager.conn;
        conn.unregisterMethodsByOwner(self);
        conn.releaseDeferred(&self.deferred);
        if (self.source) |source| source.remove();
        self.process.signal(.TERM) catch {};
        self.process.close();
        _ = c.close(self.fd);
        self.output.deinit(a);
        self.arena.deinit();
        for (self.manager.requests.items, 0..) |request, i| if (request == self) {
            _ = self.manager.requests.swapRemove(i);
            break;
        };
        a.destroy(self);
    }
    fn finish(self: *Request, code: u32, result: ?model.Result) void {
        defer self.destroy();
        var body: wire.Writer = .{ .allocator = a };
        defer body.deinit();
        const allowed = self.manager.host.open();
        protocol.response(&body, self.options, if (allowed) result else null, if (allowed) code else 1) catch {
            self.manager.conn.replyErrorDeferred(&self.deferred, "org.freedesktop.portal.Error.Failed", "Invalid chooser result") catch {};
            return;
        };
        self.manager.conn.replyDeferred(&self.deferred, "ua{sv}", &body) catch {};
    }
    fn readable(fd: c_int, _: wl.EventMask, self: *Request) c_int {
        while (true) {
            var buf: [8192]u8 = undefined;
            const got = c.read(fd, &buf, buf.len);
            if (got < 0) switch (std.posix.errno(got)) {
                .INTR => continue,
                .AGAIN => return 0,
                else => {
                    self.finish(2, null);
                    return 0;
                },
            };
            if (got == 0) {
                const parsed = std.json.parseFromSlice(model.Result, a, self.output.items, .{}) catch {
                    self.finish(1, null);
                    return 0;
                };
                defer parsed.deinit();
                self.finish(if (parsed.value.paths.len == 0) 1 else 0, if (parsed.value.paths.len == 0) null else parsed.value);
                return 0;
            }
            if (self.output.items.len + @as(usize, @intCast(got)) > 1024 * 1024) {
                self.finish(2, null);
                return 0;
            }
            self.output.appendSlice(a, buf[0..@intCast(got)]) catch {
                self.finish(2, null);
                return 0;
            };
        }
    }
};
pub const Manager = struct {
    host: Host,
    conn: *dbus.Connection,
    requests: std.ArrayList(*Request) = .empty,

    /// The caller owns `conn.on_disconnect` and calls `connectionLost` from it.
    pub fn create(host: Host, conn: *dbus.Connection) !*Manager {
        const self = try a.create(Manager);
        errdefer a.destroy(self);
        self.* = .{ .host = host, .conn = conn };
        errdefer {
            conn.unregisterMethodsByOwner(self);
            conn.unregisterSignalsByOwner(self);
        }
        inline for (.{ "OpenFile", "SaveFile", "SaveFiles" }) |member| try conn.register(.{ .path = settings.object_path, .interface = interface, .member = member, .owner = self, .callback = open });
        inline for (.{ "Get", "GetAll" }) |member| try conn.register(.{ .path = settings.object_path, .interface = "org.freedesktop.DBus.Properties", .member = member, .owner = self, .callback = properties });
        try conn.registerSignal(.{ .sender = "org.freedesktop.DBus", .interface = "org.freedesktop.DBus", .member = "NameOwnerChanged", .owner = self, .callback = ownerChanged });
        return self;
    }
    pub fn start(self: *Manager) void {
        _ = self.conn.addMatch("type='signal',sender='org.freedesktop.DBus',interface='org.freedesktop.DBus',member='NameOwnerChanged'", null, null) catch {};
    }
    pub fn connectionLost(self: *Manager) void {
        while (self.requests.items.len > 0) self.requests.items[0].destroy();
    }
    pub fn destroy(self: *Manager) void {
        self.connectionLost();
        self.requests.deinit(a);
        self.conn.unregisterMethodsByOwner(self);
        self.conn.unregisterSignalsByOwner(self);
        a.destroy(self);
    }
};
fn ownerChanged(owner: ?*anyopaque, _: *dbus.Connection, msg: wire.Message) !void {
    const self: *Manager = @ptrCast(@alignCast(owner.?));
    var reader = msg.body;
    const name = try reader.string();
    _ = try reader.string();
    const next = try reader.string();
    if (next.len != 0) return;
    var i: usize = 0;
    while (i < self.requests.items.len) {
        const requests = self.requests.items[i];
        if (std.mem.eql(u8, requests.deferred.sender, name)) requests.destroy() else i += 1;
    }
}
fn close(owner: ?*anyopaque, conn: *dbus.Connection, msg: wire.Message) !void {
    const request: *Request = @ptrCast(@alignCast(owner.?));
    if (!std.mem.eql(u8, msg.headers.sender orelse "", request.deferred.sender)) {
        try conn.replyError(msg, "org.freedesktop.DBus.Error.AccessDenied", "Request belongs to another caller");
        return;
    }
    const empty: wire.Writer = .{ .allocator = a };
    try conn.reply(msg, "", &empty);
    request.finish(1, null);
}

fn open(owner: ?*anyopaque, conn: *dbus.Connection, msg: wire.Message) !void {
    const self: *Manager = @ptrCast(@alignCast(owner.?));
    if (!self.host.open() or self.requests.items.len >= 16) {
        try conn.replyError(msg, "org.freedesktop.portal.Error.NotAllowed", "File chooser is unavailable");
        return;
    }
    if (!std.mem.eql(u8, msg.headers.signature, "osssa{sv}")) return error.InvalidArguments;
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const alloc = arena.allocator();
    var reader = msg.body;
    const handle = try alloc.dupe(u8, try reader.string());
    for (self.requests.items) |request| if (std.mem.eql(u8, handle, request.handle)) return error.DuplicateRequest;
    _ = try reader.string(); // app_id belongs to the frontend, never a command.
    const parent = try alloc.dupe(u8, try reader.string());
    const title = try alloc.dupe(u8, try reader.string());
    const member = msg.headers.member orelse "";
    var opts = try protocol.options(alloc, &reader, std.mem.eql(u8, member, "SaveFile"), std.mem.eql(u8, member, "SaveFiles"));
    try reader.done();
    opts.title = title;
    opts.parent_window = parent;
    const bytes = try std.json.Stringify.valueAlloc(alloc, opts, .{});
    if (bytes.len > 1024 * 1024) return error.TooLarge;
    const input = c.memfd_create("rediwm-file-chooser", c.MFD_CLOEXEC);
    if (input < 0) return error.CreateFailed;
    defer _ = c.close(input);
    try (std.Io.File{ .handle = input, .flags = .{ .nonblocking = false } }).writeStreamingAll(self.host.io, bytes);
    if (c.lseek(input, 0, c.SEEK_SET) < 0) return error.SeekFailed;
    var env = try self.host.environment(self.host.context);
    defer env.deinit();
    var pathbuf: [platform.exe.max_path]u8 = undefined;
    const executable = platform.exe.siblingOrName(&pathbuf, "rediwm-files");
    var child = try std.process.spawn(self.host.io, .{ .argv = &.{ executable, "--chooser-stdin" }, .environ_map = &env, .stdin = .{ .file = .{ .handle = input, .flags = .{ .nonblocking = false } } }, .stdout = .pipe });
    errdefer child.kill(self.host.io);
    const process = try platform.child.Handle.open(child.id.?);
    errdefer process.close();
    const fd = child.stdout.?.handle;
    if (c.fcntl(fd, c.F_SETFL, @as(c_int, c.O_NONBLOCK)) < 0) return error.NonblockingFailed;
    const request = try a.create(Request);
    errdefer a.destroy(request);
    request.* = .{ .manager = self, .arena = arena, .handle = handle, .options = opts, .deferred = try conn.deferReply(msg), .fd = fd, .process = process };
    errdefer conn.releaseDeferred(&request.deferred);
    try conn.register(.{ .path = handle, .interface = "org.freedesktop.impl.portal.Request", .member = "Close", .owner = request, .callback = close });
    errdefer conn.unregisterMethodsByOwner(request);
    request.source = try self.host.loop.addFd(*Request, fd, .{ .readable = true }, Request.readable, request);
    errdefer request.source.?.remove();
    try self.requests.append(a, request);
    errdefer _ = self.requests.pop();
    _ = try @import("child.zig").watch(a, self.host.loop, child.id.?, null, null);
}
fn properties(_: ?*anyopaque, conn: *dbus.Connection, msg: wire.Message) !void {
    var reader = msg.body;
    const iface = try reader.string();
    const all = std.mem.eql(u8, msg.headers.member orelse "", "GetAll");
    const property = if (all) "version" else try reader.string();
    try reader.done();
    if (!std.mem.eql(u8, iface, interface) or !std.mem.eql(u8, property, "version")) {
        try conn.replyError(msg, "org.freedesktop.DBus.Error.UnknownProperty", "Unknown property");
        return;
    }
    var body: wire.Writer = .{ .allocator = a };
    defer body.deinit();
    const dict = if (all) try body.beginArray(8) else null;
    if (all) {
        try body.alignTo(8);
        try body.string("version");
    }
    try body.variant("u");
    try body.uint32(3);
    if (dict) |array| try body.endArray(array);
    try conn.reply(msg, if (all) "a{sv}" else "v", &body);
}
