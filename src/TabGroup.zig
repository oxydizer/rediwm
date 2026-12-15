//! Windows of several applications shown as one window with one tab strip
//! (docs/plans/heterogeneous-tabs.md). One member, the front, is shown and
//! carries the group's place; the others are hidden members. A hidden member
//! is minimized, so it is suspended, out of layout and never focused, and
//! `workspaces.visible` leaves it out of every window list (taskbar, dock,
//! switcher, start menu). Restoring a hidden member brings it to the front.
//!
//! The front's titlebar shows every member's tabs, one segment each; strip
//! ids pack the member's slot (`toplevel/tabs.zig`, `tabOwner`).
//!
//! Not yet: a tiled front's slot is not handed over (the new front is laid
//! out afresh), and Always on Top stays per window.
const std = @import("std");
const Toplevel = @import("Toplevel.zig");
const gpa = @import("main.zig").gpa;

const TabGroup = @This();

/// Members in strip order; never fewer than two while the group exists.
members: std.ArrayList(*Toplevel) = .empty,
front: *Toplevel,
/// The front's strip, one segment per member with tabs (`toplevel/tabs.zig`).
segments: [max_members]@import("ui").widgets.title_tabs.Segment = undefined,
/// The member slot of each of `segments`: members without tabs have none.
segment_slots: [max_members]usize = undefined,
/// The member asked to close by `close`: when it goes, the next front is
/// asked. Null when the group is not closing.
closing: ?*Toplevel = null,

pub const max_members = @import("ui").widgets.title_tabs.max_members;
pub const Error = error{ OutOfMemory, NotJoinable, GroupFull };

/// A member that is not the front: minimized because it is behind it.
pub fn hidden(top: *const Toplevel) bool {
    const group = top.tab_group orelse return false;
    return group.front != top;
}

/// Only windows that publish a tab strip join, and never dialogs.
fn joinable(top: *Toplevel) bool {
    const strip = top.titlebar_tabs orelse return false;
    return top.in_world and !top.closing and !top.backend_gone and strip.active() and top.parentWindow() == null;
}

/// Whether `member` may join `target`'s tab group (`join` would succeed).
pub fn canJoin(target: *Toplevel, member: *Toplevel) bool {
    if (target == member or !joinable(target) or !joinable(member)) return false;
    const group = target.tab_group orelse return true;
    return member.tab_group == group or group.members.items.len < max_members;
}

pub fn indexOf(group: *const TabGroup, top: *const Toplevel) ?usize {
    for (group.members.items, 0..) |member, i| if (member == top) return i;
    return null;
}

/// Adds `member` to `target`'s group, making one if it has none, at `index`
/// among the members (clamped; null appends). The member goes behind the
/// front. A member of the same group only moves to `index`.
pub fn join(target: *Toplevel, member: *Toplevel, index: ?usize) Error!void {
    if (target == member or !joinable(target) or !joinable(member)) return error.NotJoinable;
    if (target.tab_group) |group| if (member.tab_group == group) {
        const from = group.indexOf(member).?;
        _ = group.members.orderedRemove(from);
        group.members.insertAssumeCapacity(@min(index orelse group.members.items.len, group.members.items.len), member);
        repaint(group.front);
        return;
    };
    if (target.tab_group) |group| if (group.members.items.len >= max_members) return error.GroupFull;
    const group = target.tab_group orelse blk: {
        const made = try gpa.create(TabGroup);
        made.* = .{ .front = target };
        made.members.append(gpa, target) catch |err| {
            gpa.destroy(made);
            return err;
        };
        target.tab_group = made;
        break :blk made;
    };
    try group.members.ensureUnusedCapacity(gpa, 1);
    leave(member);
    group.members.insertAssumeCapacity(@min(index orelse group.members.items.len, group.members.items.len), member);
    member.tab_group = group;
    member.minimize();
    copyPlace(group.front, member);
    repaint(group.front);
}

/// The front's titlebar shows every member's tabs: redraw it after a change.
fn repaint(front: *Toplevel) void {
    if (front.in_world) front.syncChrome(false, Toplevel.nowMs()) catch {};
}

/// Takes `member` out of its group, as a window of its own, shown where the
/// group is. The group's place stays with the rest.
pub fn detach(member: *Toplevel) void {
    const group = member.tab_group orelse return;
    const front = group.front;
    const was_hidden = front != member;
    leave(member);
    if (was_hidden and member.in_world) {
        copyPlace(front, member);
        member.restore();
    }
}

