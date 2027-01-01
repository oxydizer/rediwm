//! Windows of several applications shown as one window with one tab strip, by
//! Classic's rules (`TabGroup.zig`). One member, the front, is shown and
//! carries the group's place; the others are minimized and `tab_hidden`,
//! which `native_workspace.visible` leaves out of every window list. Showing
//! a hidden member brings it to the front in the front's place.
const std = @import("std");
const c = @import("native_scene");
const root = @import("root");
const ui = @import("ui");
const title_tabs = ui.widgets.title_tabs;
const policy = @import("desktop_model").tab_group;
const Tabs = @import("native_titlebar_tabs.zig");
const Surface = c.struct_surface;
const alloc = std.heap.c_allocator;
const TabGroup = @This();

/// In strip order; never fewer than two while the group exists.
members: std.ArrayList(*Surface) = .empty,
front: *Surface,
/// The front's strip, one segment per member with tabs.
segments: [max_members]title_tabs.Segment = undefined,
/// The member slot of each of `segments`: members without tabs have none.
segment_slots: [max_members]usize = undefined,
segment_icons: [max_members]title_tabs.SegmentIcon = undefined,
/// The member asked to close by `close`: when it goes, the next front is asked.
closing: ?*Surface = null,
/// A hidden member that is shown once it has a buffer of the group's size.
pending: ?Pending = null,

const Pending = struct { member: *Surface, tab: u32, serial: u32, target: c.struct_rediwm_snap, timer: *c.struct_wl_event_source };

/// Groups whose `closing` is set, so input costs nothing while none is.
var closing_groups: u32 = 0;

pub const max_members = title_tabs.max_members;
pub const Error = error{ OutOfMemory, NotJoinable, GroupFull };

pub fn of(surface: *const Surface) ?*TabGroup {
    return @ptrCast(@alignCast(surface.tab_group));
}

pub fn frontOf(raw: [*c]const Surface) callconv(.c) [*c]const Surface {
    return if (of(raw)) |group| group.front else raw;
}

/// Only windows that publish a tab strip join, and never dialogs.
fn joinable(surface: *Surface) bool {
    return surface.top != null and surface.base != null and surface.map_id != 0 and surface.tree != null and
        surface.owner == null and Tabs.of(surface) != null;
}

/// Whether `member` may join `target`'s tab group (`join` would succeed).
pub fn canJoin(target: *Surface, member: *Surface) bool {
    if (target == member or !joinable(target) or !joinable(member)) return false;
    const group = of(target) orelse return true;
    return policy.admission(group.members.items.len, of(member) == group, max_members) != .full;
}

/// Whether a window that does not exist yet could join `target`'s tab group.
pub fn canTake(target: *Surface) bool {
    if (!joinable(target)) return false;
    const group = of(target) orelse return true;
    return policy.fits(group.members.items.len, 1, max_members);
}

/// Whether `window` with every member of its group could join `target`'s.
pub fn canTakeWindow(target: *Surface, window: *Surface) bool {
    const group = of(window) orelse return canJoin(target, window);
    if (!joinable(target) or of(target) == group) return false;
    for (group.members.items) |member| if (!joinable(member)) return false;
    return policy.fits(if (of(target)) |other| other.members.items.len else 1, group.members.items.len, max_members);
}

/// `window`, or every member of its group in order, joins `target`'s group
/// from `index` on (null for the end). The caller brings it to the front.
pub fn joinWindow(target: *Surface, window: *Surface, index: ?usize) Error!void {
    const group = of(window) orelse return join(target, window, index);
    var members: [max_members]*Surface = undefined;
    const count = group.members.items.len;
    @memcpy(members[0..count], group.members.items);
    // Each join takes a member out of `group`, which dissolves on the way.
    for (members[0..count], 0..) |member, offset| try join(target, member, if (index) |at| at + offset else null);
}

pub fn indexOf(group: *const TabGroup, surface: *const Surface) ?usize {
    return std.mem.indexOfScalar(*Surface, group.members.items, @constCast(surface));
}

