//! Windows of several applications shown as one window with one tab strip
//! (docs/plans/heterogeneous-tabs.md). One member, the front, is shown and
//! carries the group's place; the others are hidden members. A hidden member
//! is minimized, so it is suspended, out of layout and never focused, and
//! `workspaces.visible` leaves it out of every window list (taskbar, dock,
//! switcher, start menu). Restoring a hidden member brings it to the front.
//!
//! The front's titlebar shows every member's tabs, one segment each; strip
//! ids pack the member's slot (`toplevel/tabs.zig`, `tabOwner`). The group
//! is one window to the user: its place, layout, float choice and Always on
//! Top go with the front (`handOver`).
const group_policy = @import("desktop_model").tab_group;
const std = @import("std");
const wl = @import("wayland").server.wl;
const Output = @import("Output.zig");
const window_layout = @import("toplevel/layout.zig");
const Toplevel = @import("Toplevel.zig");
const gpa = @import("main.zig").gpa;
const stacking = @import("window_stacking.zig");

const TabGroup = @This();

/// Members in strip order; never fewer than two while the group exists.
members: std.ArrayList(*Toplevel) = .empty,
front: *Toplevel,
/// The front's strip, one segment per member with tabs (`toplevel/tabs.zig`).
segments: [max_members]@import("ui").widgets.title_tabs.Segment = undefined,
/// The member slot of each of `segments`: members without tabs have none.
segment_slots: [max_members]usize = undefined,
/// The app icon of each of `segments`, used while the strip mixes clients.
segment_icons: [max_members]@import("ui").widgets.title_tabs.SegmentIcon = undefined,
/// The member asked to close by `close`: when it goes, the next front is
/// asked. Null when the group is not closing. Set only through `setClosing`.
closing: ?*Toplevel = null,
pending: ?Pending = null,

const Pending = struct {
    member: *Toplevel,
    tab: u64,
    timer: *wl.EventSource,
    configure: Toplevel.ConfigureWait,
    target: Toplevel.RestoreGeometry,
    before: Toplevel.RestoreGeometry,
    restore: Toplevel.RestoreGeometry,
};

/// Groups whose `closing` is set, so input costs nothing while none is.
var closing_groups: u32 = 0;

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
    return group_policy.admission(group.members.items.len, member.tab_group == group, max_members) != .full;
}

/// Whether a window that does not exist yet (a tab torn off onto `target`'s
/// strip) could join `target`'s tab group: the target can, and there is room.
pub fn canTake(target: *Toplevel) bool {
    if (!joinable(target)) return false;
    const group = target.tab_group orelse return true;
    return group_policy.fits(group.members.items.len, 1, max_members);
}

/// Whether `window` with all its tabs (every member of its group, if it is
/// in one) could join `target`'s tab group (`joinWindow`).
pub fn canTakeWindow(target: *Toplevel, window: *Toplevel) bool {
    const group = window.tab_group orelse return canJoin(target, window);
    if (!joinable(target) or target.tab_group == group) return false;
    for (group.members.items) |member| if (!joinable(member)) return false;
    const there = if (target.tab_group) |other| other.members.items.len else 1;
    return group_policy.fits(there, group.members.items.len, max_members);
}

/// `window` joins `target`'s tab group at `index` (null for the end), or,
/// if it is in a group itself, every member of it does, in order, from there.
/// The caller brings `window` to the front.
pub fn joinWindow(target: *Toplevel, window: *Toplevel, index: ?usize) Error!void {
    const group = window.tab_group orelse return join(target, window, index);
    var members: [max_members]*Toplevel = undefined;
    const count = group.members.items.len;
    @memcpy(members[0..count], group.members.items);
    // Each join takes a member out of `group`, which dissolves on the way.
    for (members[0..count], 0..) |member, offset| {
        try join(target, member, if (index) |at| at + offset else null);
    }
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
    if (target.tab_group) |group| switch (group_policy.admission(group.members.items.len, member.tab_group == group, max_members)) {
        .reorder => return move(member, index),
        .full => return error.GroupFull,
        .insert => {},
    };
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
    group_policy.insert(&group.members, member, index);
    member.tab_group = group;
    member.minimize();
    copyPlace(group.front, member);
    repaint(group.front);
}

/// Moves `member` to `index` among its group's members, counted without it
/// (clamped; null for the end). Its tabs move with it in the strip.
pub fn move(member: *Toplevel, index: ?usize) void {
    const group = member.tab_group orelse return;
    group_policy.move(&group.members, group.indexOf(member).?, index);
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

/// Takes `member` out of its group and focuses it. A scrolling tile gets
/// its own place in the strip; a floating tear-off appears at the pointer.
pub fn detachAt(member: *Toplevel, x: f64, y: f64) void {
    const group = member.tab_group orelse return;
    const scrolling = @import("scroll_tiling.zig");
    const from_strip = scrolling.isMember(group.front);
    detach(member);
    if (!member.in_world) return;
    if (member.fullscreen) member.setFullscreen(false);
    if (member.maximized) member.setMaximized(false);
    if (from_strip and scrolling.managesCover(member)) {
        // Keep the position and the cached tile target in agreement. A
        // pointer move here bypasses the strip, and reflow may keep an
        // unchanged target without placing the window again.
        member.server.world.workspaces.tiler.flushNow(member.server);
        member.server.world.focus(member);
        return;
    }
    const half_title = @as(f64, @floatFromInt(member.titlebarHeight())) / 2;
    member.setPosition(@intFromFloat(@round(x - grab_x)), @intFromFloat(@round(y - half_title)));
    member.server.world.focus(member);
}

/// Removes `member` from its group without showing it: for a member that
/// closes, unmaps or is about to join another group. The next member takes
/// the front's place (the right neighbor, else the left one); a group left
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
    if (next.tab_group) |rest| rest.setClosing(next);
    next.sendClose();
}

