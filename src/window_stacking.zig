//! Always on Top: the window's state, its one change path, and the stacking
//! rule. Every window frame is a child of `World.tree`; the rule is that each
//! frame of the pinned class comes after every other window frame there, so
//! raising an ordinary window, a fullscreen game included, never covers one.
//! Order is reconciled when something changes, never per frame. Focus and
//! MRU order are separate and untouched. Plan and evidence:
//! docs/plans/always-on-top.md.
const stacking = @import("desktop_model/stacking.zig");
const Toplevel = @import("Toplevel.zig");
const Server = @import("Server.zig");
const sn = @import("node.zig");
const scene_data = @import("scene_data.zig");
const Link = @import("wayland").server.wl.list.Link;

/// The effective state: the user's choice for this window, else the rules
/// (built-in browser PiP rules first, then the user's), else off.
pub fn alwaysOnTop(top: *const Toplevel) bool {
    return stacking.alwaysOnTop(top);
}

/// Stacked with the Always on Top windows: the window or one of its owners is
/// Always on Top, so raising an owner never covers its dialogs.
pub fn pinned(top: *Toplevel) bool {
    return stacking.pinned(top);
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
    if (stacking.partition(&siblings) > 0) server.scheduleFrames();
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

const ownedBy = stacking.ownedBy;
const AnchorFacts = stacking.AnchorFacts;

fn anchorFacts(window: *Toplevel, top: *Toplevel) AnchorFacts {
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

fn demotionAnchor(top: *Toplevel) ?*Toplevel {
    return stacking.demotionAnchor(top, top.server.world.toplevels.first(), anchorFacts);
}

/// `top` stopped being Always on Top. Before this, the ordinary windows'
/// top was the active one; keep it so: `top` and the dialogs that were
/// pinned only through it (not those Always on Top themselves) go right
/// under the active window rather than over it. Reconciling and the
/// scrolling restack follow and have the last word.
fn demote(top: *Toplevel) void {
    const anchor = demotionAnchor(top) orelse return;
    var group: Group = .{ .siblings = .{ .tree = top.server.world.tree }, .top = top };
    if (stacking.sinkBelow(&group, &anchor.frame_tree.node) > 0) top.server.scheduleFrames();
}

/// `World.tree`'s children, where the movers are the windows of `top`'s
/// group that are ordinary now.
const Group = struct {
    siblings: Siblings,
    top: *Toplevel,

    pub fn first(self: *Group) ?*sn.Node {
        return self.siblings.first();
    }

    pub fn next(self: *Group, node: *sn.Node) ?*sn.Node {
        return self.siblings.next(node);
    }

    pub fn moves(self: *Group, node: *sn.Node) bool {
        const window = windowOf(node) orelse return false;
        return ownedBy(window, self.top) and !pinned(window);
    }

    pub fn moveBelow(self: *Group, node: *sn.Node, anchor: *sn.Node) void {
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

    pub fn first(self: *Siblings) ?*sn.Node {
        return self.after(&self.tree.children.link);
    }

    pub fn next(self: *Siblings, node: *sn.Node) ?*sn.Node {
        return self.after(&node.link);
    }

    fn after(self: *Siblings, link: *Link) ?*sn.Node {
        const following = link.next orelse return null;
        if (following == &self.tree.children.link) return null;
        const node: *sn.Node = @fieldParentPtr("link", following);
        return node;
    }

    /// Null for nodes that are not windows (desktop, headers, X11 popups).
    pub fn class(_: *Siblings, node: *sn.Node) ?bool {
        return pinned(windowOf(node) orelse return null);
    }

    pub fn moveBelow(_: *Siblings, node: *sn.Node, anchor: *sn.Node) void {
        node.placeBelow(anchor);
        if (windowOf(node)) |top| top.syncXwaylandStack();
    }
};
