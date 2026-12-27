//! Opens a folder in the file manager chosen in Settings, on Classic.
const std = @import("std");
const Server = @import("../Server.zig");
const launch = @import("launch.zig");
const defaults = @import("../config_runtime/default_apps.zig");
const gpa = @import("../main.zig").gpa;
const log = std.log.scoped(.open_folder);

/// Reveal the actual saved file; the built-in Files receives the file path,
/// while other configured managers receive its parent through the existing fallback.
pub fn revealItem(server: *Server, path: []const u8) void {
    if (server.greeter_mode or server.locker != null or server.polkit_dialog != null) return;
    const folder = std.fs.path.dirname(path) orelse return;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    open(server, arena.allocator(), folder, &.{path});
}

pub fn open(server: *Server, a: std.mem.Allocator, folder: []const u8, items: []const []const u8) void {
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
