//! The pointer on a titlebar's tabs: clicks, the wheel, and a pressed tab
//! that is reordered, dropped on another window's strip or dragged out, by
//! Classic's rules (`toplevel/tabs.zig`, `input/tab_drop.zig`,
//! `input/window_drop.zig`). Nothing is sent before the button comes up.
const std = @import("std");
const c = @import("native_scene");
const band = @import("native_band.zig");
const title_tabs = @import("ui").widgets.title_tabs;
const landing_policy = @import("desktop_model").tab_landing;
const Tabs = @import("native_titlebar_tabs.zig");
const TabGroup = @import("native_tab_group.zig");
const dwell = @import("input/drag_hover.zig");
const ghost = @import("native_tab_ghost.zig");
const Surface = c.struct_surface;
const Seat = c.struct_seat;

/// The window whose strip has the pressed tab, by its map ID.
var pressed: u64 = 0;
/// The window whose strip shows the drop marker, by its map ID.
var marked: u64 = 0;

/// Whether the button holds a tab.
pub fn held() bool {
    return pressed != 0;
}

fn point(seat: *const Seat) [2]f64 {
    return .{ c.wl_fixed_to_double(seat.x), c.wl_fixed_to_double(seat.y) };
}

fn pressedStrip(server: *c.struct_server) ?struct { surface: *Surface, tabs: *Tabs } {
    const surface = TabGroup.find(server, pressed) orelse return null;
    return .{ .surface = surface, .tabs = Tabs.of(surface) orelse return null };
}

/// A press on a part of the strip. A left press on a tab may become a drag.
pub fn press(seat: *Seat, surface: *Surface, hit: title_tabs.Hit, code: u32) void {
    pressed = 0;
    const tabs = Tabs.of(surface) orelse return;
    if (code == 0x112) {
        if (hit == .tab) TabGroup.closeTab(surface, hit.tab);
        return;
    }
    if (code != 0x110) return;
    switch (hit) {
        .tab => |id| {
            var storage: Tabs.Storage = undefined;
            const shown = band.strip(surface, &storage) orelse return;
            if (tabs.drag.press(shown.strip, shown.layout, id, @floatCast(point(seat)[0] - @as(f64, @floatFromInt(shown.frame.x))))) pressed = surface.map_id;
        },
        .close => |id| TabGroup.closeTab(surface, id),
        .plus => tabs.newTab(),
        .previous, .next => TabGroup.stepTab(surface, hit == .next),
        .leading => {
            var storage: Tabs.Storage = undefined;
            const shown = band.strip(surface, &storage) orelse return;
            tabs.activateLeading(shown.layout.leading orelse return, shown.depth, shown.height);
        },
        .none => {},
    }
}

/// The wheel over a strip steps through its tabs. True when it was over one.
pub fn wheel(seat: *Seat, delta: f64) bool {
    if (seat.hover != null or seat.panel_hover or seat.buttons != 0 or seat.server.*.locker != null) return false;
    const at = point(seat);
    const target = band.hit(seat.server, at[0], at[1]) orelse return false;
    if (target.title == null or target.title.? != .tab) return false;
    if (delta != 0) TabGroup.stepTab(target.surface, delta > 0);
    return true;
}

/// The pointer moved. True while a tab is pressed, which then owns the motion.
pub fn motion(seat: *Seat) bool {
    if (resting.window_id != null) resting = .{};
    if (pressed == 0) return false;
    const source = pressedStrip(seat.server) orelse {
        cancel(seat.server);
        return false;
    };
    const drag = &source.tabs.drag;
    const owner = TabGroup.ownerOf(source.surface, drag.id) orelse {
        cancel(seat.server);
        return false;
    };
    var storage: Tabs.Storage = undefined;
    const shown = band.strip(source.surface, &storage) orelse return true;
    const at = point(seat);
    const x = at[0] - @as(f64, @floatFromInt(shown.frame.x));
    var changed = drag.motion(@floatCast(x), 1);
    if (owner.tabs.detachable or owner.wholeWindow()) {
        const outside = x < 0 or x >= @as(f64, @floatFromInt(shown.frame.width));
        if (drag.pointerBounds(@floatCast(at[1] - @as(f64, @floatFromInt(shown.frame.y))), @floatFromInt(shown.height), outside)) changed = true;
    }
    if (snapReorder(source.surface, shown, owner)) changed = true;
    if (changed) Tabs.changed(source.surface);
    mark(seat.server, if (drag.out) dropTarget(seat, source.surface, owner) else null);
    if (drag.out) {
        const title = for (shown.strip.tabs) |tab| {
            if (tab.id == drag.id) break tab.title;
        } else "";
        ghost.follow(owner.surface, title, shown.scale, at[0], at[1]);
    } else ghost.hide(seat.server);
    return true;
}

