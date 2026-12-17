//! Remembered window dimensions per desktop ID.
//!
//! Stores settled window geometry in `$XDG_STATE_HOME/rediwm/window_sizes` so
//! future launches of the same application open at the size the user settled on.
const std = @import("std");
const Io = std.Io;

pub const SavedSize = struct {
    width: i32,
    height: i32,
};

pub fn resolveStateDir(allocator: std.mem.Allocator, environ: std.process.Environ) !?[]const u8 {
    if (environ.getPosix("XDG_STATE_HOME")) |state_home| {
        if (state_home.len > 0) return try std.fmt.allocPrint(allocator, "{s}/rediwm", .{state_home});
    }
    if (environ.getPosix("HOME")) |home| {
        if (home.len > 0) return try std.fmt.allocPrint(allocator, "{s}/.local/state/rediwm", .{home});
    }
    return null;
}

pub fn resolveFilePath(allocator: std.mem.Allocator, environ: std.process.Environ) !?[]const u8 {
    const dir = (try resolveStateDir(allocator, environ)) orelse return null;
    defer allocator.free(dir);
    return try std.fmt.allocPrint(allocator, "{s}/window_sizes", .{dir});
}

pub fn parseSavedLine(line: []const u8) ?struct { desktop_id: []const u8, size: SavedSize } {
    const trimmed = std.mem.trim(u8, line, " \t\r");
    if (trimmed.len == 0 or trimmed[0] == '#') return null;

    var parts = std.mem.splitScalar(u8, trimmed, '\t');
    const id = parts.next() orelse return null;
    const w_str = parts.next() orelse return null;
    const h_str = parts.next() orelse return null;

    const w = std.fmt.parseInt(i32, w_str, 10) catch return null;
    const h = std.fmt.parseInt(i32, h_str, 10) catch return null;
    if (w < 100 or h < 100 or w > 16384 or h > 16384) return null;

    return .{
        .desktop_id = id,
        .size = .{ .width = w, .height = h },
    };
}

/// Startup snapshot plus read-your-writes while the disk worker catches up.
pub const Cache = struct {
    const allocator = std.heap.c_allocator;
    values: std.StringHashMapUnmanaged(SavedSize) = .empty,

    pub fn preload(self: *Cache, io: Io, env: std.process.Environ) !void {
        const path = (try resolveFilePath(allocator, env)) orelse return;
        defer allocator.free(path);
        const content = Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(file_limit)) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer allocator.free(content);
        var lines = std.mem.splitScalar(u8, content, '\n');
        while (lines.next()) |line| if (parseSavedLine(line)) |entry| try self.remember(entry.desktop_id, entry.size);
    }

    pub fn remember(self: *Cache, id: []const u8, size: SavedSize) !void {
        if (self.values.getPtr(id)) |current| {
            current.* = size;
            return;
        }
        // Match the disk size bound and cap the number of live keys as well.
        if (id.len > 4096 or self.values.count() >= 8192) return;
        const owned = try allocator.dupe(u8, id);
        errdefer allocator.free(owned);
        try self.values.put(allocator, owned, size);
    }

    pub fn get(self: *const Cache, id: []const u8) ?SavedSize {
        return self.values.get(id);
    }

    pub fn deinit(self: *Cache) void {
        var keys = self.values.keyIterator();
        while (keys.next()) |key| allocator.free(key.*);
        self.values.deinit(allocator);
    }
};

const file_limit = 512 * 1024;

pub fn validSize(id: []const u8, value: SavedSize) bool {
    return id.len > 0 and id.len <= 4096 and std.mem.indexOfAny(u8, id, "\t\r\n\x00") == null and
        value.width >= 100 and value.height >= 100 and value.width <= 16384 and value.height <= 16384;
}

/// A worker-only read/modify/write. Preserve other applications' records;
/// even a noncanonical file is left untouched when the effective size agrees.
pub fn savePath(io: Io, path: []const u8, id: []const u8, value: SavedSize) !void {
    if (!validSize(id, value)) return;
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const existing = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(file_limit)) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return err,
    };
    var current: ?SavedSize = null;
    var lines = std.mem.splitScalar(u8, existing, '\n');
    while (lines.next()) |line| if (parseSavedLine(line)) |entry| {
        if (std.mem.eql(u8, id, entry.desktop_id)) current = entry.size;
    };
    if (current) |previous| if (std.meta.eql(previous, value)) return;

    var out: std.ArrayList(u8) = .empty;
    lines.reset();
    while (lines.next()) |line| {
        if (parseSavedLine(line)) |entry| {
            if (std.mem.eql(u8, id, entry.desktop_id)) continue;
        }
        if (line.len == 0) continue;
        try out.appendSlice(a, line);
        try out.append(a, '\n');
    }
    try out.appendSlice(a, try std.fmt.allocPrint(a, "{s}\t{d}\t{d}\n", .{ id, value.width, value.height }));
    if (out.items.len > file_limit) return error.StateFileFull;
    try replaceFile(io, path, out.items);
}

pub fn replaceFile(io: Io, path: []const u8, bytes: []const u8) !void {
    const dir = std.fs.path.dirname(path) orelse ".";
    _ = try Io.Dir.cwd().createDirPathStatus(io, dir, .fromMode(0o700));
    var file = try Io.Dir.cwd().createFileAtomic(io, path, .{ .permissions = .fromMode(0o600), .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.replace(io);
}

test "window_sizes line parser" {
    const valid = parseSavedLine("firefox.desktop\t1200\t800");
    try std.testing.expect(valid != null);
    try std.testing.expectEqualStrings("firefox.desktop", valid.?.desktop_id);
    try std.testing.expectEqual(@as(i32, 1200), valid.?.size.width);
    try std.testing.expectEqual(@as(i32, 800), valid.?.size.height);

    try std.testing.expect(parseSavedLine("") == null);
    try std.testing.expect(parseSavedLine("# comment") == null);
    try std.testing.expect(parseSavedLine("foot.desktop\t50\t50") == null); // too small
    try std.testing.expect(parseSavedLine("foot.desktop\tnotanumber\t100") == null);
}

test "saving the same window dimensions preserves the file and its inode" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = "# keep this comment\nexample\t800\t600\nother\t1100\t700\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "sizes", .data = original });
    const path = try tmp.dir.realPathFileAlloc(io, "sizes", a);
    defer a.free(path);
    const before = try tmp.dir.statFile(io, "sizes", .{});
    try savePath(io, path, "example", .{ .width = 800, .height = 600 });
    const after = try tmp.dir.statFile(io, "sizes", .{});
    try std.testing.expectEqual(before.inode, after.inode);
    try std.testing.expectEqual(before.mtime, after.mtime);
    const same = try tmp.dir.readFileAlloc(io, "sizes", a, .limited(file_limit));
    defer a.free(same);
    try std.testing.expectEqualStrings(original, same);
    try savePath(io, path, "example", .{ .width = 1200, .height = 900 });
    const changed = try tmp.dir.readFileAlloc(io, "sizes", a, .limited(file_limit));
    defer a.free(changed);
    try std.testing.expectEqualStrings("# keep this comment\nother\t1100\t700\nexample\t1200\t900\n", changed);
}
