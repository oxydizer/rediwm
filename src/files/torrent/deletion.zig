//! What a deletion may touch, and the file that says so.
//!
//! The order: the torrent is paused, flushed and taken out of libtorrent
//! (`helper.zig`, by `DeletionPhase`), and only then `cleanup.zig` touches files.
//! Before libtorrent lets go, `ID.delete` records what the transfer owns: its
//! folder, with device and inode. After a crash a deletion continues only from such
//! a file, and only if everything in it still fits. Otherwise it stops, and every
//! file stays.

const std = @import("std");
const c = @import("c");
const key_file = @import("key_file");
const engine = @import("engine.zig");
const state_file = @import("state_file.zig");
const storage = @import("storage.zig");
const Transfer = @import("transfer.zig").Transfer;
const Allocator = std.mem.Allocator;
const Failure = engine.Failure;
const Error = engine.Error;

const group = "deletion";
const version = 2;
const max_manifest = 16 * 1024 * 1024;

/// The home Trash. The path is recorded, so it is written as GLib writes it.
pub fn trashFolder(arena: Allocator, failure: *Failure) Error![:0]const u8 {
    if (std.c.getenv("XDG_DATA_HOME")) |value| {
        const data = std.mem.span(value);
        if (data.len > 0) return storage.join(arena, data, "Trash");
    }
    const home = std.mem.span(std.c.getenv("HOME") orelse "");
    if (home.len == 0) return failure.refuse("Cannot create Trash directory");
    return storage.join(arena, home, ".local/share/Trash");
}

fn trashName(arena: Allocator, transfer: *const Transfer) Error![]const u8 {
    return std.fmt.allocPrint(arena, "rediwm-{s}", .{transfer.id});
}

fn manifestPath(arena: Allocator, state_dir: []const u8, id: []const u8) Error![:0]const u8 {
    return std.fmt.allocPrintSentinel(arena, "{s}/{s}.delete", .{ state_dir, id }, 0);
}

pub const Manifest = struct {
    arena: Allocator,
    path: [:0]const u8,
    values: state_file.Reader,

    /// Null if there is none that can be read.
    pub fn open(arena: Allocator, state_dir: []const u8, id: []const u8) Error!?Manifest {
        const path = try manifestPath(arena, state_dir, id);
        const text = try state_file.read(arena, path, max_manifest) orelse return null;
        return .{ .arena = arena, .path = path, .values = state_file.Reader.init(arena, group, text) orelse return null };
    }

    pub fn load(arena: Allocator, state_dir: []const u8, id: []const u8, failure: *Failure) Error!Manifest {
        return try open(arena, state_dir, id) orelse failure.refuse("Cannot load torrent deletion manifest");
    }

    pub fn flag(self: *const Manifest, key: []const u8, failure: *Failure) Error!bool {
        return self.values.maybeBoolean(key) orelse failure.refuse("Invalid torrent deletion manifest boolean");
    }

    fn number(self: *const Manifest, key: []const u8, failure: *Failure) Error!u64 {
        return self.values.maybeInteger(u64, key) orelse failure.refuse("Invalid torrent deletion manifest integer");
    }

    fn is(self: *const Manifest, key: []const u8, expected: []const u8) Error!bool {
        return std.mem.eql(u8, try self.values.string(key), expected);
    }

    /// Records that a step is done. It is on the disk when this returns.
    pub fn set(self: *Manifest, key: []const u8, failure: *Failure) Error!void {
        const text = key_file.set(self.arena, self.values.content, group, key, .{ .raw = "true" }) catch |err|
            return if (err == error.OutOfMemory) error.OutOfMemory else failure.refuse("Cannot save transfer state");
        try state_file.replace(self.arena, self.path, text, failure);
        // Read back: a manifest that says it in an odd place is not believed.
        self.values = state_file.Reader.init(self.arena, group, text) orelse return failure.refuse("Cannot save transfer state");
        if (!try self.flag(key, failure)) return failure.refuse("Cannot save transfer state");
    }

    /// Refuses a manifest that does not fit the transfer in every point. The result
    /// is the folder that may be deleted.
    pub fn validate(self: *const Manifest, transfer: *const Transfer, failure: *Failure) Error![:0]const u8 {
        const mode = transfer.deletion_mode;
        if (self.values.integer(i32, "version") != version or
            !try self.is("torrent_id", transfer.id) or
            mode == .none or
            self.values.integer(i32, "mode") != @backingInt(mode) or
            try self.flag("pending", failure) != transfer.pending or
            try self.flag("published", failure) != transfer.published or
            transfer.storage_inode == 0 or
            try self.number("storage_device", failure) != transfer.storage_device or
            try self.number("storage_inode", failure) != transfer.storage_inode)
            return failure.refuse("Invalid torrent deletion manifest");

        const authorized = try self.flag("cleanup_authorized", failure);
        if (try self.flag("storage_isolated", failure) and (!authorized or transfer.pending))
            return failure.refuse("Invalid torrent isolation state");
        if (try self.flag("cleanup_completed", failure) and !authorized)
            return failure.refuse("Invalid torrent cleanup completion");

        const folder = try storage.boundary(self.arena, transfer, try self.values.string("storage_root"), failure);
        const trash = try trashFolder(self.arena, failure);
        if (!try self.is("trash_files", try storage.join(self.arena, trash, "files")) or
            !try self.is("trash_info", try storage.join(self.arena, trash, "info")) or
            !try self.is("trash_name", try trashName(self.arena, transfer)) or
            !try self.is("trash_original", folder))
            return failure.refuse("Invalid torrent Trash destination");
        return folder;
    }
};

