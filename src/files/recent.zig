//! The shared freedesktop recent-file history. All disk work runs on Files' worker.
const std = @import("std");
const clipboard = @import("clipboard.zig");
const mime_db = @import("../mime_db.zig");
const xbel = @import("xbel.zig");
const Allocator = std.mem.Allocator;

// Serialize XBEL read-modify-write transactions across workers in this
// process. Atomic file replacement alone cannot prevent lost updates.
var mutation_mutex: std.Io.Mutex = .init;

// All Files windows share the same XBEL file. Serialize their read-modify-
// write transactions so two listing workers cannot overwrite each other.
// External applications do not participate in this process-local lock.

pub const location = "recent:///";
pub fn isLocation(value: []const u8) bool {
    return std.mem.eql(u8, value, location);
}

pub const Entry = struct { path: [:0]const u8, opened: i64 };

pub fn path(a: Allocator, env: std.process.Environ) ![:0]u8 {
    const base = env.getPosix("XDG_DATA_HOME");
    if (base) |dir| {
        if (std.fs.path.isAbsolute(dir)) return std.fmt.allocPrintSentinel(a, "{s}/recently-used.xbel", .{dir}, 0);
    }
    const home = env.getPosix("HOME") orelse return error.NoHome;
    return std.fmt.allocPrintSentinel(a, "{s}/.local/share/recently-used.xbel", .{home}, 0);
}

/// The file's text; empty when there is none yet.
fn load(a: Allocator, io: std.Io, filename: []const u8) ![]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, filename, a, .limited(8 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => "",
        else => err,
    };
}

fn parse(arena: Allocator, text: []const u8) !?xbel.Document {
    return if (text.len == 0) null else try xbel.parse(arena, text);
}

/// Local files only; URI decoding rejects remote hosts, malformed escapes and NULs.
pub fn read(a: Allocator, io: std.Io, env: std.process.Environ) ![]Entry {
    var arena_state: std.heap.ArenaAllocator = .init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const document = try parse(arena, try load(arena, io, try path(arena, env))) orelse return a.alloc(Entry, 0);
    var entries: std.ArrayList(Entry) = .empty;
    errdefer {
        for (entries.items) |entry| a.free(entry.path);
        entries.deinit(a);
    }
    for (document.bookmarks) |bookmark| {
        const decoded = clipboard.decodeLocalPath(arena, bookmark.uri) catch continue;
        const owned = try a.dupeSentinel(u8, decoded, 0);
        errdefer a.free(owned);
        try entries.append(a, .{ .path = owned, .opened = bookmark.opened });
    }
    return entries.toOwnedSlice(a);
}

/// Re-read before writing so another window's latest entries are preserved.
pub fn record(a: Allocator, io: std.Io, env: std.process.Environ, opened: []const u8) !void {
    return recordBy(a, io, env, opened, "RediWM Files", "rediwm-files %f");
}

/// `record` on behalf of another application, by its name and command.
pub fn recordBy(a: Allocator, io: std.Io, env: std.process.Environ, opened: []const u8, app_name: []const u8, exec: []const u8) !void {
    if (!std.fs.path.isAbsolute(opened)) return;
    var arena_state: std.heap.ArenaAllocator = .init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try mutation_mutex.lock(io);
    defer mutation_mutex.unlock(io);
    const filename = try path(arena, env);
    try write(io, filename, try xbel.recorded(arena, try load(arena, io, filename), .{
        .uri = try clipboard.encodeLocalUri(arena, opened),
        .mime = mime_db.guess(opened),
        .app = app_name,
        .exec = exec,
        .now = std.Io.Timestamp.now(io, .real).toSeconds(),
    }));
}

/// Replaces the file in one step, private to the user.
fn write(io: std.Io, filename: []const u8, text: []const u8) !void {
    var file = try std.Io.Dir.cwd().createFileAtomic(io, filename, .{ .make_path = true, .replace = true, .permissions = .fromMode(0o600) });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, text);
    try file.file.sync(io);
    try file.replace(io);
}

/// Drops every local entry `drop` accepts, re-reading first like `record`.
pub fn forgetWhere(a: Allocator, io: std.Io, env: std.process.Environ, drop: *const fn ([]const u8) bool) !void {
    try forgetMatching(a, io, env, .{ .predicate = drop });
}

/// Remove all URI representations of this exact local path.
/// Does not touch the file itself.
pub fn forgetPath(a: Allocator, io: std.Io, env: std.process.Environ, target: []const u8) !void {
    if (!std.fs.path.isAbsolute(target)) return error.InvalidPath;
    try forgetMatching(a, io, env, .{ .exact_path = target });
}

/// Clear the shared history, including non-local and currently hidden entries.
/// Missing or already empty history is left untouched.
pub fn clear(a: Allocator, io: std.Io, env: std.process.Environ) !void {
    try forgetMatching(a, io, env, .all);
}

const ForgetMatch = union(enum) {
    predicate: *const fn ([]const u8) bool,
    exact_path: []const u8,
    all,

    fn accepts(self: ForgetMatch, a: Allocator, uri: []const u8) !bool {
        switch (self) {
            .all => return true,
            else => {},
        }
        const decoded = clipboard.decodeLocalPath(a, uri) catch |err| {
            if (err == error.OutOfMemory) return err;
            return false;
        };
        defer a.free(decoded);
        return switch (self) {
            .predicate => |drop| drop(decoded),
            .exact_path => |target| std.mem.eql(u8, decoded, target),
            .all => unreachable,
        };
    }
};

fn forgetMatching(a: Allocator, io: std.Io, env: std.process.Environ, matcher: ForgetMatch) !void {
    var arena_state: std.heap.ArenaAllocator = .init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try mutation_mutex.lock(io);
    defer mutation_mutex.unlock(io);
    const filename = try path(arena, env);
    const text = try load(arena, io, filename);
    const document = try parse(arena, text) orelse return;
    const drop = try arena.alloc(bool, document.bookmarks.len);
    for (document.bookmarks, drop) |bookmark, *dropped| dropped.* = try matcher.accepts(arena, bookmark.uri);
    if (std.mem.indexOfScalar(bool, drop, true) != null) try write(io, filename, try xbel.without(arena, text, document, drop));
}

test {
    _ = xbel;
}