/// The button came up: a press that never traveled selects the tab, a
/// reorder asks the client to move it, and a tab that left its window goes
/// where it was dropped. The client commits the result.
pub fn release(seat: *Seat) void {
    if (pressed == 0) return;
    const server = seat.server;
    const found = pressedStrip(server);
    defer cancel(server);
    const source = found orelse return;
    const drag = &source.tabs.drag;
    const owner = TabGroup.ownerOf(source.surface, drag.id) orelse return;
    if (drag.out) return drop(seat, owner, dropTarget(seat, source.surface, owner));
    var storage: Tabs.Storage = undefined;
    const shown = band.strip(source.surface, &storage) orelse return;
    const from = drag.from;
    const id = drag.id;
    const dragged = drag.dragging();
    if (drag.release(shown.layout)) |move| {
        const segment = segmentAt(shown.strip, from);
        if (TabGroup.of(source.surface)) |group| reorderAcross(seat, source.surface, group, shown.strip, segment, owner, move.index) else owner.tabs.move(owner.id, move.index - segment.start);
    } else if (!dragged) TabGroup.selectTab(source.surface, id);
}

/// Ends a press without acting on it.
pub fn cancel(server: *c.struct_server) void {
    mark(server, null);
    ghost.hide(server);
    if (pressed == 0) return;
    if (TabGroup.find(server, pressed)) |surface| {
        if (Tabs.find(surface)) |tabs| tabs.drag.cancel();
        Tabs.changed(surface);
    }
    pressed = 0;
}

/// The segment holding strip index `index`: the whole strip without segments.
fn segmentAt(strip: title_tabs.Strip, index: usize) title_tabs.Segment {
    for (strip.segments) |segment| if (index >= segment.start and index < segment.start + segment.len) return segment;
    return .{ .start = 0, .len = strip.tabs.len, .owner = 0 };
}

/// Where a tab of a group's strip lands once reordered: in its own strip, in
/// another of its client's, in a window of its own that joins the group, or,
/// for a window's only tab, with its whole window.
const Landing = struct {
    index: usize,
    action: union(enum) {
        move: usize,
        drop_on: struct { into: *Tabs, index: usize },
        join: ?usize,
        window: ?usize,
    },
};

fn landing(group: *TabGroup, strip: title_tabs.Strip, own: title_tabs.Segment, owner: TabGroup.Owner, to: usize) ?Landing {
    // Among its own tabs it stays a reorder of its own strip.
    if (to >= own.start and to < own.start + own.len) return .{ .index = to, .action = .{ .move = to - own.start } };
    const drag: landing_policy.Drag = if (owner.wholeWindow())
        .{ .window = group.indexOf(owner.surface) orelse return null }
    else
        .{ .tab = owner.tabs.clientKey() };
    const plan = landing_policy.across(title_tabs, strip.segments, &group.segment_slots, strip.tabs.len, own.start, to, drag, group.members.items.len) orelse return null;
    return .{ .index = plan.index, .action = switch (plan.action) {
        .window => |index| .{ .window = index },
        .join => |index| .{ .join = index },
        .segment => |hit| blk: {
            const into = group.members.items[hit.slot];
            if (into == owner.surface) break :blk .{ .move = hit.index };
            const destination = Tabs.of(into) orelse return null;
            if (!destination.detachable) return null;
            break :blk .{ .drop_on = .{ .into = destination, .index = hit.index } };
        },
    } };
}

fn reorderAcross(seat: *Seat, shown: *Surface, group: *TabGroup, strip: title_tabs.Strip, own: title_tabs.Segment, owner: TabGroup.Owner, to: usize) void {
    const found = landing(group, strip, own, owner, to) orelse return;
    switch (found.action) {
        .move => |index| owner.tabs.move(owner.id, index),
        .drop_on => |target| _ = owner.tabs.sendDropOn(owner.id, target.into, target.index),
        .join => |index| {
            const at = point(seat);
            _ = owner.tabs.sendTearOff(owner.id, at[0], at[1], .{ .into = shown.map_id, .index = index });
        },
        .window => |index| {
            TabGroup.move(owner.surface, index);
            c.seat_activate_window(seat, owner.surface);
        },
    }
}