/// libtorrent has let go of it, and it is no test.
pub fn requireReady(transfer: *const Transfer, failure: *Failure) Error!void {
    if (transfer.deletion_probe or transfer.deletion_phase != .ready or transfer.torrent != null)
        return failure.refuse("Torrent cleanup is not ready");
}

/// The last check before files are touched. Recorded, so that a deletion that a
/// crash interrupted before this is checked again.
pub fn authorize(arena: Allocator, transfer: *const Transfer, state_dir: []const u8, failure: *Failure) Error!void {
    try requireReady(transfer, failure);
    var manifest = try Manifest.load(arena, state_dir, transfer.id, failure);
    const folder = try manifest.validate(transfer, failure);
    if (try manifest.flag("cleanup_authorized", failure)) return;
    try storage.verify(arena, transfer, folder, failure);
    if (!transfer.pending) try storage.protectSource(arena, transfer, folder, failure);
    try manifest.set("cleanup_authorized", failure);
}

/// Records what the transfer owns, while libtorrent still has it. The file list is
/// for people and for later versions: nothing here deletes by it.
pub fn record(arena: Allocator, transfer: *const Transfer, state_dir: []const u8, info: ?engine.Info, failure: *Failure) Error!void {
    const torrent = transfer.attached() orelse return failure.refuse("Cannot manifest a detached torrent");
    if (!transfer.pending and info == null) return failure.refuse("Torrent metadata unavailable for deletion");
    const status = try torrent.status(arena, failure);
    const folder = try storage.boundary(arena, transfer, status.save_path, failure);
    try storage.verify(arena, transfer, folder, failure);
    if (!transfer.pending) try storage.protectSource(arena, transfer, folder, failure);
    {
        const fd = try storage.openFolder(arena, folder, failure);
        defer _ = c.close(fd);
        var found: c.struct_stat = undefined;
        if (c.fstat(fd, &found) != 0 or found.st_uid != c.getuid() or !storage.isStorage(transfer, &found))
            return failure.refuse("Unsafe torrent storage root");
    }
    var files: std.ArrayList(File) = .empty;
    if (!transfer.pending) {
        const progress = try torrent.progress(arena, failure);
        const priorities = try torrent.priorities(arena, failure);
        for (0..info.?.fileCount()) |index| {
            const file = try info.?.file(arena, index, failure);
            if (file.pad) continue;
            try files.append(arena, .{
                .path = file.path,
                .size = file.size,
                .done = std.math.clamp(if (index < progress.len) progress[index] else 0, 0, file.size),
                .wanted = index < priorities.len and priorities[index] != engine.skip,
            });
        }
    }
    const text = encode(arena, transfer, folder, try trashFolder(arena, failure), files.items) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else failure.refuse("Cannot save transfer state");
    try state_file.replace(arena, try manifestPath(arena, state_dir, transfer.id), text, failure);
}

const File = struct { path: []const u8, size: i64, done: i64, wanted: bool };

fn encode(arena: Allocator, transfer: *const Transfer, folder: []const u8, trash: []const u8, files: []const File) ![]const u8 {
    const number = state_file.putNumber;
    const flag = state_file.putFlag;
    var out = key_file.Writer.init(arena);
    try out.section(group);
    try number(&out, "version", version);
    try flag(&out, "cleanup_authorized", false);
    try flag(&out, "cleanup_completed", false);
    try flag(&out, "storage_isolated", false);
    try out.put("torrent_id", .{ .string = transfer.id });
    try number(&out, "mode", @backingInt(transfer.deletion_mode));
    try flag(&out, "pending", transfer.pending);
    try flag(&out, "published", transfer.published);
    try out.put("storage_root", .{ .string = folder });
    try out.put("trash_files", .{ .string = try storage.join(arena, trash, "files") });
    try out.put("trash_info", .{ .string = try storage.join(arena, trash, "info") });
    try out.put("trash_name", .{ .string = try trashName(arena, transfer) });
    try out.put("trash_original", .{ .string = folder });
    try number(&out, "storage_device", transfer.storage_device);
    try number(&out, "storage_inode", transfer.storage_inode);
    try number(&out, "file_count", files.len);
    for (files, 0..) |file, index| {
        try out.section(try std.fmt.allocPrint(arena, "file-{d}", .{index}));
        try out.put("path", .{ .string = file.path });
        try number(&out, "size", file.size);
        try number(&out, "done", file.done);
        try flag(&out, "wanted", file.wanted);
    }
    return out.toOwnedSlice();
}