/// Adds `member` to `target`'s group, making one if it has none, at `index`
/// among the members (clamped; null appends), behind the front. A member of
/// the same group only moves to `index`.
pub fn join(target: *Surface, member: *Surface, index: ?usize) Error!void {
    if (target == member or !joinable(target) or !joinable(member)) return error.NotJoinable;
    if (of(target)) |group| switch (policy.admission(group.members.items.len, of(member) == group, max_members)) {
        .reorder => return move(member, index),
        .full => return error.GroupFull,
        .insert => {},
    };
    const group = of(target) orelse blk: {
        const made = try alloc.create(TabGroup);
        made.* = .{ .front = target };
        made.members.append(alloc, target) catch |err| {
            alloc.destroy(made);
            return err;
        };
        target.tab_group = made;
        break :blk made;
    };
    try group.members.ensureUnusedCapacity(alloc, 1);
    leave(member);
    policy.insert(&group.members, member, index);
    member.tab_group = group;
    const seat: ?*c.struct_seat = member.server.*.seat;
    const selected = if (seat) |live| live.selected == member else false;
    hide(member);
    c.window_take_place(member, group.front);
    c.window_refresh(member.server);
    if (selected) c.seat_activate_window(seat.?, group.front);
    Tabs.changed(group.front);
}

fn hide(member: *Surface) void {
    member.minimized = true;
    member.tab_hidden = true;
    c.popup_close_children(member);
}

/// Moves `member` to `index` among its group's members, counted without it
/// (clamped; null for the end). Its tabs move with it in the strip.
pub fn move(member: *Surface, index: ?usize) void {
    const group = of(member) orelse return;
    policy.move(&group.members, group.indexOf(member).?, index);
    Tabs.changed(group.front);
}

/// Takes `member` out of its group, as a window of its own, shown where the
/// group is. The group's place stays with the rest.
pub fn detach(member: *Surface) void {
    const group = of(member) orelse return;
    const front = group.front;
    leave(member);
    if (front != member) c.window_take_place(member, front);
    member.minimized = false;
    c.window_refresh(member.server);
    if (@as(?*c.struct_seat, member.server.*.seat)) |seat| c.seat_activate_window(seat, member);
}

/// How far into a window's titlebar the pointer holds a window that was
/// dragged out by its tab, as a torn-off tab's window opens.
pub const grab_x = 100;

/// `detach`, with the window under the pointer (`x`, `y`, layout coordinates).
pub fn detachAt(member: *Surface, x: f64, y: f64) void {
    if (of(member) == null) return;
    detach(member);
    if (member.map_id == 0) return;
    if (member.fullscreen) _ = c.window_toggle_mode(member, true);
    if (member.maximized) _ = c.window_toggle_mode(member, false);
    placeAt(member, x, y);
}

/// Puts a window's titlebar under the pointer. A tile keeps to its layout.
fn placeAt(member: *Surface, x: f64, y: f64) void {
    if (member.automatic_box.width != 0) return;
    const extent = @import("native_band.zig").restoreExtent(member);
    const half_title = @divTrunc(extent.depth + extent.header, 2);
    const left = std.math.lossyCast(i32, @round(x)) -| grab_x +| extent.depth;
    const top = std.math.lossyCast(i32, @round(y)) -| half_title +| extent.depth +| extent.header;
    c.window_put(member, left, top);
}

/// Removes `member` from its group without showing it. The next member takes
/// the front's place (the right neighbor, else the left one); a group left
/// with one window dissolves.
pub fn leave(member: *Surface) void {
    _ = remove(member);
}

/// A member unmapped or closed: it leaves, and if it was the one asked by
/// `close`, the window now in the group's place is asked next, so each
/// application's own prompt shows in front, one at a time.
pub fn unmapped(raw: [*c]Surface) callconv(.c) void {
    const member: *Surface = raw;
    const group = of(member) orelse return;
    const was_asked = group.closing == member;
    const next = remove(member) orelse return;
    if (!was_asked) return;
    if (of(next)) |rest| rest.setClosing(next);
    c.window_send_close(next);
}

/// Asks every member to close, the front first and each next one when the one
/// before it has gone. It goes on only while nobody answers: a key or button
/// press for the asked member or its dialogs, switching the front, or the
/// member leaving the group stops it, and the rest stay open.
pub fn closeWindow(raw: [*c]Surface) callconv(.c) bool {
    const group = of(raw) orelse return false;
    const front = group.front;
    group.setClosing(front);
    c.window_send_close(front);
    return true;
}

fn setClosing(group: *TabGroup, asked: ?*Surface) void {
    if (group.closing == null and asked != null) closing_groups += 1;
    if (group.closing != null and asked == null) closing_groups -= 1;
    group.closing = asked;
}