/// While a tab of a group's strip is reordered, the preview shows it where it
/// will land, never among another application's tabs.
fn snapReorder(surface: *Surface, shown: band.Shown, owner: TabGroup.Owner) bool {
    const group = TabGroup.of(surface) orelse return false;
    const drag = &Tabs.of(surface).?.drag;
    const before = drag.snapped;
    drag.snapped = null;
    if (drag.dragging() and !drag.out) {
        const to = drag.rawTarget(shown.layout);
        // A landing that cannot happen shows the tab back where it was.
        const index = if (landing(group, shown.strip, segmentAt(shown.strip, drag.from), owner, to)) |found| found.index else drag.from;
        if (index != to) drag.snapped = index;
    }
    return drag.snapped != before;
}

/// The strip a dragged-out tab would join, with the marker at `index`.
const Target = struct {
    surface: *Surface,
    index: usize,
    action: union(enum) {
        /// Into a strip of the tab's own client.
        tab: struct { into: *Tabs, index: usize },
        /// Another client's strip: the tab is torn off into a window that
        /// joins this one's group at this member index; null for the end.
        join: ?usize,
        /// The dragged window itself joins the group.
        window: ?usize,
    },
};

fn dropTarget(seat: *Seat, source: *Surface, owner: TabGroup.Owner) ?Target {
    const whole = owner.wholeWindow();
    if (!owner.tabs.detachable and !whole) return null;
    const at = point(seat);
    const over = band.titleAt(seat.server, at[0], at[1], null) orelse return null;
    if (over == source) return null;
    if (whole) return if (TabGroup.canJoin(over, owner.surface)) windowDropAt(over, at[0]) else null;
    const other = Tabs.of(over) orelse return null;
    if (!other.detachable) return null;
    var storage: Tabs.Storage = undefined;
    const shown = band.strip(over, &storage) orelse return null;
    // A window not in a group is one segment, its own client's.
    const alone = [1]title_tabs.Segment{.{ .start = 0, .len = shown.strip.tabs.len, .owner = other.clientKey() }};
    const segments = if (shown.strip.segments.len > 0) shown.strip.segments else &alone;
    const plan = landing_policy.boundary(title_tabs, segments, dropIndex(shown, at[0]), owner.tabs.clientKey());
    if (plan.hit) |hit| {
        const into = if (TabGroup.of(over)) |group| Tabs.of(group.members.items[group.segment_slots[hit.segment]]) orelse return null else other;
        if (!into.detachable) return null;
        return .{ .surface = over, .index = plan.index, .action = .{ .tab = .{ .into = into, .index = hit.index } } };
    }
    if (!TabGroup.canTake(over)) return null;
    return .{ .surface = over, .index = plan.index, .action = .{ .join = memberIndexAt(over, shown.strip, plan.index) } };
}

fn dropIndex(shown: band.Shown, x: f64) usize {
    return title_tabs.dropIndex(shown.layout, @floatCast(x - @as(f64, @floatFromInt(shown.frame.x))));
}

/// A whole window joins at the nearer edge of the segment under the pointer,
/// since one window's tabs never go inside another's.
fn windowDropAt(surface: *Surface, x: f64) ?Target {
    var storage: Tabs.Storage = undefined;
    const shown = band.strip(surface, &storage) orelse return null;
    const edge = title_tabs.snapToEdge(dropIndex(shown, x), shown.strip.segments, shown.strip.tabs.len);
    return .{ .surface = surface, .index = edge, .action = .{ .window = memberIndexAt(surface, shown.strip, edge) } };
}

/// The member index a window joining at segment edge `edge` takes: the slot
/// of the segment starting there, null for the end.
fn memberIndexAt(surface: *Surface, strip: title_tabs.Strip, edge: usize) ?usize {
    var index: ?usize = if (edge == 0) 0 else null;
    if (TabGroup.of(surface)) |group| for (strip.segments, 0..) |segment, i| {
        if (segment.start == edge) index = group.segment_slots[i];
    };
    return index;
}

/// Keeps the drop marker on the strip under the pointer, and only there.
fn mark(server: *c.struct_server, target: ?Target) void {
    const id = if (target) |found| found.surface.map_id else 0;
    if (marked != 0 and marked != id) setDrop(server, marked, null);
    marked = id;
    if (target) |found| setDrop(server, id, found.index);
}