/// Forgets a transfer whose files are gone. The manifest goes last: until then a
/// start after a crash comes back here.
pub fn finish(arena: Allocator, state_dir: []const u8, id: []const u8, failure: *Failure) Error!void {
    for ([_][]const u8{ "resume", "ini" }) |extension|
        try state_file.remove(arena, try std.fmt.allocPrintSentinel(arena, "{s}/{s}.{s}", .{ state_dir, id, extension }, 0), failure);
    try clear(arena, state_dir, id, failure);
}

/// Removes an old manifest, so that it can never be taken for a new transfer's.
pub fn clear(arena: Allocator, state_dir: []const u8, id: []const u8, failure: *Failure) Error!void {
    try state_file.remove(arena, try manifestPath(arena, state_dir, id), failure);
}

const testing = std.testing;

test "a manifest fits its transfer in every point, or is refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const state_dir = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    var failure: Failure = .{};
    const id: [40]u8 = @splat('a');
    // A path with everything a key file escapes, and a space at the end of a line.
    const destination = " /x;y\\z ";
    const folder = "/d" ++ destination ++ "/.rediwm-partials/" ++ id;
    const transfer: Transfer = .{
        .gpa = a,
        .id = &id,
        .destination = "/d" ++ destination,
        .pending = false,
        .deletion_mode = .trash,
        .storage_device = 7,
        .storage_inode = std.math.maxInt(u64),
    };
    const trash = try trashFolder(a, &failure);
    const good = try encode(a, &transfer, folder, trash, &.{.{ .path = "a ", .size = 9, .done = 3, .wanted = true }});
    const path = try manifestPath(a, state_dir, &id);
    try testing.expectEqual(null, try Manifest.open(a, state_dir, &id));
    try state_file.replace(a, path, good, &failure);
    var manifest = try Manifest.load(a, state_dir, &id, &failure);
    try testing.expectEqualStrings(folder, try manifest.validate(&transfer, &failure));

    const Change = struct { []const u8, ?[]const u8 };
    for ([_]Change{
        .{ "version", "1" },             .{ "version", null },             .{ "torrent_id", "b" },
        .{ "mode", "2" },                .{ "mode", "0" },                 .{ "pending", "true" },
        .{ "published", "true" },        .{ "published", "maybe" },        .{ "storage_device", "8" },
        .{ "storage_inode", "7" },       .{ "storage_inode", "-1" },       .{ "storage_inode", null },
        .{ "storage_isolated", "true" }, .{ "cleanup_completed", "true" }, .{ "cleanup_completed", null },
        .{ "cleanup_authorized", null }, .{ "storage_root", "/d" },        .{ "storage_root", null },
        .{ "trash_files", "/t" },        .{ "trash_info", null },          .{ "trash_name", "x" },
        .{ "trash_original", "/d" },
    }) |change| {
        const value: ?key_file.Value = if (change[1]) |raw| .{ .raw = raw } else null;
        try state_file.replace(a, path, try key_file.set(a, good, group, change[0], value), &failure);
        manifest = try Manifest.load(a, state_dir, &id, &failure);
        testing.expectError(error.Refused, manifest.validate(&transfer, &failure)) catch |err| {
            std.debug.print("accepted: {s}\n", .{change[0]});
            return err;
        };
    }

    try state_file.replace(a, path, good, &failure);
    manifest = try Manifest.load(a, state_dir, &id, &failure);
    for ([_][]const u8{ "cleanup_authorized", "storage_isolated", "cleanup_completed" }) |step| {
        try manifest.set(step, &failure);
        const again = try Manifest.load(a, state_dir, &id, &failure);
        try testing.expect(try again.flag(step, &failure));
        try testing.expectEqualStrings(folder, try again.validate(&transfer, &failure));
    }
    const file = state_file.Reader.init(a, "file-0", manifest.values.content).?;
    try testing.expectEqualStrings("a ", try file.string("path"));
    try testing.expectEqual(3, file.integer(i64, "done"));
    try finish(a, state_dir, &id, &failure);
    try finish(a, state_dir, &id, &failure);
    try testing.expectEqual(null, try Manifest.open(a, state_dir, &id));
}
