//! Worker-side bookmark state and serialized edits.
const std = @import("std");
const pins = @import("pins.zig");
const unquote = @import("ui").theme.unquote;
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

pub const Change = union(enum) {
    load,
    restore_defaults,
    add: struct { paths: []const []const u8, before: ?[]const u8 },
    move: struct { path: []const u8, before: ?[]const u8 },
    rename: struct { path: []const u8, label: []const u8 },
    remove: []const u8,
};

pub const Params = struct {
    file: []const u8,
    home: []const u8,
    config_home: ?[]const u8,
    hidden: u8,
    change: Change = .load,
};

pub const Result = struct { list: pins.List, generation: u64, added: usize = 0 };

// Windows for a display share one Files process and one bookmark file.
var bookmark_generation: std.atomic.Value(u64) = .init(0);

pub fn generation() u64 {
    return bookmark_generation.load(.acquire);
}

// Request strings are copied into the caller's arena.
pub fn cloneParams(a: Allocator, params: Params) !Params {
    var out = params;
    out.file = try a.dupe(u8, params.file);
    out.home = try a.dupe(u8, params.home);
    out.config_home = try cloneOptional(a, params.config_home);
    out.change = switch (params.change) {
        .load => .load,
        .restore_defaults => .restore_defaults,
        .add => |add| blk: {
            const paths = try a.alloc([]const u8, add.paths.len);
            for (add.paths, paths) |path, *copy| copy.* = try a.dupe(u8, path);
            break :blk .{ .add = .{ .paths = paths, .before = try cloneOptional(a, add.before) } };
        },
        .move => |move| .{ .move = .{ .path = try a.dupe(u8, move.path), .before = try cloneOptional(a, move.before) } },
        .rename => |rename| .{ .rename = .{ .path = try a.dupe(u8, rename.path), .label = try a.dupe(u8, rename.label) } },
        .remove => |path| .{ .remove = try a.dupe(u8, path) },
    };
    return out;
}

fn cloneOptional(a: Allocator, value: ?[]const u8) !?[]const u8 {
    return if (value) |bytes| try a.dupe(u8, bytes) else null;
}

pub fn run(a: Allocator, io: std.Io, params: Params) !Result {
    // Capture before reading. A commit during the read makes its reply stale.
    const before = generation();
    var result = if (params.change == .load)
        Result{ .list = try read(a, io, params), .generation = before }
    else
        try edit(a, io, params);
    result.list.refresh();
    return result;
}

fn edit(a: Allocator, io: std.Io, params: Params) !Result {
    const cwd: Dir = .cwd();
    if (std.fs.path.dirname(params.file)) |parent| try cwd.createDirPath(io, parent);
    const lock_path = try std.fmt.allocPrint(a, "{s}.lock", .{params.file});
    defer a.free(lock_path);
    const lock = try cwd.createFile(io, lock_path, .{ .lock = .exclusive, .truncate = false });
    defer lock.close(io);

    var list = try read(a, io, params);
    errdefer list.deinit(a);
    var added: usize = 0;
    switch (params.change) {
        .load => unreachable,
        .restore_defaults => try restoreDefaults(a, io, params, &list),
        .add => |add| {
            const at = if (add.before) |anchor| list.find(anchor) orelse return error.BookmarkChanged else list.items.items.len;
            var problem: anyerror = error.Missing;
            for (add.paths) |raw| {
                const path = pins.normalize(raw) orelse continue;
                if (std.mem.eql(u8, path, params.home) or list.find(path) != null) {
                    problem = error.Duplicate;
                    continue;
                }
                list.insert(a, at + added, path) catch |err| {
                    if (err == error.OutOfMemory) return err;
                    problem = err;
                    if (err == error.Full) break;
                    continue;
                };
                added += 1;
            }
            if (added == 0) return problem;
        },
        .move => |move| {
            if (list.find(move.path) == null) return error.BookmarkChanged;
            if (move.before) |anchor| if (list.find(anchor) == null) return error.BookmarkChanged;
            list.moveBefore(move.path, move.before);
        },
        .rename => |rename| try list.rename(a, rename.path, rename.label),
        .remove => |path| list.remove(a, list.find(path) orelse return error.BookmarkChanged),
    }
    try list.save(a, io, params.file);
    const committed = bookmark_generation.fetchAdd(1, .release) +% 1;
    return .{ .list = list, .generation = committed, .added = added };
}

