//! Folders and files dropped into the sidebar's PLACES, in the order shown.
//!
//! Legacy files contain only absolute paths. Versioned files add a header
//! and an optional tab-prefixed metadata line after each path.
const std = @import("std");
const io_thread_guard = @import("io_thread_guard.zig");
const c = @import("c.zig").api;

pub const max = 64;
const format_header = "rediwm-places-v1";
const label_limit = 255;
const file_limit = format_header.len + 1 + max * (std.fs.max_path_bytes + label_limit + 8);

pub const Kind = enum { dir, file, missing };

pub const Pin = struct {
    path: []u8,
    kind: Kind,
    label: ?[]u8 = null,
    default_id: ?u8 = null,

    /// What the sidebar calls the pin.
    pub fn name(self: Pin) []const u8 {
        if (self.label) |label| return label;
        const base = std.fs.path.basename(self.path);
        return if (base.len > 0) base else self.path;
    }
};

pub const InsertError = error{ Invalid, Duplicate, Missing, Full, OutOfMemory };

pub fn kindOf(path: []const u8) Kind {
    io_thread_guard.blocking("pins.kindOf");
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (path.len >= buf.len) return .missing;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    var stat: c.struct_stat = undefined;
    if (c.stat(@ptrCast(&buf), &stat) != 0) return .missing;
    return if (stat.st_mode & c.S_IFMT == c.S_IFDIR) .dir else .file;
}

/// `path` without trailing slashes, or null when it cannot be a pin: not
/// absolute, or holding a byte the line format cannot carry.
pub fn normalize(path: []const u8) ?[]const u8 {
    if (path.len == 0 or path[0] != '/') return null;
    if (std.mem.indexOfAny(u8, path, "\n\x00") != null) return null;
    var end = path.len;
    while (end > 1 and path[end - 1] == '/') end -= 1;
    return path[0..end];
}

pub fn statePath(a: std.mem.Allocator, env: std.process.Environ) ![]u8 {
    if (env.getPosix("XDG_STATE_HOME")) |base| {
        if (std.fs.path.isAbsolute(base)) return std.fs.path.join(a, &.{ base, "rediwm", "files-places" });
    }
    const home = env.getPosix("HOME") orelse return error.NoHome;
    return std.fs.path.join(a, &.{ home, ".local/state/rediwm/files-places" });
}

