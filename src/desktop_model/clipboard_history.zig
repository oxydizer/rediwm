//! What clipboard history keeps: which copies it accepts, how one replaces an
//! equal or old entry, and which entry its picker selects. Hosts own the
//! entries and their bytes, every clipboard read and write, and the privacy
//! checks that come before a read. `entries` are most recent first, with a
//! `kind`, their `bytes` and `pinned`.
const std = @import("std");

pub const max_entries = 50;
pub const max_bytes = 32 << 20;
pub const max_png = 16 << 20;

pub const Kind = enum { text, files, png };

/// Whether `bytes` are worth keeping as `kind`. `max_text` limits text and
/// file lists.
pub fn accepts(kind: Kind, bytes: []const u8, max_text: usize) bool {
    if (bytes.len == 0) return false;
    if (kind == .png) return bytes.len >= 24 and bytes.len <= max_png and std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n");
    return bytes.len <= max_text and std.mem.indexOfScalar(u8, bytes, 0) == null and std.unicode.utf8ValidateSlice(bytes);
}

pub const Copy = union(enum) {
    /// The same item is already here: it becomes the most recent.
    promote: usize,
    /// A new most recent item, once `evicts` finds nothing more to remove.
    insert,
    /// Pinned items leave no room for it.
    full,
};

pub fn copied(entries: anytype, kind: Kind, bytes: []const u8) Copy {
    var pinned_bytes: usize = 0;
    var pins: usize = 0;
    for (entries, 0..) |entry, i| {
        if (entry.kind == kind and std.mem.eql(u8, bytes, entry.bytes)) return .{ .promote = i };
        if (entry.pinned) {
            pinned_bytes += entry.bytes.len;
            pins += 1;
        }
    }
    return if (pins == max_entries or pinned_bytes + bytes.len > max_bytes) .full else .insert;
}

/// The entry to remove next to make room for `incoming` bytes, the oldest
/// without a pin, or null when there is room. `total` is the size of all
/// entries. Only after `copied` found that it fits beside the pins.
pub fn evicts(entries: anytype, total: usize, incoming: usize) ?usize {
    if (entries.len < max_entries and total + incoming <= max_bytes) return null;
    var last = entries.len - 1;
    while (entries[last].pinned) last -= 1;
    return last;
}

/// The picker's selection among the `visible` item IDs: `selected` while it
/// shows, else the first.
pub fn selection(visible: []const usize, selected: ?usize) ?usize {
    if (selected) |id| if (std.mem.indexOfScalar(usize, visible, id) != null) return id;
    return if (visible.len > 0) visible[0] else null;
}

/// The item `delta` rows from `selected`, stopping at either end; null
/// without items.
pub fn moved(visible: []const usize, selected: ?usize, delta: isize) ?usize {
    if (visible.len == 0) return null;
    const at = if (selected) |id| std.mem.indexOfScalar(usize, visible, id) orelse 0 else 0;
    return visible[@intCast(std.math.clamp(@as(isize, @intCast(at)) + delta, 0, @as(isize, @intCast(visible.len - 1))))];
}

/// The item to select once visible row `index` is removed: the next one, or
/// the one before the last.
pub fn afterRemoval(visible: []const usize, index: usize) ?usize {
    if (visible.len < 2) return null;
    return visible[if (index + 1 < visible.len) index + 1 else index - 1];
}

const testing = std.testing;
const TestEntry = struct { kind: Kind = .text, bytes: []const u8, pinned: bool = false };

test "equal copies move up, and only entries without a pin make room" {
    const entries = [_]TestEntry{ .{ .bytes = "b" }, .{ .bytes = "a" }, .{ .bytes = "keep", .pinned = true } };
    try testing.expectEqual(Copy{ .promote = 1 }, copied(entries, .text, "a"));
    try testing.expectEqual(Copy.insert, copied(entries, .files, "a"));
    try testing.expectEqual(@as(?usize, null), evicts(entries, 6, 1));
    try testing.expectEqual(@as(?usize, null), evicts(entries, max_bytes - 1, 1));
    try testing.expectEqual(@as(?usize, 1), evicts(entries, max_bytes, 1));
    const pins: [max_entries]TestEntry = @splat(.{ .bytes = "x", .pinned = true });
    try testing.expectEqual(Copy.full, copied(pins, .text, "new"));
}

test "history refuses binary text, broken images and oversized items" {
    try testing.expect(accepts(.text, "caf\u{e9}", 5) and !accepts(.text, "caf\u{e9}", 4));
    try testing.expect(!accepts(.text, "", 9) and !accepts(.text, "a\x00", 9) and !accepts(.files, "\xff", 9));
    try testing.expect(!accepts(.png, "\x89PNG\r\n\x1a\n", 9));
    try testing.expect(accepts(.png, "\x89PNG\r\n\x1a\n" ++ "0123456789abcdef", 9));
}

test "the picker keeps a nearby item selected" {
    const visible = [_]usize{ 4, 9, 2 };
    try testing.expectEqual(@as(?usize, 9), selection(&visible, 9));
    try testing.expectEqual(@as(?usize, 4), selection(&visible, 7));
    try testing.expectEqual(@as(?usize, 2), moved(&visible, 9, 5));
    try testing.expectEqual(@as(?usize, 9), moved(&visible, null, 1));
    try testing.expectEqual(@as(?usize, 2), afterRemoval(&visible, 1));
    try testing.expectEqual(@as(?usize, 9), afterRemoval(&visible, 2));
    try testing.expectEqual(@as(?usize, null), afterRemoval(visible[0..1], 0));
}