const defaults = [_]struct { name: []const u8, key: []const u8 }{
    .{ .name = "Desktop", .key = "XDG_DESKTOP_DIR" },
    .{ .name = "Documents", .key = "XDG_DOCUMENTS_DIR" },
    .{ .name = "Downloads", .key = "XDG_DOWNLOAD_DIR" },
    .{ .name = "Pictures", .key = "XDG_PICTURES_DIR" },
    .{ .name = "Music", .key = "XDG_MUSIC_DIR" },
    .{ .name = "Videos", .key = "XDG_VIDEOS_DIR" },
    .{ .name = "Projects", .key = "" },
};

fn read(a: Allocator, io: std.Io, params: Params) !pins.List {
    var list = try pins.List.read(a, io, params.file);
    errdefer list.deinit(a);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const paths = try defaultPaths(arena.allocator(), io, params);
    if (list.versioned) {
        for (list.items.items) |*pin| {
            const id = pin.default_id orelse continue;
            const expected = paths[id - 3] orelse "";
            if (!std.mem.eql(u8, pin.path, expected)) pin.default_id = null;
        }
        return list;
    }
    var slot: usize = 0;
    for (paths, 0..) |maybe_path, i| {
        if (params.hidden & (@as(u8, 1) << @as(u3, @intCast(i))) != 0) continue;
        const path = maybe_path orelse continue;
        const id: u8 = @intCast(i + 3);
        if (list.find(path)) |index| {
            if (index < slot) continue;
            list.items.items[index].default_id = id;
            list.moveBefore(path, list.items.items[slot].path);
        } else {
            list.insertStored(a, slot, path, .missing, id) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            };
        }
        slot += 1;
    }
    list.versioned = true;
    return list;
}

fn restoreDefaults(a: Allocator, io: std.Io, params: Params, list: *pins.List) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const paths = try defaultPaths(arena.allocator(), io, params);
    for (paths, 0..) |maybe_path, i| {
        const path = maybe_path orelse continue;
        const id: u8 = @intCast(i + 3);
        if (list.find(path)) |index| {
            list.items.items[index].default_id = id;
            continue;
        }
        try list.insertStored(a, list.items.items.len, path, .missing, id);
    }
}

fn defaultPaths(scratch: Allocator, io: std.Io, params: Params) ![defaults.len]?[]const u8 {
    const config = if (params.config_home) |dir| if (std.fs.path.isAbsolute(dir)) dir else null else null;
    const config_path = if (config) |dir|
        try std.fs.path.join(scratch, &.{ dir, "user-dirs.dirs" })
    else
        try std.fs.path.join(scratch, &.{ params.home, ".config", "user-dirs.dirs" });
    const data = Dir.cwd().readFileAlloc(io, config_path, scratch, .limited(64 * 1024)) catch "";
    var paths: [defaults.len]?[]const u8 = @splat(null);
    const home = pins.normalize(params.home) orelse return paths;
    for (defaults, &paths) |default, *entry| {
        const path = pins.normalize(try defaultPath(scratch, home, data, default.name, default.key)) orelse continue;
        if (path.len < std.fs.max_path_bytes and !std.mem.eql(u8, path, home)) entry.* = path;
    }
    return paths;
}

