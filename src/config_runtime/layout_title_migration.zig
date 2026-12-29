//! One-time migration: takes the window titles older versions saved out of the
//! layouts in `layouts/`. A marker in the state folder says it is done. The
//! automatic layout is read at every start anyway, so `layout_autosave.zig`
//! cleans that one itself. Runs on the layout worker, before any request.
const std = @import("std");
const layout = @import("config").workspace_layout;
const persistence = @import("../workspace_persistence.zig");
const Io = std.Io;
const log = std.log.scoped(.config);

pub const marker_name = "layout_titles_removed";
/// What a layout may be long to be read at all.
const max_bytes = 1 << 20;

/// `marker` is null when there is nowhere to keep one: then this runs again.
pub fn run(io: Io, a: std.mem.Allocator, folder: []const u8, marker: ?[]const u8) !void {
    if (marker) |path| if (Io.Dir.cwd().access(io, path, .{})) |_| return else |_| {};
    if (!try clean(io, a, folder)) return;
    if (marker) |path| try persistence.writeSnapshot(io, path, "", null);
}

/// False if a file may be cleaned at a later start.
fn clean(io: Io, a: std.mem.Allocator, folder: []const u8) !bool {
    var dir = Io.Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch |err| return if (err == error.FileNotFound) true else err;
    defer dir.close(io);
    var done = true;
    var files = dir.iterate();
    while (try files.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".toml")) continue;
        cleanFile(io, a, try std.fs.path.join(a, &.{ folder, entry.name })) catch |err| {
            log.warn("saved layout '{s}' keeps its window titles: {t}", .{ entry.name, err });
            switch (err) {
                // Someone else's to change, now and later.
                error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => {},
                else => done = false,
            }
        };
    }
    return done;
}

/// Writes through a link, so a layout kept elsewhere stays there.
fn cleanFile(io: Io, a: std.mem.Allocator, path: []const u8) !void {
    const stat = Io.Dir.cwd().statFile(io, path, .{}) catch |err| return if (err == error.FileNotFound) {} else err;
    if (stat.kind != .file or stat.size > max_bytes) return;
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_bytes + 1));
    const without = try layout.withoutTitles(a, bytes) orelse return;
    try persistence.writeSnapshot(io, try Io.Dir.cwd().realPathFileAlloc(io, path, a), without, null);
}
