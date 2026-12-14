const std = @import("std");
const grid = @import("grid.zig");
pub const Builtin = enum {
    none,
    home,
    trash,

    pub const fixed = [_]Builtin{ .home, .trash };
};

pub const Key = union(enum) {
    file: []const u8,
    builtin: Builtin,
    volume: []const u8,

    fn field(self: Key) []const u8 {
        return switch (self) {
            .file => "path",
            .builtin => "builtin",
            .volume => "volume",
        };
    }

    fn value(self: Key) []const u8 {
        return switch (self) {
            .file => |path| path,
            .builtin => |kind| @tagName(kind),
            .volume => |volume| volume,
        };
    }
};

pub const Position = struct { key: Key, cell: grid.Cell };
const version_header = "version = 2\n\n";

// JSON quoted strings are a compatible subset of TOML basic strings.
pub fn encode(a: std.mem.Allocator, positions: []const Position) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    try out.writer.writeAll(version_header);
    for (positions) |position| {
        try writePosition(&out.writer, position);
    }
    return out.toOwnedSlice();
}

fn writePosition(writer: *std.Io.Writer, position: Position) !void {
    try writer.print("[[icons]]\n{s} = ", .{position.key.field()});
    try std.json.Stringify.value(position.key.value(), .{}, writer);
    try writer.print("\ncell_col = {d}\ncell_row = {d}\n\n", .{ position.cell.col, position.cell.row });
}

/// A grid save only knows about mounted, displayed volumes. Carry forward
/// saved positions for devices that are disconnected or hidden.
pub fn keepVolumePositions(a: std.mem.Allocator, old: []const u8, updated: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    try out.writer.writeAll(updated);
    var blocks = std.mem.splitSequence(u8, old, "[[icons]]\n");
    _ = blocks.next();
    while (blocks.next()) |block| {
        const first = block[0 .. std.mem.indexOfScalar(u8, block, '\n') orelse block.len];
        const prefix = "volume = ";
        if (!std.mem.startsWith(u8, first, prefix)) continue;
        const parsed = std.json.parseFromSlice([]const u8, a, first[prefix.len..], .{}) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
        defer parsed.deinit();
        if (parsed.value.len == 0) continue;
        const key: Key = .{ .volume = parsed.value };
        if (lookup(a, out.written(), key) != null) continue;
        const cell = lookup(a, block, key) orelse continue;
        try writePosition(&out.writer, .{ .key = key, .cell = cell });
    }
    return out.toOwnedSlice();
}

pub fn lookupBuiltin(a: std.mem.Allocator, data: []const u8, kind: Builtin, legacy_path: []const u8) ?grid.Cell {
    if (std.mem.startsWith(u8, data, version_header)) return lookup(a, data, .{ .builtin = kind });
    return lookup(a, data, .{ .file = legacy_path });
}

pub fn lookup(a: std.mem.Allocator, data: []const u8, wanted: Key) ?grid.Cell {
    var lines = std.mem.splitScalar(u8, data, '\n');
    var matching = false;
    var cell = grid.Cell{};
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.eql(u8, line, "[[icons]]")) {
            if (matching) return cell;
            matching = false;
            cell = .{};
        }
        const equals = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..equals], " \t");
        const value = std.mem.trim(u8, line[equals + 1 ..], " \t");
        if (std.mem.eql(u8, key, wanted.field())) {
            const parsed = std.json.parseFromSlice([]const u8, a, value, .{}) catch continue;
            defer parsed.deinit();
            matching = std.mem.eql(u8, parsed.value, wanted.value());
        } else if (std.mem.eql(u8, key, "cell_col")) {
            cell.col = std.fmt.parseInt(i32, value, 10) catch 0;
        } else if (std.mem.eql(u8, key, "cell_row")) {
            cell.row = std.fmt.parseInt(i32, value, 10) catch 0;
        }
    }
    return if (matching) cell else null;
}
test "layout preserves quotes and unicode paths" {
    const a = std.testing.allocator;
    const key: Key = .{ .file = "/Desktop/\"café\"" };
    const encoded = try encode(a, &.{.{ .key = key, .cell = .{ .col = 2, .row = 3 } }});
    defer a.free(encoded);
    try std.testing.expectEqual(grid.Cell{ .col = 2, .row = 3 }, lookup(a, encoded, key).?);
}

test "layout preserves fixed identities independently of paths" {
    const a = std.testing.allocator;
    const positions = [_]Position{
        .{ .key = .{ .file = "home" }, .cell = .{ .col = 3 } },
        .{ .key = .{ .builtin = .home }, .cell = .{ .col = 2 } },
        .{ .key = .{ .builtin = .trash }, .cell = .{ .row = 1 } },
    };
    const encoded = try encode(a, &positions);
    defer a.free(encoded);
    for (positions) |position| try std.testing.expectEqual(position.cell, lookup(a, encoded, position.key).?);
    try std.testing.expectEqual(null, lookupBuiltin(a, encoded, .none, "home"));
    const legacy = "[[icons]]\npath = \"/home/user\"\ncell_col = 4\ncell_row = 2\n";
    try std.testing.expectEqual(grid.Cell{ .col = 4, .row = 2 }, lookupBuiltin(a, legacy, .home, "/home/user").?);
}

test "saving visible positions retains disconnected volume positions" {
    const a = std.testing.allocator;
    const old = try encode(a, &.{
        .{ .key = .{ .volume = "missing" }, .cell = .{ .col = 3 } },
        .{ .key = .{ .volume = "present" }, .cell = .{ .col = 4 } },
        .{ .key = .{ .file = "removed" }, .cell = .{} },
    });
    defer a.free(old);
    const updated = try encode(a, &.{.{ .key = .{ .volume = "present" }, .cell = .{ .col = 2 } }});
    defer a.free(updated);
    const merged = try keepVolumePositions(a, old, updated);
    defer a.free(merged);
    try std.testing.expectEqual(grid.Cell{ .col = 3 }, lookup(a, merged, .{ .volume = "missing" }).?);
    try std.testing.expectEqual(grid.Cell{ .col = 2 }, lookup(a, merged, .{ .volume = "present" }).?);
    try std.testing.expectEqual(null, lookup(a, merged, .{ .file = "removed" }));
}
