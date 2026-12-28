//! Always-on-top precedence, bounded owner walks and stable list operations.
//! The presenter provides the active window, anchor facts and list callbacks.
const std = @import("std");

/// How far owner chains are followed, as elsewhere in window code.
const max_owners = 32;

/// The effective state: the user's choice for this window, else the rules
/// (built-in browser PiP rules first, then the user's), else off.
pub fn alwaysOnTop(top: anytype) bool {
    return top.always_on_top_override orelse (top.live_rules.always_on_top orelse false);
}

/// Stacked with the Always on Top windows: the window or one of its owners is
/// Always on Top, so raising an owner never covers its dialogs.
pub fn pinned(top: anytype) bool {
    var current: ?@TypeOf(top) = top;
    for (0..max_owners) |_| {
        const window = current orelse return false;
        if (alwaysOnTop(window)) return true;
        current = window.owner();
    }
    return false;
}

/// Whether `window` is `top` or one of its dialogs (any depth).
pub fn ownedBy(window: anytype, top: @TypeOf(window)) bool {
    var current: ?@TypeOf(window) = window;
    for (0..max_owners) |_| {
        const candidate = current orelse return false;
        if (candidate == top) return true;
        current = candidate.owner();
    }
    return false;
}

/// What choosing a demotion anchor reads about one window.
pub const AnchorFacts = struct {
    activated: bool = true,
    modal: bool = false,
    mapped: bool = true,
    minimized: bool = false,
    closing: bool = false,
    visible: bool = true,
    same_workspace: bool = true,
    same_parent: bool = true,
    pinned: bool = false,
    /// The window stopping being pinned, or one of its dialogs.
    in_group: bool = false,

    fn eligible(facts: AnchorFacts) bool {
        return facts.mapped and !facts.minimized and !facts.closing and facts.visible and
            facts.same_workspace and facts.same_parent and !facts.pinned and !facts.in_group;
    }
};

/// `chain[0]` is the active window, each next one the owner of the one
/// before, as far as modal dialogs hold them. The anchor is the active
/// window, or for a modal one the outermost owner it holds right beneath
/// it; both must be eligible. Its index, or null.
pub fn chooseAnchor(chain: []const AnchorFacts) ?usize {
    if (chain.len == 0 or !chain[0].activated or !chain[0].eligible()) return null;
    var index: usize = 0;
    while (chain[index].modal and index + 1 < chain.len) index += 1;
    return if (chain[index].eligible()) index else null;
}

/// Gather the modal chain before testing eligibility, just as Classic does.
pub fn demotionAnchor(top: anytype, active: ?@TypeOf(top), comptime readFacts: anytype) ?@TypeOf(top) {
    var windows: [max_owners]@TypeOf(top) = undefined;
    var facts: [max_owners]AnchorFacts = undefined;
    var count: usize = 0;
    var current: ?@TypeOf(top) = active;
    while (current) |window| {
        if (count == max_owners) break;
        windows[count] = window;
        facts[count] = readFacts(window, top);
        count += 1;
        if (!facts[count - 1].modal) break;
        current = window.owner();
    }
    const index = chooseAnchor(facts[0..count]) orelse return null;
    return windows[index];
}

/// One pass over `list` (`first`, `next`, `class`, `moveBelow`): each
/// ordinary item after the lowest pinned one moves just below it, in the
/// order met, so both groups keep their order. Returns how many moved.
pub fn partition(list: anytype) usize {
    var moved: usize = 0;
    var boundary: ?@TypeOf(list.first().?) = null;
    var item = list.first();
    while (item) |current| {
        // Read before a move changes what follows.
        const following = list.next(current);
        if (list.class(current)) |is_pinned| {
            if (is_pinned) {
                if (boundary == null) boundary = current;
            } else if (boundary) |anchor| {
                list.moveBelow(current, anchor);
                moved += 1;
            }
        }
        item = following;
    }
    return moved;
}

/// One pass over `list` (`first`, `next`, `moves`, `moveBelow`): each item
/// above `anchor` that `moves` goes right below it, in the order met, so the
/// movers keep their order and stay above what was under the anchor.
pub fn sinkBelow(list: anytype, anchor: @TypeOf(list.first().?)) usize {
    var moved: usize = 0;
    var above = false;
    var item = list.first();
    while (item) |current| {
        const following = list.next(current);
        if (current == anchor) {
            above = true;
        } else if (above and list.moves(current)) {
            list.moveBelow(current, anchor);
            moved += 1;
        }
        item = following;
    }
    return moved;
}

