//! org.freedesktop.ScreenSaver: idle inhibition over the session bus.
//!
//! Chromium creates its idle-inhibit-v1 inhibitor only on a window that has
//! pointer or keyboard focus when playback starts, and never retries, so a
//! video that resumes while the pointer is elsewhere would let the display
//! blank. It also calls this interface when the name has an owner, as do SDL,
//! mpv, VLC and xdg-desktop-portal-gtk's Inhibit backend (Firefox, Flatpak).
//! Inhibitors go when their sender leaves the bus. The classic session and the
//! native one each say what they do about them (`Port`).
const std = @import("std");
const dbus = @import("dbus");
const wire = dbus.wire;
const gpa = std.heap.c_allocator;
const log = std.log.scoped(.screensaver_service);

const bus_name = "org.freedesktop.ScreenSaver";
/// KDE serves both; older clients use the short path.
const object_paths = .{ "/org/freedesktop/ScreenSaver", "/ScreenSaver" };
const dbus_name = "org.freedesktop.DBus";
const dbus_path = "/org/freedesktop/DBus";

/// The session. Has to stay in place while the connection lives.
pub const Port = struct {
    context: *anyopaque,
    /// `error.TooManyInhibitors`, or a nonzero cookie. `owner` is a unique
    /// bus name.
    inhibit: *const fn (*anyopaque, owner: []const u8, app: []const u8, reason: []const u8) anyerror!u32,
    /// Only a cookie that `owner` holds.
    release: *const fn (*anyopaque, owner: []const u8, cookie: u32) void,
    /// A client left the bus, with whatever it held.
    left: *const fn (*anyopaque, owner: []const u8) void,
    activity: *const fn (*anyopaque) void,
    /// The displays are off.
    active: *const fn (*anyopaque) bool,
    /// Every inhibitor is void.
    lost: *const fn (*anyopaque) void,
    /// We have the name, and hear of departing clients.
    serving: bool = false,
};

pub fn register(conn: *dbus.Connection, port: *Port) !void {
    inline for (object_paths) |path| {
        inline for (.{
            .{ "Inhibit", inhibit },
            .{ "UnInhibit", uninhibit },
            .{ "SimulateUserActivity", simulateUserActivity },
            .{ "GetActive", getActive },
        }) |method| {
            try conn.register(.{ .path = path, .interface = bus_name, .member = method[0], .owner = port, .callback = method[1] });
        }
    }
}

/// After Hello: follow departing clients, and only then take the name. Without
/// departures an inhibitor could outlive its client.
pub fn start(conn: *dbus.Connection, port: *Port) void {
    _ = conn.subscribe(.{ .sender = dbus_name, .path = dbus_path, .interface = dbus_name, .member = "NameOwnerChanged", .owner = port, .callback = nameOwnerChanged }, port, following) catch |err|
        log.warn("cannot follow bus clients ({t}); not serving {s}", .{ err, bus_name });
}

/// The connection is gone, or another process has the name: nobody can take
/// back what they asked for here.
pub fn stop(port: *Port) void {
    if (!port.serving) return;
    port.serving = false;
    port.lost(port.context);
}

fn following(owner: ?*anyopaque, conn: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
    const msg = result catch |err| return log.warn("cannot follow bus clients ({t}); not serving {s}", .{ err, bus_name });
    if (msg.headers.error_name) |name| return log.warn("cannot follow bus clients ({s}); not serving {s}", .{ name, bus_name });
    // A restarted compositor takes the name over from the instance it replaces.
    _ = conn.requestName(bus_name, 7, owner, onRequestName) catch |err|
        log.warn("RequestName {s} failed: {t}", .{ bus_name, err });
}