/// Where the pointer holds a window that leaves its group by its tab: this far
/// into its titlebar, as a torn-off tab's new window opens (`lifecycle.zig`).
const grab_x = 100;

/// Takes `member` out of its group as a window of its own under the pointer
/// (`x`, `y`, layout coordinates), at the group's size, neither maximized nor
/// fullscreen, and focuses it. Nothing for a window not in a group.
pub fn detachAt(member: *Toplevel, x: f64, y: f64) void {
    if (member.tab_group == null) return;
    detach(member);
    if (!member.in_world) return;
    if (member.fullscreen) member.setFullscreen(false);
    if (member.maximized) member.setMaximized(false);
    const half_title = @as(f64, @floatFromInt(member.titlebarHeight())) / 2;
    member.setPosition(@intFromFloat(@round(x - grab_x)), @intFromFloat(@round(y - half_title)));
    member.server.world.focus(member);
}

/// Removes `member` from its group without showing it: for a member that
/// closes, unmaps or is about to join another group. The next member takes
/// the front's place (the right neighbour, else the left one); a group left
/// with one window dissolves.
pub fn leave(member: *Toplevel) void {
    _ = remove(member);
}

/// A member unmapped or closed (`handleUnmapped`): it leaves, and if it was
/// the one asked by `close`, the window now in the group's place is asked
/// next, so each application's own prompt (unsaved work, a running process)
/// shows in front, one at a time.
pub fn gone(member: *Toplevel) void {
    const group = member.tab_group orelse return;
    const was_asked = group.closing == member;
    const next = remove(member) orelse return;
    if (!was_asked) return;
    if (next.tab_group) |rest| rest.closing = next;
    next.sendClose();
}

/// Asks every member to close, the front first and each next one when the
/// one before it has gone (`gone`). Switching the front stops it: a member
/// that stayed open (its user cancelled a prompt) is not closed later by
/// surprise.
pub fn close(group: *TabGroup) void {
    group.closing = group.front;
    group.front.sendClose();
}

/// `leave`; returns the window in the group's place afterwards (the front,
/// or the last window of a group that dissolved), null if `member` was in
/// no group.
fn remove(member: *Toplevel) ?*Toplevel {
    const group = member.tab_group orelse return null;
    const index = group.indexOf(member).?;
    _ = group.members.orderedRemove(index);
    member.tab_group = null;
    if (group.closing == member) group.closing = null;
    if (group.front == member) {
        const next = group.members.items[@min(index, group.members.items.len - 1)];
        group.front = next;
        copyPlace(member, next);
        // A minimized group stays minimized.
        if (!member.minimized) next.restore();
    }
    if (group.members.items.len > 1) {
        repaint(group.front);
        return group.front;
    }
    const last = group.members.items[0];
    last.tab_group = null;
    repaint(last);
    group.members.deinit(gpa);
    gpa.destroy(group);
    return last;
}

/// Shows `member` in the front's place and hides the old front behind it.
/// Called by `restore` for a hidden member, so anything that restores a
/// window (activation, the taskbar, IPC) brings it forward.
pub fn bringToFront(member: *Toplevel) void {
    const group = member.tab_group orelse return;
    const old = group.front;
    if (old == member) return;
    group.closing = null;
    group.front = member;
    copyPlace(old, member);
    member.restore();
    old.minimize();
    repaint(member);
}

/// Gives `to` the place `from` has: workspace, maximized or fullscreen
/// state, and otherwise its position and client size.
fn copyPlace(from: *Toplevel, to: *Toplevel) void {
    if (!from.in_world or !to.in_world) return;
    const spaces = &to.server.world.workspaces;
    if (spaces.active and from.workspace_id != 0 and to.workspace_id != from.workspace_id) spaces.moveTo(to, from.workspace_id);
    const output = from.currentOutput();
    if (from.fullscreen) {
        if (output) |out| to.setFullscreenOn(out);
        return;
    }
    if (to.fullscreen) to.setFullscreen(false);
    if (from.maximized) {
        if (output) |out| to.setMaximizedOn(out);
        return;
    }
    if (to.maximized) to.setMaximized(false);
    to.setPosition(from.x, from.y);
    const box = from.clientGeometry();
    if (box.width > 0 and box.height > 0) _ = to.requestSize(box.width, box.height);
}
