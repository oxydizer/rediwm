//! Putting a saved workspace layout back over live windows: which saved row
//! a stable order names, and the split tree and scrolling strip that remain
//! once windows that are missing or now elsewhere drop out. Hosts own the
//! file, its validation, the claims and the live windows.
//!
//! `windows`, `nodes`, `columns` and `workspaces` are rows of a validated
//! `config.workspace_layout` snapshot, so each order names one window.
//! `matches` holds the live window ID each window row was claimed by. `live`
//! turns such an ID into the member it is now with `member(id, workspace)`:
//! null when the window closed, left that workspace or floats.
const std = @import("std");
const Allocator = std.mem.Allocator;
const auto = @import("auto_layout.zig");

/// The live ID that claimed the window saved with `order`.
pub fn claimed(windows: anytype, matches: []const ?u64, order: u64) ?u64 {
    for (windows, matches) |window, id| if (window.order == order) return id;
    return null;
}

/// The live ID of the window that had focus on the workspace `id` was saved
/// on. Null when it was `id` itself, is not back yet or was not saved: then
/// mapping `id` may take the focus.
pub fn rememberedFocus(workspaces: anytype, windows: anytype, matches: []const ?u64, id: u64) ?u64 {
    const saved = for (windows, matches) |window, match| {
        if (match == id) break window;
    } else return null;
    for (workspaces) |workspace| {
        if (workspace.id != saved.workspace) continue;
        const order = workspace.focus_order orelse return null;
        return if (order == saved.order) null else claimed(windows, matches, order);
    }
    return null;
}

/// Appends `node` and its children in the order `tree` reads them.
pub fn flatten(comptime Node: type, allocator: Allocator, list: *std.ArrayList(Node), node: *const auto.Node) !void {
    try list.append(allocator, .{ .id = if (node.member) |member| member.key.id else null, .axis = @fromBackingInt(@intCast(@backingInt(node.axis))), .ratio = node.ratio });
    if (node.children) |children| {
        try flatten(Node, allocator, list, children.a);
        try flatten(Node, allocator, list, children.b);
    }
}

/// The split tree of `nodes`, a split with one side left becoming that side.
pub fn tree(allocator: Allocator, nodes: anytype, windows: anytype, matches: []const ?u64, live: anytype) !auto.Tree {
    var cursor: usize = 0;
    return .{ .root = if (nodes.len > 0) try branch(allocator, nodes, &cursor, windows, matches, live) else null };
}

fn branch(allocator: Allocator, nodes: anytype, cursor: *usize, windows: anytype, matches: []const ?u64, live: anytype) !?*auto.Node {
    const saved = nodes[cursor.*];
    cursor.* += 1;
    if (saved.id) |order| {
        const member = liveMember(windows, matches, order, saved.group, live) orelse return null;
        const node = try allocator.create(auto.Node);
        node.* = .{ .member = member };
        return node;
    }
    var first: auto.Tree = .{ .root = try branch(allocator, nodes, cursor, windows, matches, live) };
    errdefer first.deinit(allocator);
    var second: auto.Tree = .{ .root = try branch(allocator, nodes, cursor, windows, matches, live) };
    errdefer second.deinit(allocator);
    const a = first.root orelse return second.root;
    const b = second.root orelse return a;
    const node = try allocator.create(auto.Node);
    node.* = .{ .children = .{ .a = a, .b = b }, .axis = @fromBackingInt(@intCast(@backingInt(saved.axis))), .ratio = saved.ratio };
    return node;
}

/// The columns of `strip` as `strip` below reads them.
pub fn columnsOf(comptime Column: type, comptime Member: type, allocator: Allocator, live: anytype) ![]const Column {
    const result = try allocator.alloc(Column, live.columns.items.len);
    for (live.columns.items, result) |column, *out| {
        const members = try allocator.alloc(Member, column.cells.items.len);
        for (column.cells.items, members) |cell, *member| member.* = .{ .id = cell.member.key.id, .weight = cell.weight };
        out.* = .{ .width = column.width, .members = members };
    }
    return result;
}

