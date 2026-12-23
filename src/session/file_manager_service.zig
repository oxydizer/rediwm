//! org.freedesktop.FileManager1: browsers' "show in folder" and similar calls.
//! Every request opens the folder in the File Manager chosen in Settings
//! (built-in Files by default) instead of whatever the bus would activate.
const std = @import("std");
const dbus = @import("dbus");
const wire = dbus.wire;
const Server = @import("../Server.zig");
const launch = @import("../start_menu/launch.zig");
const defaults = @import("../config_runtime/default_apps.zig");
const gpa = @import("../main.zig").gpa;
const log = std.log.scoped(.file_manager_service);

const bus_name = "org.freedesktop.FileManager1";
const object_path = "/org/freedesktop/FileManager1";
const max_folders = 8;

pub fn register(conn: *dbus.Connection, server: *Server) !void {
    inline for (.{ "ShowFolders", "ShowItems", "ShowItemProperties" }) |member| {
        try conn.register(.{ .path = object_path, .interface = bus_name, .member = member, .owner = server, .callback = show });
    }
}

pub fn requestName(conn: *dbus.Connection) void {
    // A restarted compositor takes the name over from the instance it replaces.
    _ = conn.requestName(bus_name, 7, null, onRequestName) catch |err| {
        log.warn("RequestName {s} failed: {}", .{ bus_name, err });
    };
}

fn onRequestName(_: ?*anyopaque, _: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
    const msg = result catch |err| {
        log.warn("RequestName {s} reply failed: {}", .{ bus_name, err });
        return;
    };
    if (msg.headers.error_name) |name| log.warn("RequestName {s} refused: {s}", .{ bus_name, name });
}

fn show(owner: ?*anyopaque, conn: *dbus.Connection, msg: wire.Message) !void {
    const server: *Server = @ptrCast(@alignCast(owner.?));
    if (server.locker != null or server.greeter_mode) {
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
        const path = launch.fileUriPath(a, try uris.string()) catch continue;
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
    for (folders.items) |request| open(server, a, request.folder, request.selections.items);
    const empty: wire.Writer = .{ .allocator = gpa };
    try conn.reply(msg, "", &empty);
}

/// Reveal the actual saved file; the built-in Files receives the file path,
/// while other configured managers receive its parent through the existing fallback.
pub fn revealItem(server: *Server, path: []const u8) void {
    if (server.greeter_mode or server.locker != null or server.polkit_dialog != null) return;
    const folder = std.fs.path.dirname(path) orelse return;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    open(server, arena.allocator(), folder, &.{path});
}

fn open(server: *Server, a: std.mem.Allocator, folder: []const u8, items: []const []const u8) void {
    const snapshot = server.start_menu_catalog.retainSnapshot();
    defer snapshot.release();
    const preferred = server.config.compositor.default_file_manager;
    const id = if (preferred.len > 0) preferred else "rediwm-files.desktop";
    const builtin = std.mem.eql(u8, id, "rediwm-files.desktop");
    const paths: []const []const u8 = if (builtin and items.len > 0) items else &.{folder};
    if (defaults.find(snapshot.entries, id)) |entry| {
        var uris: std.ArrayList([]const u8) = .empty;
        for (paths) |path| {
            uris.append(a, fileUri(a, path) catch return) catch return;
        }
        launch.launchUris(gpa, server, entry, uris.items) catch |err| {
            log.warn("could not open {s} in {s}: {}", .{ folder, id, err });
        };
        return;
    }
    // No desktop entry: the built-in browser still accepts grouped file paths.
    var command: std.ArrayList(u8) = .empty;
    command.appendSlice(a, "rediwm-files") catch return;
    const fallback: []const []const u8 = if (items.len > 0) items else &.{folder};
    for (fallback) |path| {
        const escaped = std.mem.replaceOwned(u8, a, path, "'", "'\\''") catch return;
        command.print(a, " '{s}'", .{escaped}) catch return;
    }
    @import("../config_runtime/actions.zig").spawnProcess(server, command.items);
}

fn fileUri(a: std.mem.Allocator, path: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "file://");
    for (path) |byte| {
        if (std.ascii.isAlphanumeric(byte) or std.mem.indexOfScalar(u8, "/-._~", byte) != null) {
            try out.append(a, byte);
        } else try out.print(a, "%{X:0>2}", .{byte});
    }
    return out.toOwnedSlice(a);
}
