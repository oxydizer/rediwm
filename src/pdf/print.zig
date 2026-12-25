//! The print helper's talk with xdg-desktop-portal. print.c forks it before the
//! sandbox is installed and has the reasons; it runs until the viewer is gone.
const std = @import("std");
const wl = @import("wayland").server.wl;
const dbus = @import("dbus");
const platform = @import("platform");
const session_address = @import("../player/session_address.zig");
const Connection = dbus.Connection;
const wire = dbus.wire;
const c = std.posix.system;
const a = std.heap.c_allocator;
const log = std.log.scoped(.print);

/// Viewer to helper.
const request_print = 'p';
/// Helper to viewer: no print portal answered, or the print job failed.
const reply_unavailable = 'u';
const reply_failed = 'f';

const portal = "org.freedesktop.portal.Desktop";
const portal_path = "/org/freedesktop/portal/desktop";
const print_interface = "org.freedesktop.portal.Print";
const request_interface = "org.freedesktop.portal.Request";
const max_name = 255;
const call_timeout_ms = 25_000;

const Phase = enum {
    idle,
    /// Reaching the bus, then the portal's current owner.
    connecting,
    /// The print dialog is open.
    preparing,
    /// The confirmed job is with the portal.
    printing,
};

const Helper = struct {
    document: c_int,
    viewer: c_int,
    title: []const u8,
    address: []const u8,
    loop: *wl.EventLoop,
    viewer_source: ?*wl.EventSource = null,
    opener: dbus.Opener = .{},
    conn: ?*Connection = null,
    phase: Phase = .idle,
    serial: u32 = 0,
    /// The portal's unique name. Only its answers count.
    owner_buf: [max_name]u8 = undefined,
    owner: []const u8 = "",
    path_buf: [512]u8 = undefined,
    path: []const u8 = "",
    /// The viewer has exited; stop once the open dialog is answered.
    closing: bool = false,
    done: bool = false,

    fn from(ptr: ?*anyopaque) *Helper {
        return @ptrCast(@alignCast(ptr.?));
    }

    fn tell(self: *Helper, code: u8) void {
        while (std.posix.errno(c.write(self.viewer, @as([*]const u8, @ptrCast(&code)), 1)) == .INTR) {}
    }

    fn finish(self: *Helper) void {
        self.phase = .idle;
        self.path = "";
        if (self.closing) self.done = true;
    }

    fn fail(self: *Helper, code: u8) void {
        self.tell(code);
        self.finish();
    }

    fn unavailable(self: *Helper, what: []const u8, reason: []const u8) void {
        log.warn("{s}: {s}", .{ what, reason });
        self.fail(reply_unavailable);
    }

    fn onViewer(_: c_int, _: wl.EventMask, self: *Helper) c_int {
        var buf: [16]u8 = undefined;
        const got = c.read(self.viewer, &buf, buf.len);
        if (got < 0) switch (std.posix.errno(got)) {
            .INTR, .AGAIN => return 0,
            else => {},
        };
        if (got <= 0) {
            if (self.viewer_source) |source| source.remove();
            self.viewer_source = null;
            self.closing = true;
            if (self.phase == .idle) self.done = true;
            return 0;
        }
        // One dialog at a time: presses while it is open do nothing.
        if (self.phase == .idle and std.mem.indexOfScalar(u8, buf[0..@intCast(got)], request_print) != null) self.start();
        return 0;
    }

    fn start(self: *Helper) void {
        self.phase = .connecting;
        if (self.conn) |conn| {
            if (!conn.closed) return self.findPortal(conn);
            conn.destroy();
            self.conn = null;
        }
        self.opener.start(a, self.loop, self.address, true, self, opened) catch |err|
            self.unavailable("no session bus", @errorName(err));
    }

    fn opened(ptr: ?*anyopaque, result: anyerror!*Connection) void {
        const self = from(ptr);
        const conn = result catch |err| return self.unavailable("no session bus", @errorName(err));
        self.conn = conn;
        conn.on_disconnect = .{ .owner = self, .callback = disconnected };
        _ = conn.hello(self, greeted) catch |err| self.unavailable("no session bus", @errorName(err));
    }

    /// An answer cannot arrive any more; the next print reconnects.
    fn disconnected(ptr: ?*anyopaque) void {
        const self = from(ptr);
        if (self.phase != .idle) self.fail(reply_failed);
    }

    fn greeted(ptr: ?*anyopaque, conn: *Connection, result: Connection.Failure!wire.Message) void {
        const self = from(ptr);
        _ = self.accept(result, "s") orelse return;
        self.watch(conn) catch |err| return self.unavailable("no session bus", @errorName(err));
        self.findPortal(conn);
    }

    /// One watch for every request: an answer may come before the reply that
    /// names its path, so `answered` compares the path itself.
    fn watch(self: *Helper, conn: *Connection) !void {
        try conn.registerSignal(.{ .interface = request_interface, .member = "Response", .owner = self, .callback = answered });
        _ = try conn.addMatch("type='signal',sender='" ++ portal ++ "',interface='" ++ request_interface ++ "',member='Response'", null, null);
    }

    /// Learns who the portal is now, starting it if it is not running. Asking for
    /// a start first would fail for a portal that runs but cannot be activated.
    fn findPortal(self: *Helper, conn: *Connection) void {
        self.askBus(conn, "GetNameOwner", foundOrMissing);
    }

    fn askBus(self: *Helper, conn: *Connection, comptime member: []const u8, callback: Connection.Callback) void {
        const starts = comptime std.mem.eql(u8, member, "StartServiceByName");
        const bus = dbus.connection;
        const failure = failure: {
            var body: wire.Writer = .{ .allocator = a };
            defer body.deinit();
            body.string(portal) catch |err| break :failure err;
            if (starts) body.uint32(0) catch |err| break :failure err;
            _ = conn.call(bus.bus_name, bus.bus_path, bus.bus_name, member, if (starts) "su" else "s", &body, self, callback, call_timeout_ms) catch |err| break :failure err;
            return;
        };
        self.unavailable("print portal", @errorName(failure));
    }

    fn foundOrMissing(ptr: ?*anyopaque, conn: *Connection, result: Connection.Failure!wire.Message) void {
        const missing = if (result) |message| message.kind == .error_reply else |_| false;
        if (missing) return from(ptr).askBus(conn, "StartServiceByName", started);
        found(ptr, conn, result);
    }

    fn started(ptr: ?*anyopaque, conn: *Connection, result: Connection.Failure!wire.Message) void {
        const self = from(ptr);
        _ = self.accept(result, "u") orelse return;
        self.askBus(conn, "GetNameOwner", found);
    }

    fn found(ptr: ?*anyopaque, conn: *Connection, result: Connection.Failure!wire.Message) void {
        const self = from(ptr);
        var message = self.accept(result, "s") orelse return;
        const name = message.body.string() catch "";
        if (name.len == 0 or name.len > max_name) return self.unavailable("print portal", "no owner");
        @memcpy(self.owner_buf[0..name.len], name);
        self.owner = self.owner_buf[0..name.len];
        // Nobody is left to print for.
        if (self.closing) return self.finish();
        self.prepare(conn) catch |err| self.unavailable("print portal", @errorName(err));
    }

    /// The reply to a call, or null once its failure is reported. A lost
    /// connection is `disconnected`'s to report.
    fn accept(self: *Helper, result: Connection.Failure!wire.Message, signature: []const u8) ?wire.Message {
        const message = result catch |err| {
            if (err != error.Disconnected) self.unavailable("print portal", @errorName(err));
            return null;
        };
        if (message.kind == .method_return and std.mem.eql(u8, message.headers.signature, signature)) return message;
        self.unavailable("print portal", message.headers.error_name orelse "unexpected reply");
        return null;
    }

    /// The request's path is known from its token, before the call.
    fn begin(self: *Helper, conn: *Connection, token_buf: []u8) ![]const u8 {
        self.serial +%= 1;
        const token = try std.fmt.bufPrint(token_buf, "rediwm_pdf{d}", .{self.serial});
        var name: [max_name]u8 = undefined;
        const sender = name[0 .. conn.unique_name.?.len - 1];
        _ = std.mem.replace(u8, conn.unique_name.?[1..], ".", "_", sender);
        self.path = try std.fmt.bufPrint(&self.path_buf, portal_path ++ "/request/{s}/{s}", .{ sender, token });
        return token;
    }

    fn prepare(self: *Helper, conn: *Connection) !void {
        var token_buf: [32]u8 = undefined;
        const token = try self.begin(conn, &token_buf);
        var body: wire.Writer = .{ .allocator = a };
        defer body.deinit();
        try body.string(""); // The viewer sends no parent window handle.
        try body.string(self.title);
        for (0..2) |_| { // Print settings and page setup.
            const defaults = try body.beginArray(8);
            try body.endArray(defaults);
        }
        const options = try body.beginArray(8);
        try option(&body, "handle_token", "s");
        try body.string(token);
        try option(&body, "supported_output_file_formats", "as");
        const formats = try body.beginArray(4);
        try body.string("pdf");
        try body.endArray(formats);
        try body.endArray(options);
        const call = try self.newCall();
        errdefer a.destroy(call);
        _ = try conn.call(portal, portal_path, print_interface, "PreparePrint", "ssa{sv}a{sv}a{sv}", &body, call, Call.returned, call_timeout_ms);
        self.phase = .preparing;
    }

    fn submit(self: *Helper, conn: *Connection, dialog: u32) !void {
        // A new open file description, so the print system reads from offset 0
        // independently of the parser's reads.
        var link: [64]u8 = undefined;
        const document = c.open(try std.fmt.bufPrintSentinel(&link, "/proc/self/fd/{d}", .{self.document}, 0), .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOCTTY = true });
        if (document < 0) return error.CannotReopenDocument;
        defer _ = c.close(document);
        var token_buf: [32]u8 = undefined;
        const token = try self.begin(conn, &token_buf);
        var body: wire.Writer = .{ .allocator = a };
        defer body.deinit();
        try body.string("");
        try body.string(self.title);
        try body.uint32(0); // The document's descriptor.
        const options = try body.beginArray(8);
        try option(&body, "handle_token", "s");
        try body.string(token);
        try option(&body, "token", "u");
        try body.uint32(dialog);
        try body.endArray(options);
        const call = try self.newCall();
        errdefer a.destroy(call);
        _ = try conn.callWithFd(portal, portal_path, print_interface, "Print", "ssha{sv}", &body, document, call, Call.returned, call_timeout_ms);
        self.phase = .printing;
    }

    fn option(body: *wire.Writer, name: []const u8, signature: []const u8) !void {
        try body.alignTo(8);
        try body.string(name);
        try body.variant(signature);
    }

    /// An answer may arrive before the method's reply. An old reply must not
    /// touch the next phase or the next request.
    const Call = struct {
        helper: *Helper,
        serial: u32,

        fn returned(ptr: ?*anyopaque, _: *Connection, result: Connection.Failure!wire.Message) void {
            const call: *Call = @ptrCast(@alignCast(ptr.?));
            const self = call.helper;
            const current = self.phase != .idle and call.serial == self.serial;
            a.destroy(call);
            if (!current) return;
            var message = self.accept(result, "o") orelse return;
            const path = message.body.objectPath() catch return;
            // A portal that ignored handle_token answers on a path of its own.
            if (std.mem.eql(u8, path, self.path) or path.len > self.path_buf.len) return;
            @memcpy(self.path_buf[0..path.len], path);
            self.path = self.path_buf[0..path.len];
        }
    };

    fn newCall(self: *Helper) !*Call {
        const call = try a.create(Call);
        call.* = .{ .helper = self, .serial = self.serial };
        return call;
    }

    fn answered(ptr: ?*anyopaque, conn: *Connection, message: wire.Message) !void {
        const self = from(ptr);
        if (self.phase != .preparing and self.phase != .printing) return;
        if (!std.mem.eql(u8, message.headers.sender orelse "", self.owner)) return;
        if (!std.mem.eql(u8, message.headers.path.?, self.path)) return;
        const answer: Answer = Answer.read(message) catch .{};
        if (self.phase == .printing) {
            // The person may still cancel (1).
            if (answer.code > 1) self.tell(reply_failed);
            return self.finish();
        }
        // A dismissed settings dialog has not submitted a job. Portals may
        // report either cancellation (1) or an otherwise ended interaction (2).
        if (answer.code != 0 or self.closing) return self.finish();
        if (answer.token == 0) return self.fail(reply_failed);
        self.submit(conn, answer.token) catch |err| {
            log.warn("cannot print: {s}", .{@errorName(err)});
            self.fail(reply_failed);
        };
    }
};