/// The scrolling strip of `columns`, without columns left empty. `scroll` is
/// the `scroll_layout` file.
pub fn strip(comptime scroll: type, allocator: Allocator, columns: anytype, view: f64, windows: anytype, matches: []const ?u64, live: anytype) !scroll.Strip {
    var result: scroll.Strip = .{ .view = view };
    errdefer result.deinit(allocator);
    for (columns) |column| {
        var cells: std.ArrayList(scroll.Cell) = .empty;
        errdefer cells.deinit(allocator);
        for (column.members) |saved| {
            const member = liveMember(windows, matches, saved.id, saved.group, live) orelse continue;
            const known = result.contains(member.key) or for (cells.items) |cell| {
                if (std.meta.eql(cell.member.key, member.key)) break true;
            } else false;
            if (!known) try cells.append(allocator, .{ .member = member, .weight = saved.weight });
        }
        if (cells.items.len == 0) continue;
        try result.columns.append(allocator, .{ .width = scroll.clampFraction(column.width), .cells = cells });
    }
    return result;
}

/// A tab group's leaf from an older version names no window.
fn liveMember(windows: anytype, matches: []const ?u64, order: u64, group: bool, live: anytype) ?auto.Member {
    if (group) return null;
    for (windows, matches) |window, id| if (window.order == order) return live.member(id orelse return null, window.workspace);
    return null;
}

const testing = std.testing;
const TestNode = struct { id: ?u64 = null, group: bool = false, axis: enum { horizontal, vertical } = .horizontal, ratio: f64 = 0.5 };
const TestWindow = struct { order: u64, workspace: u8 = 1 };
/// Live window `id` is member `id`, unless it closed.
const TestLive = struct {
    closed: u64 = 0,
    fn member(live: TestLive, id: u64, _: u8) ?auto.Member {
        return if (id == live.closed) null else .{ .key = .{ .id = id }, .order = id };
    }
};
const test_windows = [_]TestWindow{ .{ .order = 1 }, .{ .order = 2 }, .{ .order = 3 } };
const test_nodes = [_]TestNode{ .{ .ratio = 0.3 }, .{ .id = 1 }, .{ .axis = .vertical, .ratio = 0.7 }, .{ .id = 2 }, .{ .id = 3 } };

fn restoreTwice(allocator: Allocator) !void {
    const matches = [_]?u64{ 11, 12, 13 };
    var whole = try tree(allocator, test_nodes, test_windows, &matches, TestLive{});
    defer whole.deinit(allocator);
    var list: std.ArrayList(TestNode) = .empty;
    defer list.deinit(allocator);
    try flatten(TestNode, allocator, &list, whole.root.?);
    try testing.expectEqual(@as(usize, 5), list.items.len);
    for (list.items, test_nodes) |now, saved| {
        try testing.expectEqual(if (saved.id) |id| id + 10 else null, now.id);
        try testing.expect(now.axis == saved.axis and now.ratio == saved.ratio);
    }
    // Losing one side of the inner split leaves the other in its place.
    var pruned = try tree(allocator, test_nodes, test_windows, &matches, TestLive{ .closed = 12 });
    defer pruned.deinit(allocator);
    const root = pruned.root.?;
    try testing.expectEqual(@as(f64, 0.3), root.ratio);
    try testing.expectEqual(@as(u64, 13), root.children.?.b.member.?.key.id);
}

test "a saved tree returns under live IDs, and splits collapse around missing windows" {
    try testing.checkAllAllocationFailures(testing.allocator, restoreTwice, .{});
}

test "a remembered window keeps focus only once it is back" {
    const workspaces = [_]struct { id: u8, focus_order: ?u64 }{.{ .id = 1, .focus_order = 2 }};
    try testing.expectEqual(@as(?u64, 12), rememberedFocus(workspaces, test_windows, &.{ 11, 12, null }, 11));
    try testing.expectEqual(@as(?u64, null), rememberedFocus(workspaces, test_windows, &.{ 11, 12, null }, 12));
    try testing.expectEqual(@as(?u64, null), rememberedFocus(workspaces, test_windows, &.{ 11, null, null }, 11));
    try testing.expectEqual(@as(?u64, null), rememberedFocus(workspaces, test_windows, &.{ 11, 12, null }, 99));
}