/// The user pressed a key or button for `surface`. If it, or the window it is
/// a dialog of, was asked to close, the user is answering it: whatever the
/// answer, the rest of its group stays open.
pub fn noteInput(surface: ?*Surface) void {
    if (closing_groups == 0) return;
    var current: ?*Surface = if (surface) |pressed| pressed.root else null;
    while (current) |window| : (current = window.owner) {
        if (of(window)) |group| if (group.closing == window) group.setClosing(null);
    }
}

/// `leave`; returns the window in the group's place afterwards (the front, or
/// the last window of a group that dissolved), null if `member` was in none.
fn remove(member: *Surface) ?*Surface {
    const group = of(member) orelse return null;
    const index = group.indexOf(member).?;
    group.cancelSelection();
    _ = group.members.orderedRemove(index);
    member.tab_group = null;
    member.tab_hidden = false;
    if (group.closing == member) group.setClosing(null);
    if (group.front == member) {
        const next = group.members.items[policy.successor(index, group.members.items.len)];
        group.front = next;
        // A minimized group stays minimized.
        takeOver(member, next, member.minimized);
    }
    if (group.members.items.len > 1) {
        Tabs.changed(group.front);
        return group.front;
    }
    const last = group.members.items[0];
    last.tab_group = null;
    last.tab_hidden = false;
    group.setClosing(null);
    group.members.deinit(alloc);
    alloc.destroy(group);
    Tabs.changed(last);
    c.desktop_windows_changed(last.server);
    return last;
}

/// Shows `member` in the front's place and hides the old front behind it.
pub fn bringToFront(member: *Surface) void {
    const group = of(member) orelse return;
    group.cancelSelection();
    const old = group.front;
    if (old == member) return;
    group.setClosing(null);
    group.front = member;
    // Even a minimized group comes back with the member it is asked for.
    takeOver(old, member, false);
    hide(old);
    c.window_refresh(member.server);
    Tabs.changed(member);
}

/// A tab chosen from a maximized group's strip waits, for up to 600 ms, until
/// its window has drawn itself at the group's size, so no frame shows it at
/// its old one. False if there is nothing to wait for.
fn deferSelection(member: *Surface, tab: u32) bool {
    const group = of(member) orelse return false;
    if (!group.canWait(member)) return false;
    const front = group.front;
    const target = c.window_bounds(front);
    const size = c.window_bounds(member);
    if (size.width == target.width and size.height == target.height) return false;
    const timer = c.wl_event_loop_add_timer(c.wl_display_get_event_loop(member.server.*.display), selectionExpired, group) orelse return false;
    if (c.wl_event_source_timer_update(timer, 600) != 0) {
        _ = c.wl_event_source_remove(timer);
        return false;
    }
    // Whatever mode a hidden member is in, it takes the front's when shown.
    c.window_take_place(member, front);
    group.pending = .{ .member = member, .tab = tab, .serial = member.debug_configure_serial, .target = target, .timer = timer };
    return true;
}

fn canWait(group: *TabGroup, member: *Surface) bool {
    const front = group.front;
    const server: *c.struct_server = member.server;
    if (member == front or front.minimized or !front.maximized or front.fullscreen or server.focused_window != front.map_id) return false;
    const band = @import("native_band.zig");
    if (!std.meta.eql(band.restoreExtent(front), band.restoreExtent(member))) return false;
    const size = c.window_bounds(front);
    const limits = member.window.limits;
    return size.width >= limits.min_width and size.height >= limits.min_height and
        (limits.max_width == 0 or size.width <= limits.max_width) and
        (limits.max_height == 0 or size.height <= limits.max_height);
}

fn cancelSelection(group: *TabGroup) void {
    const pending = group.pending orelse return;
    group.pending = null;
    _ = c.wl_event_source_remove(pending.timer);
}

fn selectionExpired(data: ?*anyopaque) callconv(.c) c_int {
    const group: *TabGroup = @ptrCast(@alignCast(data.?));
    group.cancelSelection();
    return 0;
}

/// A hidden member has drawn. Acknowledging the size is not enough: only a
/// buffer of that size is shown.
pub fn committed(raw: [*c]Surface) callconv(.c) void {
    const member: *Surface = raw;
    const group = of(member) orelse return;
    const pending = group.pending orelse return;
    if (pending.member != member or @as(i32, @bitCast(member.debug_applied_ack_serial -% pending.serial)) < 0) return;
    const now = c.window_bounds(group.front);
    if (!group.canWait(member) or !std.meta.eql(now, pending.target) or
        !(Tabs.of(member) orelse return group.cancelSelection()).tabs.has(pending.tab)) return group.cancelSelection();
    const size = c.window_bounds(member);
    if (size.width != now.width or size.height != now.height) return;
    group.cancelSelection();
    c.seat_activate_window(member.server.*.seat orelse return, member);
}