/// An array standing in for the scene list: `order` holds item indexes bottom
/// to top; `classes[i]` is item i's class (null: not a window).
const TestList = struct {
    classes: []const ?bool,
    /// For `sinkBelow`: the items that stopped being pinned with the window.
    movers: []const bool = &.{},
    order: std.ArrayList(usize),

    fn position(self: *TestList, item: usize) usize {
        return std.mem.indexOfScalar(usize, self.order.items, item).?;
    }

    fn first(self: *TestList) ?usize {
        return if (self.order.items.len == 0) null else self.order.items[0];
    }

    fn next(self: *TestList, item: usize) ?usize {
        const at = self.position(item) + 1;
        return if (at < self.order.items.len) self.order.items[at] else null;
    }

    fn class(self: *TestList, item: usize) ?bool {
        return self.classes[item];
    }

    fn moves(self: *TestList, item: usize) bool {
        return self.movers[item];
    }

    fn moveBelow(self: *TestList, item: usize, anchor: usize) void {
        _ = self.order.orderedRemove(self.position(item));
        self.order.insert(std.testing.allocator, self.position(anchor), item) catch unreachable;
    }
};

fn expectPartition(classes: []const ?bool, expected: []const usize, expected_moves: usize) !void {
    var list: TestList = .{ .classes = classes, .order = .empty };
    defer list.order.deinit(std.testing.allocator);
    for (0..classes.len) |i| try list.order.append(std.testing.allocator, i);
    try std.testing.expectEqual(expected_moves, partition(&list));
    try std.testing.expectEqualSlices(usize, expected, list.order.items);
    // A second pass finds nothing to do.
    try std.testing.expectEqual(@as(usize, 0), partition(&list));
}

test "ordinary windows above a pinned one move below the lowest pinned one, in order" {
    const desktop: ?bool = null;
    const ordinary: ?bool = false;
    const on_top: ?bool = true;
    // Nothing pinned, or already in order: no move.
    try expectPartition(&.{ desktop, ordinary, ordinary }, &.{ 0, 1, 2 }, 0);
    try expectPartition(&.{ desktop, ordinary, on_top, on_top }, &.{ 0, 1, 2, 3 }, 0);
    // A game raised over a PiP goes back under it.
    try expectPartition(&.{ desktop, on_top, ordinary }, &.{ 0, 2, 1 }, 1);
    // Several of each keep their own order; non-windows stay where they are.
    try expectPartition(&.{ desktop, on_top, ordinary, on_top, ordinary, desktop }, &.{ 0, 2, 4, 1, 3, 5 }, 2);
    // Interleaved, bottom to top: pinned A, ordinary B, pinned C, ordinary D
    // become B, D, A, C.
    try expectPartition(&.{ on_top, ordinary, on_top, ordinary }, &.{ 1, 3, 0, 2 }, 2);
    // A window that stops being pinned stays on top of the ordinary ones.
    try expectPartition(&.{ ordinary, on_top, ordinary, on_top }, &.{ 0, 2, 1, 3 }, 1);
}

/// Runs `sinkBelow` then `partition` (as `restack` does) on items 0..n in
/// order; `classes` are after the change, `movers` the demoted ones.
/// A null anchor is `demote`'s fallback: no move, only the reconcile.
fn expectDemotion(classes: []const ?bool, movers: []const bool, anchor: ?usize, expected: []const usize) !void {
    var list: TestList = .{ .classes = classes, .movers = movers, .order = .empty };
    defer list.order.deinit(std.testing.allocator);
    for (0..classes.len) |i| try list.order.append(std.testing.allocator, i);
    if (anchor) |item| _ = sinkBelow(&list, item);
    _ = partition(&list);
    try std.testing.expectEqualSlices(usize, expected, list.order.items);
    // The result keeps the rule: no ordinary window above a pinned one, and
    // reconciling again changes nothing.
    var seen_pinned = false;
    for (list.order.items) |item| if (classes[item]) |is_pinned| {
        if (is_pinned) seen_pinned = true else try std.testing.expect(!seen_pinned);
    };
    try std.testing.expectEqual(@as(usize, 0), partition(&list));
}