/// Asks every member to close, the front first and each next one when the
/// one before it has gone (`gone`). It goes on only while nobody answers: a
/// key or button press for the asked member or its dialogs (a prompt about
/// unsaved work or a running process), switching the front, or the member
/// leaving the group stops it, and the rest stay open. Closing again starts
/// over from the front.
pub fn close(group: *TabGroup) void {
    group.cancelSelection();
    group.setClosing(group.front);
    group.front.sendClose();
}

fn setClosing(group: *TabGroup, asked: ?*Toplevel) void {
    if (group.closing == null and asked != null) closing_groups += 1;
    if (group.closing != null and asked == null) closing_groups -= 1;
    group.closing = asked;
}

/// The user pressed a key or button for `top` (keyboard focus, or the
/// surface under the pointer). If it, or the window it is a dialog of, was
/// asked to close by `close`, the user is answering it: whatever the answer,
/// the rest of its group stays open.
pub fn noteInput(top: *Toplevel) void {
    if (closing_groups == 0) return;
    var current: ?*Toplevel = top;
    var depth: usize = 0;
    while (current) |window| : (current = window.parentWindow()) {
        if (window.tab_group) |group| if (group.closing == window) group.setClosing(null);
        depth += 1;
        if (depth == 32) break;
    }
}

/// `noteInput` for the window with keyboard focus.
pub fn noteKey(server: *@import("Server.zig")) void {
    if (closing_groups == 0) return;
    const focused = server.input.seat.keyboard_state.focused_surface orelse return;
    if (Toplevel.fromSurface(server, focused)) |top| noteInput(top);
}

/// `leave`; returns the window in the group's place afterwards (the front,
/// or the last window of a group that dissolved), null if `member` was in
/// no group.
fn remove(member: *Toplevel) ?*Toplevel {
    const group = member.tab_group orelse return null;
    group.cancelSelection();
    const index = group.indexOf(member).?;
    _ = group.members.orderedRemove(index);
    member.tab_group = null;
    if (group.closing == member) group.setClosing(null);
    if (group.front == member) {
        const next = group.members.items[group_policy.successor(index, group.members.items.len)];
        group.front = next;
        handOver(member, next, null);
        // A minimized group stays minimized.
        if (!member.minimized) next.restore();
        if (member.desktop_hidden) @import("show_desktop.zig").keepHidden(next);
        stacking.reconcile(next.server);
    }
    if (group.members.items.len > 1) {
        repaint(group.front);
        return group.front;
    }
    const last = group.members.items[0];
    last.tab_group = null;
    group.setClosing(null);
    repaint(last);
    group.members.deinit(gpa);
    gpa.destroy(group);
    return last;
}

/// Only explicit tab selection from a settled maximized XDG window uses this
/// path. Normal ownership, visibility, and focus stay on the current front.
pub fn deferSelection(member: *Toplevel, tab: u64) bool {
    const group = member.tab_group orelse return false;
    const target = group.selectionGeometry(member) orelse return false;
    const timer = member.server.wl_server.getEventLoop().addTimer(*TabGroup, selectionExpired, group) catch return true;
    timer.timerUpdate(600) catch {
        timer.remove();
        return true;
    };
    const before = member.rememberGeometry();
    const restore = member.floatingGeometry();
    const backend = member.backend.xdg.xdg_toplevel;
    if (backend.resource.getVersion() >= 6) _ = backend.setSuspended(false);
    _ = backend.setMaximized(true);
    group.pending = .{
        .member = member,
        .tab = tab,
        .timer = timer,
        .configure = member.requestSize(target.width, target.height),
        .target = target,
        .before = before,
        .restore = restore,
    };
    return true;
}