/// A hidden window is activated: from a list, over IPC, by its application or
/// for a dialog of its own.
pub fn show(raw: [*c]Surface) callconv(.c) void {
    bringToFront(raw);
}

/// Makes `to` the group's window in `from`'s place: its position and layout,
/// its leaf in the automatic layout, its float choice, Always on Top and its
/// place in the stack, and the selection.
fn takeOver(from: *Surface, to: *Surface, minimized: bool) void {
    const server = to.server;
    c.window_take_place(to, from);
    std.mem.swap(u64, &from.tile_key, &to.tile_key);
    to.tab_hidden = false;
    to.minimized = minimized;
    // Of a group that Show Desktop has hidden the next one is hidden too.
    to.desktop_hidden = from.desktop_hidden;
    from.desktop_hidden = false;
    const on_top = c.window_always_on_top(from);
    if (c.window_always_on_top(to) != on_top) to.always_on_top = if (on_top) 1 else -1;
    if (Tabs.find(to)) |tabs| tabs.syncAlwaysOnTop();
    c.rediwm_node_place_above(&to.tree.*.node, &from.tree.*.node);
    c.window_refresh(server);
    const seat: *c.struct_seat = server.*.seat orelse return;
    if (!minimized and (seat.selected == from or (seat.selected != null and c.window_owner(seat.selected) == from))) c.seat_activate_window(seat, to);
}

/// Always on Top is the group's: every member's menu hears of a change.
pub fn onTopChanged(raw: [*c]Surface) callconv(.c) void {
    const surface: *Surface = raw;
    const group = of(surface) orelse {
        if (Tabs.find(surface)) |tabs| tabs.syncAlwaysOnTop();
        return;
    };
    const on_top = c.window_always_on_top(surface);
    for (group.members.items) |member| {
        if (c.window_always_on_top(member) != on_top) member.always_on_top = if (on_top) 1 else -1;
        if (Tabs.find(member)) |tabs| tabs.syncAlwaysOnTop();
    }
}

var pending_join: ?struct { id: u64, join: Tabs.Join } = null;

/// Places a window that a torn-off tab opened. False for any other window.
pub fn place(raw: [*c]Surface) callconv(.c) bool {
    const surface: *Surface = raw;
    const wanted = Tabs.takePlacement(surface) orelse return false;
    if (wanted.join) |target| pending_join = .{ .id = surface.map_id, .join = target };
    placeAt(surface, wanted.x, wanted.y);
    return true;
}

/// A window has mapped. One torn off onto another client's strip joins that
/// window's group in front, before any frame shows it on its own. If that
/// window has gone or cannot take it, it stays under the pointer.
pub fn mapped(raw: [*c]Surface) callconv(.c) void {
    const surface: *Surface = raw;
    const wanted = pending_join orelse return;
    if (wanted.id != surface.map_id) return;
    pending_join = null;
    const target = find(surface.server, wanted.join.into) orelse return;
    if (!canJoin(target, surface)) return;
    join(target, surface, wanted.join.index) catch return;
    c.seat_activate_window(surface.server.*.seat orelse return bringToFront(surface), surface);
}

pub fn find(server: *c.struct_server, id: u64) ?*Surface {
    var surfaces = @import("native_resource.zig").Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| if (id != 0 and surface.map_id == id) return surface;
    return null;
}

/// Every member's tabs in group order, one segment each; `shown` is the window
/// whose titlebar shows them (the front). Returns the selected tab's index.
pub fn fill(group: *TabGroup, shown: *Surface, storage: *Tabs.Storage, strip: *title_tabs.Strip, icon_pixels: i32) usize {
    var count: usize = 0;
    var selected: usize = 0;
    var segments: usize = 0;
    for (group.members.items, 0..) |member, slot| {
        const published = Tabs.of(member) orelse continue;
        const filled = published.tabs.fillMember(storage[count..], @intCast(slot), member == shown);
        if (filled.count == 0) continue;
        if (member == shown) selected = count + filled.selected;
        group.segments[segments] = .{ .start = count, .len = filled.count, .owner = published.clientKey() };
        group.segment_slots[segments] = slot;
        segments += 1;
        count += filled.count;
    }
    strip.tabs = storage[0..count];
    strip.segments = group.segments[0..segments];
    strip.segment_icons = group.icons(segments, icon_pixels);
    strip.leading = if (Tabs.of(shown)) |published| published.tabs.leading else false;
    return selected;
}