fn setDrop(server: *c.struct_server, id: u64, index: ?usize) void {
    const surface = TabGroup.find(server, id) orelse return;
    const tabs = Tabs.find(surface) orelse return;
    if (tabs.drop == index) return;
    tabs.drop = index;
    Tabs.changed(surface);
}

/// A tab came up outside its window. A window's only tab takes the window
/// along: into the group of the strip under it, in front, or out of its own
/// group, under the pointer. Another tab is asked for from its client.
fn drop(seat: *Seat, owner: TabGroup.Owner, target: ?Target) void {
    const at = point(seat);
    const found = target orelse {
        if (owner.wholeWindow()) TabGroup.detachAt(owner.surface, at[0], at[1]) else _ = owner.tabs.sendTearOff(owner.id, at[0], at[1], null);
        return;
    };
    switch (found.action) {
        .tab => |into| _ = owner.tabs.sendDropOn(owner.id, into.into, into.index),
        .join => |index| _ = owner.tabs.sendTearOff(owner.id, at[0], at[1], .{ .into = found.surface.map_id, .index = index }),
        .window => |index| {
            TabGroup.join(found.surface, owner.surface, index) catch return;
            c.seat_activate_window(seat, owner.surface);
        },
    }
}

/// Where a window moved by its titlebar (or Super+drag) would join.
fn windowTarget(seat: *Seat, moved: *Surface) ?Target {
    if (Tabs.of(moved) == null) return null;
    const at = point(seat);
    const over = band.titleAt(seat.server, at[0], at[1], moved) orelse return null;
    return if (TabGroup.canTakeWindow(over, moved)) windowDropAt(over, at[0]) else null;
}

/// A move grab moved `moved`: the strip under the pointer shows the marker.
pub fn windowMoved(seat: *Seat, moved: *Surface) void {
    const target = windowTarget(seat, moved);
    mark(seat.server, target);
    fade(seat.server, if (target != null) moved else null);
}

fn fade(server: *c.struct_server, window: ?*Surface) void {
    const id = if (window) |moved| moved.map_id else 0;
    if (server.joining_window == id) return;
    server.joining_window = id;
    @import("native_repaint_origin.zig").emit(server, .seat_grab_move_to);
}

/// The move grab ended. With `apply`, over a strip, `moved` joins that
/// window's tab group in front with all its members; true then, and the move
/// needs no snapping.
pub fn windowDropped(seat: *Seat, moved: *Surface, apply: bool) bool {
    const found = if (apply) windowTarget(seat, moved) else null;
    mark(seat.server, null);
    fade(seat.server, null);
    const target = found orelse return false;
    TabGroup.joinWindow(target.surface, moved, target.action.window) catch return false;
    c.seat_activate_window(seat, moved);
    return true;
}

/// The tab a drag of files or text rests on, and the wait before it opens.
var resting: dwell.Hover = .{};
var resting_timer: ?*c.struct_wl_event_source = null;

/// Files or text were dragged: resting on a tab opens it, so they can be
/// dropped in its view (`input/drag_tab_hover.zig`).
pub fn contentDragged(seat: *Seat) void {
    const over = tabUnderDrag(seat);
    switch (resting.motion(if (over) |tab| tab.surface.map_id else null, if (over) |tab| tab.id else 0)) {
        .keep => return,
        .arm => {
            if (resting_timer == null) resting_timer = c.wl_event_loop_add_timer(c.wl_display_get_event_loop(seat.server.*.display), opened, seat);
            if (resting_timer) |timer| _ = c.wl_event_source_timer_update(timer, dwell.delay_ms);
        },
        .disarm => if (resting_timer) |timer| {
            _ = c.wl_event_source_timer_update(timer, 0);
        },
    }
    band.nestedHoverChanged(seat);
}

fn tabUnderDrag(seat: *Seat) ?struct { surface: *Surface, id: u64 } {
    if (seat.transfer == null) return null;
    const at = point(seat);
    const over = band.hit(seat.server, at[0], at[1]) orelse return null;
    const title = over.title orelse return null;
    if (title != .tab or title.tab != .tab) return null;
    return .{ .surface = over.surface, .id = title.tab.tab };
}

fn opened(data: ?*anyopaque) callconv(.c) c_int {
    const seat: *Seat = @ptrCast(@alignCast(data.?));
    const over = tabUnderDrag(seat) orelse return 0;
    if (resting.matches(over.surface.map_id, over.id)) TabGroup.selectTab(over.surface, over.id);
    return 0;
}