test "bookmark load rejects unsupported path delimiters and checks default IDs" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const file = try std.fs.path.join(a, &.{ root, "files-places" });
    defer a.free(file);
    try tmp.dir.writeFile(io, .{ .sub_path = "user-dirs.dirs", .data = "XDG_DOCUMENTS_DIR=\"$HOME/Notes\"\n" });
    const data = try std.fmt.allocPrint(a, "rediwm-places-v1\n{s}/Custom\n\t3\tCustom label\n{s}/Notes\n\t4\t\n{s}/Music\n\t+7\t\n{s}/tab\tname\n\t5\t\n{s}/carriage\rreturn\n", .{ root, root, root, root, root });
    defer a.free(data);
    try tmp.dir.writeFile(io, .{ .sub_path = "files-places", .data = data });

    var result = try run(a, io, .{ .file = file, .home = root, .config_home = root, .hidden = 0 });
    defer result.list.deinit(a);
    const entries = result.list.items.items;
    try std.testing.expectEqual(@as(usize, 3), entries.len);
    try std.testing.expectEqual(@as(?u8, null), entries[0].default_id);
    try std.testing.expectEqualStrings("Custom label", entries[0].name());
    try std.testing.expectEqual(@as(?u8, 4), entries[1].default_id);
    try std.testing.expectEqual(@as(?u8, null), entries[2].default_id);
}

test "restoring defaults repairs metadata without changing bookmark order or labels" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);

    const file = try std.fs.path.join(a, &.{ root, "files-places" });
    defer a.free(file);

    const custom = try std.fmt.allocPrint(a, "{s}/Custom", .{root});
    defer a.free(custom);
    const documents = try std.fmt.allocPrint(a, "{s}/Notes", .{root});
    defer a.free(documents);
    const trailing = try std.fmt.allocPrint(a, "{s}/After", .{root});
    defer a.free(trailing);

    try tmp.dir.writeFile(io, .{
        .sub_path = "user-dirs.dirs",
        .data = "XDG_DOCUMENTS_DIR=\"$HOME/Notes\"\n",
    });

    const data = try std.fmt.allocPrint(
        a,
        "rediwm-places-v1\n{s}\n{s}\n\t-\tMy Documents\n{s}\n",
        .{ custom, documents, trailing },
    );
    defer a.free(data);
    try tmp.dir.writeFile(io, .{ .sub_path = "files-places", .data = data });

    var result = try run(a, io, .{
        .file = file,
        .home = root,
        .config_home = root,
        .hidden = 0,
        .change = .restore_defaults,
    });
    defer result.list.deinit(a);

    const entries = result.list.items.items;
    try std.testing.expectEqual(@as(usize, 9), entries.len);

    // Existing bookmarks retain their positions.
    try std.testing.expectEqualStrings(custom, entries[0].path);
    try std.testing.expectEqualStrings(documents, entries[1].path);
    try std.testing.expectEqualStrings(trailing, entries[2].path);

    // The existing default receives its ID without losing its custom label.
    try std.testing.expectEqual(@as(?u8, 4), entries[1].default_id);
    try std.testing.expectEqualStrings("My Documents", entries[1].name());

    // The existing path must not be duplicated.
    var documents_count: usize = 0;
    for (entries) |entry| {
        if (std.mem.eql(u8, entry.path, documents)) documents_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), documents_count);
}

fn defaultPath(a: Allocator, home: []const u8, data: []const u8, fallback: []const u8, key: []const u8) ![]const u8 {
    var lines = std.mem.splitScalar(u8, if (key.len != 0) data else "", '\n');
    while (lines.next()) |raw| {
        const equals = std.mem.indexOfScalar(u8, raw, '=') orelse continue;
        if (!std.mem.eql(u8, std.mem.trim(u8, raw[0..equals], " \t"), key)) continue;
        const value = unquote(std.mem.trim(u8, raw[equals + 1 ..], " \t\r")) catch continue;
        if (std.mem.eql(u8, value, "$HOME")) return home;
        if (std.mem.startsWith(u8, value, "$HOME/")) return try std.fs.path.join(a, &.{ home, value[6..] });
        if (std.fs.path.isAbsolute(value)) return value;
    }
    return try std.fs.path.join(a, &.{ home, fallback });
}