fn selectionGeometry(group: *TabGroup, member: *Toplevel) ?Toplevel.RestoreGeometry {
    const front = group.front;
    if (member == front or member.backend != .xdg or front.backend != .xdg or
        !member.minimized or !member.in_world or !member.isMapped() or
        !front.activated or !front.isMapped() or front.minimized or !front.maximized or !front.isMaximized() or
        front.scroll_cover or front.fullscreen or member.fullscreen or
        member.workspace_id != front.workspace_id or
        front.size_wait != .none or front.size_w.active() or front.size_h.active() or
        front.move_x.active() or front.move_y.active() or front.isResizing() or
        member.size_wait != .none or member.size_w.active() or member.size_h.active() or
        member.zoom_anim.active() or front.zoom_anim.active()) return null;
    const output = front.currentOutput() orelse return null;
    if (member.currentOutput() != output or !front.hasWindowedDecorations() or !member.hasWindowedDecorations()) return null;
    const old = front.maximize_target orelse return null;
    if (front.x != old.x or front.y != old.y) return null;
    const target = window_layout.maximizeGeometry(member, output) orelse return null;
    if (!std.meta.eql(target, old) or member.zoom() != front.zoom() or
        member.windowedTitleHeight() != front.windowedTitleHeight() or member.railWidth() != front.railWidth()) return null;
    const limits = member.sizeConstraints();
    if (target.width < limits.min_width or target.height < limits.min_height or
        (limits.max_width > 0 and target.width > limits.max_width) or
        (limits.max_height > 0 and target.height > limits.max_height)) return null;
    return target;
}

fn takeSelection(group: *TabGroup) ?Pending {
    const pending = group.pending orelse return null;
    group.pending = null;
    pending.timer.remove();
    return pending;
}

pub fn cancelSelection(group: *TabGroup) void {
    const pending = group.takeSelection() orelse return;
    const member = pending.member;
    if (!member.isMapped() or !member.minimized or member.backend != .xdg) return;
    const backend = member.backend.xdg.xdg_toplevel;
    _ = backend.setMaximized(member.maximized);
    if (pending.before.width > 0 and pending.before.height > 0)
        _ = member.requestSize(pending.before.width, pending.before.height);
    if (backend.resource.getVersion() >= 6) _ = backend.setSuspended(true);
}

fn selectionExpired(group: *TabGroup) c_int {
    group.cancelSelection();
    return 0;
}

/// Called after chrome has observed the new committed client geometry. An
/// acknowledgment alone does not make the old buffer safe to show.
pub fn selectionCommitted(member: *Toplevel) void {
    const group = member.tab_group orelse return;
    const pending = group.pending orelse return;
    if (pending.member != member or !member.configureCompleted(pending.configure)) return;
    const published = member.titlebar_tabs orelse return group.cancelSelection();
    if (!published.has(pending.tab)) return group.cancelSelection();
    const target = group.selectionGeometry(member) orelse return group.cancelSelection();
    if (!std.meta.eql(target, pending.target)) return group.cancelSelection();
    const actual = member.clientGeometry();
    if (actual.width != target.width or actual.height != target.height) return;
    const output = group.front.currentOutput() orelse return group.cancelSelection();
    _ = group.takeSelection();
    if (member.maximize_restore == null) {
        member.maximize_restore = pending.restore;
        member.maximize_from = member.tile;
    }
    bringToFrontRouted(member, output);
}

/// Shows `member` in the front's place and hides the old front behind it.
/// Called by `restore` for a hidden member, so anything that restores a
/// window (activation, the taskbar, IPC) brings it forward.
pub fn bringToFront(member: *Toplevel) void {
    bringToFrontRouted(member, null);
}

fn bringToFrontRouted(member: *Toplevel, prepared_output: ?*Output) void {
    const group = member.tab_group orelse return;
    group.cancelSelection();
    const old = group.front;
    if (old == member) return;
    group.setClosing(null);
    group.front = member;
    handOver(old, member, prepared_output);
    member.restore();
    old.minimize();
    stacking.reconcile(member.server);
    repaint(member);
}

/// Makes `to` the group's window in `from`'s place: `copyPlace`, plus the
/// layout `from` is part of. A snapped tile goes with it; an automatic tile
/// (tree leaf or scrolling column) is keyed by `workspace_order`, so the two
/// swap orders and `to` takes `from`'s leaf, as a launch placeholder hands
/// its leaf on. Its own float choice follows too: the group floats or tiles
/// as one. `from` keeps `to`'s old order: it is hidden, or leaving the group
/// as a window of its own that is laid out afresh.
fn handOver(from: *Toplevel, to: *Toplevel, prepared_output: ?*Output) void {
    if (prepared_output) |output| window_layout.showPreparedMaximized(to, output) else copyPlace(from, to);
    if (!from.in_world or !to.in_world) return;
    if (from.tile) |tile| {
        if (from.currentOutput()) |output| to.setTiledOn(output, tile);
    } else if (to.tile != null) to.dropTile();
    to.auto_float = from.auto_float;
    to.auto_float_override = from.auto_float_override;
    // Always on Top is the group's too; the new front is raised by its
    // restore, under or among the pinned windows as that says.
    const on_top = stacking.alwaysOnTop(from);
    if (stacking.alwaysOnTop(to) != on_top) to.always_on_top_override = on_top;
    stacking.publish(to);
    if (from.workspace_id == to.workspace_id) std.mem.swap(u64, &from.workspace_order, &to.workspace_order);
    // It takes `from`'s leaf, not one it may have held before it joined.
    to.auto_reinsert = null;
    to.server.world.workspaces.tiler.schedule(to.server);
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