const Answer = struct {
    code: u32 = 2,
    /// Names the confirmed dialog to `Print`.
    token: u32 = 0,

    fn read(message: wire.Message) !Answer {
        if (!std.mem.eql(u8, message.headers.signature, "ua{sv}")) return error.UnexpectedAnswer;
        var body = message.body;
        var answer: Answer = .{ .code = try body.uint32() };
        var results = try body.array(8);
        while (results.offset < results.bytes.len) {
            try results.alignTo(8);
            const name = try results.string();
            const signature = try results.variant();
            if (std.mem.eql(u8, name, "token") and std.mem.eql(u8, signature, "u")) {
                answer.token = try results.uint32();
            } else try results.skip(signature);
        }
        return answer;
    }
};

/// Runs in the process print.c forked, which owns both descriptors.
export fn rediwm_pdf_print_run(document: c_int, viewer: c_int, path: [*:0]const u8) c_int {
    run(document, viewer, std.mem.span(path)) catch |err| {
        log.warn("{s}", .{@errorName(err)});
        return 1;
    };
    return 0;
}

fn run(document: c_int, viewer: c_int, path: []const u8) !void {
    platform.process.ignoreBrokenPipes();
    const environ: std.process.Environ = .{ .block = .{ .slice = std.mem.span(std.c.environ) } };
    const name = std.fs.path.basename(path);
    const loop = try wl.EventLoop.create();
    defer loop.destroy();
    var self: Helper = .{
        .document = document,
        .viewer = viewer,
        // Job titles travel as D-Bus strings, which must be UTF-8.
        .title = if (std.unicode.utf8ValidateSlice(name)) name else "Document",
        // Without an address, printing answers that no service is there.
        .address = session_address.resolve(a, environ) catch "",
        .loop = loop,
    };
    self.viewer_source = try loop.addFd(*Helper, viewer, .{ .readable = true }, Helper.onViewer, &self);
    defer {
        if (self.viewer_source) |source| source.remove();
        self.opener.cancel();
        if (self.conn) |conn| {
            conn.on_disconnect = null;
            conn.destroy();
        }
    }
    while (!self.done) try loop.dispatch(-1);
}
