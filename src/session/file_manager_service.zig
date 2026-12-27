//! org.freedesktop.FileManager1: browsers' "show in folder" and similar calls.
//! Every request opens the folder in the File Manager chosen in Settings
//! (built-in Files by default) instead of whatever the bus would activate.
const std = @import("std");
const dbus = @import("dbus");
const wire = dbus.wire;
const fileUriPath = @import("../start_menu/exec.zig").fileUriPath;
const gpa = std.heap.c_allocator;
const log = std.log.scoped(.file_manager_service);

pub const bus_name = "org.freedesktop.FileManager1";
pub const object_path = "/org/freedesktop/FileManager1";
const max_folders = 8;

/// What the compositor does for the service. Classic and Clint each have one.
/// It must outlive the connection it is registered on.
pub const Host = struct {
    context: *anyopaque,
    /// False while the session is locked, and always in the greeter.
    available: *const fn (*anyopaque) bool,
    /// Opens `folder` with `items`, absolute paths inside it, selected.
    /// All of it is borrowed.
    open: *const fn (*anyopaque, []const u8, []const []const u8) void,
};

/// All or nothing: after an error, `host` may go.
pub fn register(conn: *dbus.Connection, host: *const Host) !void {
    const owner: *Host = @constCast(host);
    errdefer conn.unregisterMethodsByOwner(owner);
    inline for (.{ "ShowFolders", "ShowItems", "ShowItemProperties" }) |member| {
        try conn.register(.{ .path = object_path, .interface = bus_name, .member = member, .owner = owner, .callback = show });
    }
}

pub const Claim = enum(u32) {
    /// A restarted compositor takes the name over from the instance it replaces.
    replace = 7,
    /// Leaves a name that somebody else owns alone.
    keep = 4,
};

pub fn requestName(conn: *dbus.Connection, claim: Claim) void {
    _ = conn.requestName(bus_name, @backingInt(claim), null, onRequestName) catch |err| {
        log.warn("RequestName {s} failed: {}", .{ bus_name, err });
    };
}

fn onRequestName(_: ?*anyopaque, _: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
    var msg = result catch |err| {
        log.warn("RequestName {s} reply failed: {}", .{ bus_name, err });
        return;
    };
    if (msg.headers.error_name) |name| return log.warn("RequestName {s} refused: {s}", .{ bus_name, name });
    const code = msg.body.uint32() catch 0;
    if (code != 1 and code != 4) log.warn("{s} is already owned (code {d})", .{ bus_name, code });
}

fn show(owner: ?*anyopaque, conn: *dbus.Connection, msg: wire.Message) !void {
    const host: *const Host = @ptrCast(@alignCast(owner.?));
    if (!host.available(host.context)) {
        try conn.replyError(msg, "org.freedesktop.DBus.Error.AccessDenied", "File manager is unavailable");
        return;
    }
    if (!std.mem.eql(u8, msg.headers.signature, "ass")) return error.InvalidArguments;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var reader = msg.body;
    var uris = try reader.array(4);
    _ = try reader.string(); // startup id
    try reader.done();
    // ShowFolders names folders; the other calls name items inside one.
    const items = !std.mem.eql(u8, msg.headers.member orelse "", "ShowFolders");
    const Request = struct {
        folder: []const u8,
        selections: std.ArrayList([]const u8) = .empty,
    };
    var folders: std.ArrayList(Request) = .empty;
    while (uris.offset < uris.bytes.len) {
        const path = fileUriPath(a, try uris.string()) catch continue;
        const folder = if (items) std.fs.path.dirname(path) orelse "/" else path;
        var index: ?usize = null;
        for (folders.items, 0..) |known, i| {
            if (std.mem.eql(u8, known.folder, folder)) {
                index = i;
                break;
            }
        }
        if (index == null) {
            if (folders.items.len >= max_folders) {
                try conn.replyError(msg, "org.freedesktop.DBus.Error.LimitsExceeded", "At most eight folders per request");
                return;
            }
            try folders.append(a, .{ .folder = folder });
            index = folders.items.len - 1;
        }
        if (items) {
            const group = &folders.items[index.?].selections;
            const duplicate = for (group.items) |known| {
                if (std.mem.eql(u8, known, path)) break true;
            } else false;
            if (!duplicate) {
                if (group.items.len >= 16) {
                    try conn.replyError(msg, "org.freedesktop.DBus.Error.LimitsExceeded", "At most 16 selections per folder");
                    return;
                }
                try group.append(a, path);
            }
        }
    }
    for (folders.items) |request| host.open(host.context, request.folder, request.selections.items);
    const empty: wire.Writer = .{ .allocator = gpa };
    try conn.reply(msg, "", &empty);
}
