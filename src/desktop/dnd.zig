//! URI-list transfer parsing. The worker owns received pipes and filesystem mutations.
const std = @import("std");

pub const Destination = enum { trash, folder, link, blocked };

/// The built-in Trash icon must win over its folder-like representation.
pub fn destination(is_trash: bool, is_folder: bool, is_volume: bool) Destination {
    if (is_trash) return .trash;
    return if (is_folder or is_volume) .folder else .link;
}

/// Internal desktop drags may trash ordinary entries, never virtual built-ins.
pub fn shouldTrashDesktopDrop(source_is_builtin: bool, target: Destination) bool {
    return !source_is_builtin and target == .trash;
}

test "desktop drop destination gives Trash precedence over folders" {
    try std.testing.expectEqual(Destination.trash, destination(true, true, false));
    try std.testing.expectEqual(Destination.trash, destination(true, false, false));
    try std.testing.expectEqual(Destination.folder, destination(false, true, false));
    try std.testing.expectEqual(Destination.link, destination(false, false, false));
}

test "mounted volumes classify as folders and stale targets refuse drops" {
    try std.testing.expectEqual(Destination.folder, destination(false, true, true));
    try std.testing.expectEqual(Destination.folder, destination(false, false, true));
    try std.testing.expectEqual(DropAction.move_into, dropAction(.{ .folder = true }, false));
    try std.testing.expectEqual(DropAction.copy_into, dropAction(.{ .folder = true }, true));
    try std.testing.expectEqual(DropAction.refuse, dropAction(.{ .blocked = true, .folder = true }, false));
    try std.testing.expectEqual(DropAction.refuse, dropAction(.{ .blocked = true, .folder = true }, true));
}
test "desktop icon dropped on Trash is trashed but built-ins are protected" {
    try std.testing.expect(shouldTrashDesktopDrop(false, .trash));
    try std.testing.expect(!shouldTrashDesktopDrop(true, .trash));
    try std.testing.expect(!shouldTrashDesktopDrop(false, .folder));
    try std.testing.expect(!shouldTrashDesktopDrop(false, .link));
}
/// What releasing an internal desktop drag does (docs/plans/desktop-dnd.md):
/// one answer for hover feedback and release. Ctrl is read at release, so a
/// change during the drag counts.
pub const DropAction = enum {
    refuse,
    /// Grid placement only: empty desktop, a plain file icon, or a dragged
    /// icon that is not a folder. A folder in the drag still receives the
    /// other icons.
    reposition,
    trash,
    /// Into a folder or the Home icon's directory.
    move_into,
    copy_into,
    /// Ctrl+drop on empty desktop: copies beside the originals.
    duplicate,
};

/// The icon under the pointer at release, if any.
pub const DropTarget = struct {
    blocked: bool = false,
    builtin: enum { none, home, trash } = .none,
    folder: bool = false,
    /// One of the dragged icons. A plain file then stays a grid swap. A
    /// folder still receives the rest of the drag; the move leaves that
    /// folder itself out, so dropping it on itself changes nothing.
    dragged: bool = false,
};

pub fn dropAction(target: ?DropTarget, ctrl: bool) DropAction {
    const found = target orelse return if (ctrl) .duplicate else .reposition;
    if (found.blocked) return .refuse;
    if (found.dragged and !(found.folder or found.builtin == .home)) return .reposition;
    return switch (found.builtin) {
        .trash => .trash,
        .home => if (ctrl) .copy_into else .move_into,
        .none => if (!found.folder) .reposition else if (ctrl) .copy_into else .move_into,
    };
}

test "desktop drop action: folders and Home take moves or copies, Trash trashes, empty space duplicates with Ctrl" {
    try std.testing.expectEqual(DropAction.reposition, dropAction(null, false));
    try std.testing.expectEqual(DropAction.duplicate, dropAction(null, true));
    try std.testing.expectEqual(DropAction.move_into, dropAction(.{ .folder = true }, false));
    try std.testing.expectEqual(DropAction.copy_into, dropAction(.{ .folder = true }, true));
    try std.testing.expectEqual(DropAction.move_into, dropAction(.{ .builtin = .home, .folder = true }, false));
    try std.testing.expectEqual(DropAction.copy_into, dropAction(.{ .builtin = .home, .folder = true }, true));
    try std.testing.expectEqual(DropAction.trash, dropAction(.{ .builtin = .trash, .folder = true }, false));
    try std.testing.expectEqual(DropAction.trash, dropAction(.{ .builtin = .trash, .folder = true }, true));
    // A plain file that is part of the drag is a grid swap. A folder that is
    // part of the drag still takes the other icons (copy with Ctrl).
    try std.testing.expectEqual(DropAction.reposition, dropAction(.{}, true));
    try std.testing.expectEqual(DropAction.move_into, dropAction(.{ .folder = true, .dragged = true }, false));
    try std.testing.expectEqual(DropAction.copy_into, dropAction(.{ .folder = true, .dragged = true }, true));
}

pub fn localPath(a: std.mem.Allocator, uri: []const u8) ![]const u8 {
    var raw = uri;
    if (std.mem.startsWith(u8, raw, "file://localhost/")) raw = raw[16..] else if (std.mem.startsWith(u8, raw, "file:///")) raw = raw[7..] else return error.NotLocalFile;
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(a);
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        var char = raw[i];
        if (char == '%') {
            if (i + 2 >= raw.len) return error.InvalidEscape;
            char = try std.fmt.parseInt(u8, raw[i + 1 .. i + 3], 16);
            i += 2;
        }
        if (char == 0) return error.InvalidPath;
        try result.append(a, char);
    }
    return result.toOwnedSlice(a);
}
test "URI list decoding accepts only local absolute paths" {
    const a = std.testing.allocator;
    const p = try localPath(a, "file:///tmp/a%20b%23c");
    defer a.free(p);
    try std.testing.expectEqualStrings("/tmp/a b#c", p);
    try std.testing.expectError(error.NotLocalFile, localPath(a, "file://remote/tmp/a"));
    try std.testing.expectError(error.InvalidPath, localPath(a, "file:///tmp/%00"));
}

pub fn uriList(a: std.mem.Allocator, paths: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    const hex = "0123456789ABCDEF";
    for (paths) |path| {
        try out.appendSlice(a, "file://");
        for (path) |char| {
            if (std.ascii.isAlphanumeric(char) or char == '/' or char == '-' or char == '_' or char == '.' or char == '~') try out.append(a, char) else try out.appendSlice(a, &.{ '%', hex[char >> 4], hex[char & 15] });
        }
        try out.appendSlice(a, "\r\n");
    }
    return out.toOwnedSlice(a);
}
