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
/// top; turning it off puts it under the active window (`demote`). Neither
/// direction focuses, moves, resizes or floats it.
pub fn set(top: *Toplevel, enabled: bool) void {
    const server = top.server;
    if (server.locker != null or top.backend == .placeholder or top.closing) return;
    const before = alwaysOnTop(top);
    top.always_on_top_override = enabled;
    // A tab group is one window: its hidden members share the choice, and
    // `TabGroup.handOver` keeps a new front in step. Their menus follow it.
    if (top.tab_group) |group| for (group.members.items) |member| if (member != top) {
        member.always_on_top_override = enabled;
        publish(member);
    };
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

/// Whether `window` is `top` or one of its dialogs (any depth).
fn ownedBy(window: *Toplevel, top: *Toplevel) bool {
    var current: ?*Toplevel = window;
    for (0..max_owners) |_| {
        const candidate = current orelse return false;
        if (candidate == top) return true;
        current = candidate.owner();
    }
    return false;
}

/// What choosing a demotion anchor reads about one window.
const AnchorFacts = struct {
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

    fn of(window: *Toplevel, top: *Toplevel) AnchorFacts {
        const parent = window.frame_tree.node.parent;
        return .{
            .activated = window.activated,
            .modal = window.isModal(),
            .mapped = window.in_world,
            .minimized = window.minimized,
            .closing = window.closing,
            .visible = @import("workspaces.zig").visible(window),
            .same_workspace = window.workspace_id == top.workspace_id,
            .same_parent = parent != null and parent == top.frame_tree.node.parent,
            .pinned = pinned(window),
            .in_group = ownedBy(window, top),
        };
    }

    fn eligible(facts: AnchorFacts) bool {
        return facts.mapped and !facts.minimized and !facts.closing and facts.visible and
            facts.same_workspace and facts.same_parent and !facts.pinned and !facts.in_group;
    }
};

/// `chain[0]` is the active window, each next one the owner of the one
/// before, as far as modal dialogs hold them. The anchor is the active
/// window, or for a modal one the outermost owner it holds right beneath
/// it; both must be eligible. Its index, or null.
fn chooseAnchor(chain: []const AnchorFacts) ?usize {
    if (chain.len == 0 or !chain[0].activated or !chain[0].eligible()) return null;
    var index: usize = 0;
    while (chain[index].modal and index + 1 < chain.len) index += 1;
    return if (chain[index].eligible()) index else null;
}

/// The window a window that just stopped being pinned goes under
/// (`chooseAnchor`). Null: the window stays on top of the ordinary windows.
fn demotionAnchor(top: *Toplevel) ?*Toplevel {
    var windows: [max_owners]*Toplevel = undefined;
    var facts: [max_owners]AnchorFacts = undefined;
    var count: usize = 0;
    var current: ?*Toplevel = top.server.world.toplevels.first();
    while (current) |window| {
        if (count == max_owners) break;
        windows[count] = window;
        facts[count] = .of(window, top);
        count += 1;
        if (!facts[count - 1].modal) break;
        current = window.owner();
    }
    const index = chooseAnchor(facts[0..count]) orelse return null;
    return windows[index];
}

/// `top` stopped being Always on Top. Before this, the ordinary windows'
/// top was the active one; keep it so: `top` and the dialogs that were
/// pinned only through it (not those Always on Top themselves) go right
/// under the active window rather than over it. Reconciling and the
/// scrolling restack follow and have the last word.
fn demote(top: *Toplevel) void {
    const anchor = demotionAnchor(top) orelse return;
    var group: Group = .{ .siblings = .{ .tree = top.server.world.tree }, .top = top };
    if (sinkBelow(&group, &anchor.frame_tree.node) > 0) top.server.scheduleFrames();
}

/// `World.tree`'s children, where the movers are the windows of `top`'s
/// group that are ordinary now.
const Group = struct {
    siblings: Siblings,
    top: *Toplevel,

    fn first(self: *Group) ?*sn.Node {
        return self.siblings.first();
    }

    fn next(self: *Group, node: *sn.Node) ?*sn.Node {
        return self.siblings.next(node);
    }

    fn moves(self: *Group, node: *sn.Node) bool {
        const window = windowOf(node) orelse return false;
        return ownedBy(window, self.top) and !pinned(window);
    }

    fn moveBelow(self: *Group, node: *sn.Node, anchor: *sn.Node) void {
        self.siblings.moveBelow(node, anchor);
    }
};

/// Tells the window's own menu (titlebar tabs) the current state. Cheap:
/// sends nothing when unchanged.
pub fn publish(top: *Toplevel) void {
    if (top.titlebar_tabs) |strip| strip.syncAlwaysOnTop();
}

/// After the effective state of `top` changed: a window that stops being
/// Always on Top goes under the active window (`demote`), whichever way it
/// stopped; then the order is reconciled and a scrolling workspace restacks
/// its layers last.
fn restack(top: *Toplevel) void {
    const server = top.server;
    if (!alwaysOnTop(top) and top.in_world) demote(top);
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

/// One pass over `list` (`first`, `next`, `moves`, `moveBelow`): each item
/// above `anchor` that `moves` goes right below it, in the order met, so the
/// movers keep their order and stay above what was under the anchor.
fn sinkBelow(list: anytype, anchor: @TypeOf(list.first().?)) usize {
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