/// Each segment's app icon when the strip mixes clients; none when every
/// segment is one client's, which then looks like any window of that client.
fn icons(group: *TabGroup, segments: usize, pixels: i32) []const title_tabs.SegmentIcon {
    if (comptime !@hasDecl(root, "Host")) return &.{};
    if (segments < 2) return &.{};
    for (group.segments[1..segments]) |segment| {
        if (segment.owner != group.segments[0].owner) break;
    } else return &.{};
    for (group.segment_slots[0..segments], group.segment_icons[0..segments]) |slot, *icon| {
        icon.* = if (@import("native_titlebar.zig").icon(group.members.items[slot], pixels)) |found|
            .{ .image = .{ .id = found.id, .image = .{ .pixels = found.pixels, .width = found.size, .height = found.size } } }
        else
            .generic;
    }
    return group.segment_icons[0..segments];
}

/// A tab of the strip a window shows: the window whose client published it
/// (a member of its tab group, or the window itself) and the client's id.
pub const Owner = struct {
    surface: *Surface,
    tabs: *Tabs,
    id: u32,

    /// Its window's only tab: dragging it moves the whole window. The
    /// compositor does that alone, so the client need not be detachable.
    pub fn wholeWindow(owner: Owner) bool {
        return owner.tabs.tabs.items.items.len == 1;
    }
};

/// Who owns strip tab `id`; null for a tab that is gone.
pub fn ownerOf(surface: *Surface, id: u64) ?Owner {
    const slot = title_tabs.memberSlot(id);
    const member = if (of(surface)) |group|
        (if (slot < group.members.items.len) group.members.items[slot] else return null)
    else if (slot == 0) surface else return null;
    const tabs = Tabs.of(member) orelse return null;
    const client_id = title_tabs.clientTabId(id);
    return if (tabs.tabs.has(client_id)) .{ .surface = member, .tabs = tabs, .id = client_id } else null;
}

/// Shows strip tab `id`: brings its window to the front of the group if it is
/// behind, and asks its client to select it.
pub fn selectTab(surface: *Surface, id: u64) void {
    const owner = ownerOf(surface, id) orelse return;
    if (of(surface)) |group| group.cancelSelection();
    if (owner.surface.tab_hidden and !deferSelection(owner.surface, owner.id))
        c.seat_activate_window(surface.server.*.seat orelse return, owner.surface);
    owner.tabs.select(owner.id);
}

pub fn closeTab(surface: *Surface, id: u64) void {
    const owner = ownerOf(surface, id) orelse return;
    owner.tabs.close(owner.id);
}

/// Selects the neighboring tab, wrapping around. In a tab group the step
/// crosses into the next member's tabs.
pub fn stepTab(surface: *Surface, forward: bool) void {
    const group = of(surface) orelse {
        if (Tabs.of(surface)) |tabs| tabs.step(forward);
        return;
    };
    var storage: Tabs.Storage = undefined;
    var strip: title_tabs.Strip = .{};
    _ = group.fill(group.front, &storage, &strip, 0);
    const next = policy.step(strip.tabs, forward) orelse return;
    selectTab(group.front, strip.tabs[next].id);
}

/// What Ctrl+Tab does for the focused window, when its application asked for
/// the key: the compositor steps into the next member of the group, or the
/// application gets it. Null where it is any other key's.
pub fn cycleKey(server: *c.struct_server, forward: bool) ?enum { step, client } {
    const seat: *c.struct_seat = server.seat orelse return null;
    const focused: *Surface = seat.focus orelse return null;
    const window: *Surface = focused.root orelse return null;
    const tabs = Tabs.of(window) orelse return null;
    if (!tabs.cycle_shortcut) return null;
    return if (cycleLeavesSegment(window, forward)) .step else .client;
}

/// Whether Ctrl+Tab in direction `forward` leaves the selected tab's segment:
/// the client would wrap within its own tabs, so the compositor steps into
/// the next member instead.
fn cycleLeavesSegment(surface: *Surface, forward: bool) bool {
    if (of(surface) == null) return false;
    const tabs = Tabs.of(surface) orelse return false;
    return policy.leavesSegment(tabs.tabs.items.items, forward, tabs.tabs.selected);
}
