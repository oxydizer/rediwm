//! Always on Top: the window's state, its one change path, and the stacking
//! rule. Every window frame is a child of `World.tree`; the rule is that each
//! frame of the pinned class comes after every other window frame there, so
//! raising an ordinary window, a fullscreen game included, never covers one.
//! Order is reconciled when something changes, never per frame. Focus and
//! MRU order are separate and untouched. Plan and evidence:
//! docs/plans/always-on-top.md.
const std = @import("std");
const Toplevel = @import("Toplevel.zig");
const Server = @import("Server.zig");
const sn = @import("node.zig");
const scene_data = @import("scene_data.zig");
const Link = @import("wayland").server.wl.list.Link;

/// How far owner chains are followed, as elsewhere in window code.
const max_owners = 32;

/// The effective state: the user's choice for this window, else the rules
/// (built-in browser PiP rules first, then the user's), else off.
pub fn alwaysOnTop(top: *const Toplevel) bool {
    return top.always_on_top_override orelse (top.live_rules.always_on_top orelse false);
}

/// Stacked with the Always on Top windows: the window or one of its owners is
/// Always on Top, so raising an owner never covers its dialogs.
pub fn pinned(top: *Toplevel) bool {
    var current: ?*Toplevel = top;
    for (0..max_owners) |_| {
        const window = current orelse return false;
        if (alwaysOnTop(window)) return true;
        current = window.owner();
    }
    return false;
}

/// Where an ordinary window's raise stops: the lowest pinned frame other than
/// its own. Null for a pinned window, which raises to the top.
pub fn floor(top: *Toplevel) ?*sn.Node {
    if (pinned(top)) return null;
    const own = &top.frame_tree.node;
    const parent = own.parent orelse return null;
    var iterator = parent.children.iterator(.forward);
    while (iterator.next()) |node| {
        if (node == own) continue;
        const other = windowOf(node) orelse continue;
        if (pinned(other)) return node;
    }
    return null;
}

/// The lower of two siblings (either may be null).
pub fn lower(first: ?*sn.Node, second: ?*sn.Node) ?*sn.Node {
    const a = first orelse return second;
    const b = second orelse return a;
    const parent = a.parent orelse return a;
    var iterator = parent.children.iterator(.forward);
    while (iterator.next()) |node| {
        if (node == a) return a;
        if (node == b) return b;
    }
    return a;
}

/// Restores the rule after a change: every ordinary window frame found above
/// a pinned one goes just below the lowest pinned frame. Both groups keep
/// their relative order. X11 stacking follows each moved window.
pub fn reconcile(server: *Server) void {
    var siblings: Siblings = .{ .tree = server.world.tree };
    if (partition(&siblings) > 0) server.scheduleFrames();
}

/// The menus' toggle.
pub fn toggle(top: *Toplevel) void {
    set(top, !alwaysOnTop(top));
}

/// The user's choice for `top`, kept for the window's lifetime and over any
/// rule, so a later title or app ID cannot undo it. The one path that changes
/// the state on purpose; rules changing under a window go through
/// `rulesChanged`. Turning it on brings the window (and its dialogs) to the
/// top; neither direction focuses, moves, resizes or floats it.
pub fn set(top: *Toplevel, enabled: bool) void {
    const server = top.server;
    if (server.locker != null or top.backend == .placeholder or top.closing) return;
    const before = alwaysOnTop(top);
    top.always_on_top_override = enabled;
    if (before == enabled) return;
    if (enabled and top.in_world) {
        top.raise();
        server.world.raiseTransientChildren(top);
    }
    restack(top);
    changed(top);
}

/// `top`'s rules were re-resolved (title or app ID, config reload); `before`
/// is the effective state they replaced.
pub fn rulesChanged(top: *Toplevel, before: bool) void {
    if (alwaysOnTop(top) == before) return;
    restack(top);
    changed(top);
}

/// Tells the window's own menu (titlebar tabs) the current state. Cheap:
/// sends nothing when unchanged.
pub fn publish(top: *Toplevel) void {
    if (top.titlebar_tabs) |strip| strip.syncAlwaysOnTop();
}

fn restack(top: *Toplevel) void {
    const server = top.server;
    reconcile(server);
    const scroll_tiling = @import("scroll_tiling.zig");
    if (top.workspace_id != 0 and scroll_tiling.scrolling(server, top.workspace_id)) scroll_tiling.restack(server, top.workspace_id);
    server.scheduleFrames();
}

fn changed(top: *Toplevel) void {
    publish(top);
    if (top.server.ipc) |ipc| {
        @import("ipc/events.zig").onWindowChanged(ipc, top);
        ipc.wait_mgr.checkAll();
    }
}

fn windowOf(node: *sn.Node) ?*Toplevel {
    const data = scene_data.SceneData.fromNode(node) orelse return null;
    if (data.role != .toplevel) return null;
    return data.role.toplevel;
}

/// `World.tree`'s children as `partition` reads them.
const Siblings = struct {
    tree: *sn.Tree,

    fn first(self: *Siblings) ?*sn.Node {
        return self.after(&self.tree.children.link);
    }

    fn next(self: *Siblings, node: *sn.Node) ?*sn.Node {
        return self.after(&node.link);
    }

    fn after(self: *Siblings, link: *Link) ?*sn.Node {
        const following = link.next orelse return null;
        if (following == &self.tree.children.link) return null;
        const node: *sn.Node = @fieldParentPtr("link", following);
        return node;
    }

    /// Null for nodes that are not windows (desktop, headers, X11 popups).
    fn class(_: *Siblings, node: *sn.Node) ?bool {
        return pinned(windowOf(node) orelse return null);
    }

    fn moveBelow(_: *Siblings, node: *sn.Node, anchor: *sn.Node) void {
        node.placeBelow(anchor);
        if (windowOf(node)) |top| top.syncXwaylandStack();
    }
};

/// One pass over `list` (`first`, `next`, `class`, `moveBelow`): each
/// ordinary item after the lowest pinned one moves just below it, in the
/// order met, so both groups keep their order. Returns how many moved.
fn partition(list: anytype) usize {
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

/// An array standing in for the scene list: `order` holds item indexes bottom
/// to top; `classes[i]` is item i's class (null: not a window).
const TestList = struct {
    classes: []const ?bool,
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
    // A window that stops being pinned stays on top of the ordinary ones.
    try expectPartition(&.{ ordinary, on_top, ordinary, on_top }, &.{ 0, 2, 1, 3 }, 1);
}