pub const List = struct {
    items: std.ArrayList(Pin) = .empty,
    versioned: bool = false,

    pub fn deinit(self: *List, a: std.mem.Allocator) void {
        for (self.items.items) |pin| {
            a.free(pin.path);
            if (pin.label) |label| a.free(label);
        }
        self.items.deinit(a);
    }

    pub fn find(self: List, path: []const u8) ?usize {
        for (self.items.items, 0..) |pin, i| {
            if (std.mem.eql(u8, pin.path, path)) return i;
        }
        return null;
    }

    /// Pins `path` so it ends up at `slot` (clamped to the end).
    /// Looks at the target itself: not on the UI thread, which uses
    /// `insertKnown` with a kind the I/O service found.
    pub fn insert(self: *List, a: std.mem.Allocator, slot: usize, path: []const u8) InsertError!void {
        const clean = normalize(path) orelse return error.Invalid;
        if (self.find(clean) != null) return error.Duplicate;
        if (self.items.items.len >= max) return error.Full;
        return self.insertKnown(a, slot, clean, kindOf(clean));
    }

    pub fn insertKnown(self: *List, a: std.mem.Allocator, slot: usize, path: []const u8, kind: Kind) InsertError!void {
        if (kind == .missing) return error.Missing;
        return self.insertStored(a, slot, path, kind, null);
    }

    pub fn insertStored(self: *List, a: std.mem.Allocator, slot: usize, path: []const u8, kind: Kind, default_id: ?u8) InsertError!void {
        const clean = normalize(path) orelse return error.Invalid;
        if (clean.len >= std.fs.max_path_bytes) return error.Invalid;
        if (self.find(clean) != null) return error.Duplicate;
        if (self.items.items.len >= max) return error.Full;
        const owned = try a.dupe(u8, clean);
        errdefer a.free(owned);
        try self.items.insert(a, @min(slot, self.items.items.len), .{ .path = owned, .kind = kind, .default_id = default_id });
    }

    pub fn remove(self: *List, a: std.mem.Allocator, index: usize) void {
        if (index >= self.items.items.len) return;
        const pin = self.items.orderedRemove(index);
        a.free(pin.path);
        if (pin.label) |label| a.free(label);
    }

    pub fn rename(self: *List, a: std.mem.Allocator, path: []const u8, label: []const u8) !void {
        if (!validLabel(label)) return error.InvalidLabel;
        const index = self.find(path) orelse return error.Missing;
        const pin = &self.items.items[index];
        const replacement = if (label.len != 0) try a.dupe(u8, label) else null;
        if (pin.label) |old| a.free(old);
        pin.label = replacement;
    }

    pub fn moveBefore(self: *List, path: []const u8, before: ?[]const u8) void {
        const from = self.find(path) orelse return;
        const gap = if (before) |anchor| self.find(anchor) orelse return else self.items.items.len;
        if (from == gap) return;
        const pin = self.items.orderedRemove(from);
        self.items.insertAssumeCapacity(gap - @as(usize, @intFromBool(from < gap)), pin);
    }

    /// Looks at the targets again: they come and go with removable drives.
    pub fn refresh(self: *List) void {
        for (self.items.items) |*pin| pin.kind = kindOf(pin.path);
    }

    /// What the file holds; nothing for a missing or unreadable one, and
    /// lines that are not usable paths are dropped.
    pub fn load(a: std.mem.Allocator, io: std.Io, file: []const u8) List {
        var list = loadPaths(a, io, file);
        list.refresh();
        return list;
    }

    /// The file's pins without looking at their targets.
    pub fn loadPaths(a: std.mem.Allocator, io: std.Io, file: []const u8) List {
        return read(a, io, file) catch .{};
    }

    pub fn read(a: std.mem.Allocator, io: std.Io, file: []const u8) !List {
        var list: List = .{};
        errdefer list.deinit(a);
        const data = std.Io.Dir.cwd().readFileAlloc(io, file, a, .limited(file_limit)) catch |err| switch (err) {
            error.FileNotFound => return list,
            else => return err,
        };
        defer a.free(data);
        var lines = std.mem.splitScalar(u8, data, '\n');
        if (std.mem.eql(u8, lines.peek() orelse "", format_header)) {
            list.versioned = true;
            _ = lines.next();
        }
        while (lines.next()) |line| {
            if (list.items.items.len >= max) break;
            list.insertStored(a, list.items.items.len, line, .dir, null) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            };
            if (!list.versioned) continue;
            const metadata = lines.peek() orelse continue;
            if (!std.mem.startsWith(u8, metadata, "\t")) continue;
            _ = lines.next();
            const split = std.mem.indexOfScalarPos(u8, metadata, 1, '\t') orelse continue;
            const pin = &list.items.items[list.items.items.len - 1];
            const id = std.fmt.parseInt(u8, metadata[1..split], 10) catch 0;
            if (id >= 3 and id <= 9) pin.default_id = id;
            const label = metadata[split + 1 ..];
            if (label.len != 0 and validLabel(label)) pin.label = try a.dupe(u8, label);
        }
        return list;
    }

    pub fn save(self: List, a: std.mem.Allocator, io: std.Io, file: []const u8) !void {
        if (std.fs.path.dirname(file)) |dir| try std.Io.Dir.cwd().createDirPath(io, dir);
        var data: std.ArrayList(u8) = .empty;
        defer data.deinit(a);
        try data.appendSlice(a, format_header ++ "\n");
        for (self.items.items) |pin| {
            try data.appendSlice(a, pin.path);
            try data.append(a, '\n');
            if (pin.default_id != null or pin.label != null) {
                const id: u8 = if (pin.default_id) |value| '0' + value else '-';
                try data.appendSlice(a, &.{ '\t', id, '\t' });
                try data.appendSlice(a, pin.label orelse "");
                try data.append(a, '\n');
            }
        }
        const temporary = try std.fmt.allocPrint(a, "{s}.{d}.tmp", .{ file, c.getpid() });
        defer a.free(temporary);
        defer std.Io.Dir.cwd().deleteFile(io, temporary) catch {};
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = temporary, .data = data.items });
        try std.Io.Dir.rename(.cwd(), temporary, .cwd(), file, io);
    }
};

fn validLabel(label: []const u8) bool {
    return label.len <= label_limit and
        std.mem.indexOfAny(u8, label, "\r\n\x00") == null and
        std.unicode.utf8ValidateSlice(label);
}

test "pins keep their order, refuse duplicates and unusable paths, and survive a restart" {
    const a = std.testing.allocator;
    var list: List = .{};
    defer list.deinit(a);
    try list.insert(a, 0, "/tmp/");
    try list.insert(a, 5, "/dev/null");
    try list.insert(a, 0, "/");
    try std.testing.expectError(error.Duplicate, list.insert(a, 0, "/tmp"));
    try std.testing.expectError(error.Invalid, list.insert(a, 0, "tmp"));
    try std.testing.expectError(error.Invalid, list.insert(a, 0, "/tmp/a\nb"));
    try std.testing.expectError(error.Missing, list.insert(a, 0, "/nonexistent-rediwm-pin"));
    try std.testing.expectEqualStrings("/", list.items.items[0].path);
    try std.testing.expectEqualStrings("/tmp", list.items.items[1].path);
    try std.testing.expectEqual(Kind.dir, list.items.items[1].kind);
    try std.testing.expectEqual(Kind.file, list.items.items[2].kind);
    try std.testing.expectEqualStrings("null", list.items.items[2].name());

    var dir: [64]u8 = undefined;
    const tmp = try std.fmt.bufPrint(&dir, "/tmp/rediwm-pins-{d}", .{c.getpid()});
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, tmp) catch {};
    const file = try std.fmt.allocPrint(a, "{s}/state/files-places", .{tmp});
    defer a.free(file);
    try list.save(a, std.testing.io, file);
    list.remove(a, 1);
    var loaded = List.load(a, std.testing.io, file);
    defer loaded.deinit(a);
    try std.testing.expectEqual(@as(usize, 3), loaded.items.items.len);
    try std.testing.expectEqualStrings("/dev/null", loaded.items.items[2].path);
    try std.testing.expectEqual(@as(usize, 2), list.items.items.len);
}