fn onRequestName(owner: ?*anyopaque, _: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
    const msg = result catch |err| return log.warn("RequestName {s} reply failed: {t}", .{ bus_name, err });
    if (msg.headers.error_name) |name| return log.warn("RequestName {s} refused: {s}", .{ bus_name, name });
    var body = msg.body;
    const code = body.uint32() catch return;
    // 1 primary owner, 4 already owner; 3 = exists (DO_NOT_QUEUE).
    if (code == 1 or code == 4) portOf(owner).serving = true else log.info("{s} is served by another process", .{bus_name});
}

/// Calls can also come to our unique name, before we have the other one or
/// after we lost it. Whoever has it answers those.
fn refused(port: *const Port, conn: *dbus.Connection, msg: wire.Message) !bool {
    if (port.serving) return false;
    try conn.replyError(msg, "org.freedesktop.DBus.Error.NotSupported", "Not the screen saver of this session");
    return true;
}

fn portOf(owner: ?*anyopaque) *Port {
    return @ptrCast(@alignCast(owner.?));
}

fn inhibit(owner: ?*anyopaque, conn: *dbus.Connection, msg: wire.Message) !void {
    const port = portOf(owner);
    if (try refused(port, conn, msg)) return;
    if (!std.mem.eql(u8, msg.headers.signature, "ss")) return error.InvalidArguments;
    const sender = msg.headers.sender orelse return error.InvalidArguments;
    var reader = msg.body;
    const app = try reader.string();
    const reason = try reader.string();
    try reader.done();
    const cookie = port.inhibit(port.context, sender, app, reason) catch |err| switch (err) {
        error.TooManyInhibitors => {
            try conn.replyError(msg, "org.freedesktop.DBus.Error.LimitsExceeded", "Too many inhibitors");
            return;
        },
        else => return err,
    };
    var body: wire.Writer = .{ .allocator = gpa };
    defer body.deinit();
    try body.uint32(cookie);
    try conn.reply(msg, "u", &body);
}

fn uninhibit(owner: ?*anyopaque, conn: *dbus.Connection, msg: wire.Message) !void {
    const port = portOf(owner);
    if (try refused(port, conn, msg)) return;
    if (!std.mem.eql(u8, msg.headers.signature, "u")) return error.InvalidArguments;
    const sender = msg.headers.sender orelse return error.InvalidArguments;
    var reader = msg.body;
    const cookie = try reader.uint32();
    try reader.done();
    // Unknown or foreign cookies succeed silently, as on KDE.
    port.release(port.context, sender, cookie);
    const empty: wire.Writer = .{ .allocator = gpa };
    try conn.reply(msg, "", &empty);
}

fn simulateUserActivity(owner: ?*anyopaque, conn: *dbus.Connection, msg: wire.Message) !void {
    const port = portOf(owner);
    if (try refused(port, conn, msg)) return;
    if (msg.headers.signature.len != 0) return error.InvalidArguments;
    port.activity(port.context);
    const empty: wire.Writer = .{ .allocator = gpa };
    try conn.reply(msg, "", &empty);
}

fn getActive(owner: ?*anyopaque, conn: *dbus.Connection, msg: wire.Message) !void {
    const port = portOf(owner);
    if (try refused(port, conn, msg)) return;
    if (msg.headers.signature.len != 0) return error.InvalidArguments;
    var body: wire.Writer = .{ .allocator = gpa };
    defer body.deinit();
    try body.boolean(port.active(port.context));
    try conn.reply(msg, "b", &body);
}

fn nameOwnerChanged(owner: ?*anyopaque, _: *dbus.Connection, msg: wire.Message) anyerror!void {
    if (!std.mem.eql(u8, msg.headers.signature, "sss")) return;
    var reader = msg.body;
    const name = try reader.string();
    _ = try reader.string();
    const new_owner = try reader.string();
    const port = portOf(owner);
    // Our own arrival is reported before the answer to RequestName, so once we
    // serve, any change of the name means that it is someone else's.
    if (std.mem.eql(u8, name, bus_name)) return stop(port);
    if (new_owner.len == 0 and name.len > 0 and name[0] == ':') port.left(port.context, name);
}