test "a window that stops being pinned goes under the active ordinary window" {
    const desktop: ?bool = null;
    const ordinary: ?bool = false;
    const on_top: ?bool = true;
    // 0 desktop, 1 other, 2 active, 3 unpinned: 3 goes under 2.
    try expectDemotion(&.{ desktop, ordinary, ordinary, ordinary }, &.{ false, false, false, true }, 2, &.{ 0, 1, 3, 2 });
    // Several pinned windows: only the unpinned one (3) moves; 4 and 5 stay on top.
    try expectDemotion(&.{ desktop, ordinary, ordinary, ordinary, on_top, on_top }, &.{ false, false, false, true, false, false }, 2, &.{ 0, 1, 3, 2, 4, 5 });
    // Pinned in between keeps its place: 3 is pinned, 4 unpinned.
    try expectDemotion(&.{ ordinary, ordinary, on_top, ordinary, on_top }, &.{ false, false, false, true, false }, 1, &.{ 0, 3, 1, 2, 4 });
    // A dialog pinned only through its owner goes with it, in order.
    try expectDemotion(&.{ ordinary, ordinary, ordinary }, &.{ false, true, true }, 0, &.{ 1, 2, 0 });
    // A dialog Always on Top itself stays pinned above everything.
    try expectDemotion(&.{ ordinary, ordinary, on_top }, &.{ false, true, false }, 0, &.{ 1, 0, 2 });
    // A modal active window: the anchor is the owner it holds (0), so the
    // unpinned window (2) goes under both.
    try expectDemotion(&.{ ordinary, ordinary, ordinary }, &.{ false, false, true }, 0, &.{ 2, 0, 1 });
    // Nothing above the anchor moves down past what was under it.
    try expectDemotion(&.{ ordinary, ordinary, ordinary }, &.{ true, false, false }, 1, &.{ 0, 1, 2 });
    // No eligible anchor (another scene parent, workspace, ...): the window
    // stays on top of the ordinary windows, under the pinned ones.
    try expectDemotion(&.{ desktop, ordinary, ordinary, on_top }, &.{ false, false, true, false }, null, &.{ 0, 1, 2, 3 });
    try expectDemotion(&.{ ordinary, on_top, ordinary, on_top }, &.{ false, false, true, false }, null, &.{ 0, 2, 1, 3 });
}

test "the demotion anchor: the active window or the owner its modal dialog holds, both eligible" {
    const ordinary: AnchorFacts = .{};
    const modal: AnchorFacts = .{ .modal = true };
    try std.testing.expectEqual(@as(?usize, 0), chooseAnchor(&.{ordinary}));
    try std.testing.expectEqual(@as(?usize, null), chooseAnchor(&.{}));
    // The active window itself must qualify.
    const unfit = [_]AnchorFacts{
        .{ .activated = false },   .{ .mapped = false },  .{ .minimized = true },
        .{ .closing = true },      .{ .visible = false }, .{ .same_workspace = false },
        .{ .same_parent = false }, .{ .pinned = true },   .{ .in_group = true },
    };
    for (unfit) |facts| try std.testing.expectEqual(@as(?usize, null), chooseAnchor(&.{facts}));
    // A modal active window: the owner it holds, through nested dialogs.
    try std.testing.expectEqual(@as(?usize, 1), chooseAnchor(&.{ modal, ordinary }));
    try std.testing.expectEqual(@as(?usize, 2), chooseAnchor(&.{ modal, modal, ordinary }));
    // A modal dialog without an owner is its own anchor.
    try std.testing.expectEqual(@as(?usize, 0), chooseAnchor(&.{modal}));
    // A modal dialog Always on Top itself, over an ordinary owner: none.
    try std.testing.expectEqual(@as(?usize, null), chooseAnchor(&.{ .{ .modal = true, .pinned = true }, ordinary }));
    // A modal dialog of the window being unpinned: none.
    try std.testing.expectEqual(@as(?usize, null), chooseAnchor(&.{ .{ .modal = true, .in_group = true }, ordinary }));
    // An eligible dialog over an owner that is not: none.
    try std.testing.expectEqual(@as(?usize, null), chooseAnchor(&.{ modal, .{ .minimized = true } }));
    try std.testing.expectEqual(@as(?usize, null), chooseAnchor(&.{ modal, .{ .same_parent = false } }));
    try std.testing.expectEqual(@as(?usize, null), chooseAnchor(&.{ modal, .{ .pinned = true } }));
}
