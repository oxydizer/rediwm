//! Toplevel tab strip.

const std = @import("std");
const Toplevel = @import("../Toplevel.zig");
const geometry = @import("../geometry.zig");
const nowMs = Toplevel.nowMs;

const chrome_tabs = @import("../chrome_tabs.zig");
const max_tabs = @import("ui").tab_strip.max_tabs;
const title_tabs = @import("ui").widgets.title_tabs;
const TabGroup = @import("../TabGroup.zig");
const TitlebarTabs = @import("../TitlebarTabs.zig");

/// Whether the window has a strip: its client has published tabs
/// (rediwm_titlebar_tabs_v1).
pub fn hasTabStrip(toplevel: *const Toplevel) bool {
    const published = toplevel.titlebar_tabs orelse return false;
    return published.active();
}

/// `storage` may be null for a window without a strip, which has no tabs.
pub fn tabStrip(toplevel: *Toplevel, storage: ?*[max_tabs]chrome_tabs.Tab) chrome_tabs.Strip {
    const metrics = toplevel.chromeMetrics();
    var strip: chrome_tabs.Strip = .{
        .rail = if (toplevel.hasRail()) toplevel.railLayout() else null,
        .first = toplevel.tab_first,
        .hover = toplevel.tab_hover,
        .drag = toplevel.tab_drag,
        .drop_index = toplevel.tab_drop,
        // With border controls the titlebar has no buttons to keep room for.
        .controls = !@import("../chrome.zig").border_controls,
    };
    const tabs = storage orelse {
        toplevel.tab_first = 0;
        return strip;
    };
    strip.controls = !toplevel.verticalChrome();
    const selected = fillTabs(toplevel, tabs, &strip);
    const geom = chrome_tabs.geometry(toplevel.chrome_width - toplevel.controlInsets().right, metrics.density, strip);
    if (selected < strip.first) strip.first = selected;
    if (selected >= strip.first + geom.count) strip.first = selected + 1 -| geom.count;
    toplevel.tab_first = strip.first;
    return strip;
}

/// The strip's tabs into `storage`; returns the index of the tab the client
/// published as selected.
fn fillTabs(toplevel: *Toplevel, storage: *[max_tabs]chrome_tabs.Tab, strip: *chrome_tabs.Strip) usize {
    if (toplevel.tab_group) |group| return fillGroup(group, toplevel, storage, strip);
    if (toplevel.titlebar_tabs) |published| if (published.active()) return published.fill(storage, strip);
    strip.tabs = storage[0..0];
    return 0;
}

/// Every member's tabs in group order, one segment each; `shown` is the
/// window whose titlebar shows them (the front).
fn fillGroup(group: *TabGroup, shown: *Toplevel, storage: *[max_tabs]chrome_tabs.Tab, strip: *chrome_tabs.Strip) usize {
    var count: usize = 0;
    var selected: usize = 0;
    var segments: usize = 0;
    for (group.members.items, 0..) |member, slot| {
        const published = member.titlebar_tabs orelse continue;
        if (!published.active()) continue;
        const filled = published.fillMember(storage[count..], @intCast(slot), member == shown);
        if (filled.count == 0) continue;
        if (member == shown) selected = count + filled.selected;
        group.segments[segments] = .{ .start = count, .len = filled.count, .owner = published.clientKey() };
        group.segment_slots[segments] = slot;
        segments += 1;
        count += filled.count;
    }
    strip.tabs = storage[0..count];
    strip.segments = group.segments[0..segments];
    strip.segment_icons = segmentIcons(group, shown, segments);
    strip.leading = if (shown.titlebar_tabs) |published| published.leading else false;
    return selected;
}

/// Each segment's app icon, from its window's app id, when the strip mixes
/// clients; none when every segment is one client's, which then looks like
/// any window of that client.
fn segmentIcons(group: *TabGroup, shown: *Toplevel, segments: usize) []const title_tabs.SegmentIcon {
    if (segments < 2) return &.{};
    const owner = group.segments[0].owner;
    for (group.segments[1..segments]) |segment| {
        if (segment.owner != owner) break;
    } else return &.{};
    // The size of the titlebar icon, so the lookup shares its cache entry.
    const side = geometry.devicePixels(shown.chromeMetrics().iconSize(), shown.render_scale);
    for (group.segment_slots[0..segments], group.segment_icons[0..segments]) |slot, *icon| {
        icon.* = switch (shown.server.iconLookup(group.members.items[slot].appId(), side)) {
            .ready => |entry| .{ .image = .{ .id = entry.id, .image = .{ .pixels = entry.pixels, .width = entry.size, .height = entry.size } } },
            .pending => .none,
            .missing => .generic,
        };
    }
    return group.segment_icons[0..segments];
}

/// A tab of the strip a window shows: the window whose client published it
/// (another member of its tab group, or the window itself) and the client's
/// id for it.
pub const TabOwner = struct { toplevel: *Toplevel, published: *TitlebarTabs, id: u64 };

/// The tab is its window's only one: dragging it moves the whole window into
/// another window's tab group, or out of its own (`tabDetach`). The compositor
/// does that alone, so the client need not be detachable.
pub fn draggedWholeWindow(owner: TabOwner) bool {
    return owner.published.items.items.len == 1;
}

/// Who owns strip tab `id`; null for a tab that is gone.
pub fn tabOwner(toplevel: *Toplevel, id: u64) ?TabOwner {
    const group = toplevel.tab_group orelse {
        const published = toplevel.titlebar_tabs orelse return null;
        if (!published.has(id)) return null;
        return .{ .toplevel = toplevel, .published = published, .id = id };
    };
    const slot = title_tabs.memberSlot(id);
    if (slot >= group.members.items.len) return null;
    const member = group.members.items[slot];
    const published = member.titlebar_tabs orelse return null;
    const client_id = title_tabs.clientTabId(id);
    if (!published.has(client_id)) return null;
    return .{ .toplevel = member, .published = published, .id = client_id };
}

/// Shows strip tab `id`: brings its window to the front of the group if it
/// is behind, and asks its client to select it.
pub fn selectTab(toplevel: *Toplevel, id: u64) void {
    const owner = tabOwner(toplevel, id) orelse return;
    if (toplevel.tab_group) |group| group.cancelSelection();
    if (TabGroup.hidden(owner.toplevel)) {
        if (TabGroup.deferSelection(owner.toplevel, owner.id)) {
            if (owner.published.selectedId() != owner.id) owner.published.sendSelect(owner.id);
            return;
        }
        TabGroup.bringToFront(owner.toplevel);
    }
    if (owner.published.selectedId() != owner.id) owner.published.sendSelect(owner.id);
}

pub fn closeTab(toplevel: *Toplevel, id: u64) void {
    const owner = tabOwner(toplevel, id) orelse return;
    owner.published.sendClose(owner.id);
}

/// The segment holding strip index `index`: the whole strip without segments.
fn segmentAt(strip: chrome_tabs.Strip, index: usize) title_tabs.Segment {
    for (strip.segments) |segment| {
        if (index >= segment.start and index < segment.start + segment.len) return segment;
    }
    return .{ .start = 0, .len = strip.tabs.len, .owner = 0 };
}

pub fn tabAt(toplevel: *Toplevel, x: f64, y: f64) chrome_tabs.Hit {
    if (!toplevel.hasServerDecorations() or !toplevel.hasTabStrip()) return .none;
    var storage: [max_tabs]chrome_tabs.Tab = undefined;
    if (toplevel.rail.flyHit(x, y)) |hit| return hit;
    return chrome_tabs.hit(toplevel.chrome_width - toplevel.controlInsets().right, toplevel.chromeDensity(), toplevel.tabStrip(&storage), x, y);
}

pub fn hoverTab(toplevel: *Toplevel, x: f64, y: f64) void {
    const hit = toplevel.tabAt(x, y);
    const menu_icon = toplevel.verticalChrome() and
        (toplevel.iconAt(x, y) or (toplevel.rail.parked and toplevel.railLayout().icon().contains(x, y)));
    const next = chrome_tabs.key(if (menu_icon) .leading else hit);
    const changed = next != toplevel.tab_hover;
    toplevel.tab_hover = next;
    if (@import("rail.zig").hover(toplevel, x, y, hit) or !changed) return;
    toplevel.syncChrome(false, nowMs()) catch {};
}

/// Selects the neighbouring tab, wrapping around. In a tab group the step
/// crosses into the next member's tabs.
pub fn stepTab(toplevel: *Toplevel, forward: bool) void {
    if (toplevel.tab_group != null) {
        var storage: [max_tabs]chrome_tabs.Tab = undefined;
        const strip = toplevel.tabStrip(&storage);
        const count = strip.tabs.len;
        if (count < 2) return;
        const current = for (strip.tabs, 0..) |tab, i| {
            if (tab.active) break i;
        } else return;
        const next = if (forward) (current + 1) % count else (current + count - 1) % count;
        return selectTab(toplevel, strip.tabs[next].id);
    }
    if (toplevel.titlebar_tabs) |published| if (published.active()) published.step(forward);
}

/// Whether Ctrl+Tab in direction `forward` leaves the selected tab's segment:
/// the client would wrap within its own tabs, so the compositor steps into the
/// next member instead.
pub fn tabCycleLeavesSegment(toplevel: *Toplevel, forward: bool) bool {
    const group = toplevel.tab_group orelse return false;
    if (group.members.items.len < 2) return false;
    const published = toplevel.titlebar_tabs orelse return false;
    const items = published.items.items;
    if (items.len == 0) return true;
    const edge = if (forward) items[items.len - 1] else items[0];
    return edge.id == published.selectedId();
}

/// A left press on a tab of a published strip. Whether it is a click or a
/// reorder depends on where the pointer goes, so nothing is sent yet:
/// `tabRelease` does. `lx` is the pointer's x in the frame's coordinates.
/// False when the press is not on such a tab, and nothing is tracked.
pub fn tabPress(toplevel: *Toplevel, sx: f64, sy: f64, lx: f64) bool {
    if (!toplevel.hasTabStrip()) return false;
    const id = switch (toplevel.tabAt(sx, sy)) {
        .tab => |id| id,
        else => return false,
    };
    var storage: [max_tabs]chrome_tabs.Tab = undefined;
    const strip = toplevel.tabStrip(&storage);
    const layout = chrome_tabs.geometry(toplevel.chrome_width - toplevel.controlInsets().right, toplevel.chromeDensity(), strip);
    return toplevel.tab_drag.press(strip, layout, id, @floatCast(if (layout.vertical) sy else lx));
}

/// The pointer moved while a tab is pressed; true once that is a reorder. A
/// strip that changed under the press (the tab is gone, or the strip) ends it.
/// `ly` is the pointer's y in the frame's coordinates: far from the strip, a
/// drag of a detachable tab turns into one that leaves the window.
pub fn tabMotion(toplevel: *Toplevel, lx: f64, ly: f64) bool {
    if (!toplevel.tab_drag.pressed()) return false;
    const owner = tabOwner(toplevel, toplevel.tab_drag.id);
    if (owner == null) {
        const was_dragging = toplevel.tab_drag.dragging();
        toplevel.tab_drag.cancel();
        if (was_dragging) toplevel.syncChrome(false, nowMs()) catch {};
        return false;
    }
    const vertical = toplevel.sideTabs();
    var changed = toplevel.tab_drag.motion(@floatCast(if (vertical) ly else lx), toplevel.chromeDensity());
    if (owner.?.published.detachable or draggedWholeWindow(owner.?)) {
        const band: f32 = @floatFromInt(if (vertical) toplevel.railLayout().width else toplevel.titlebarHeight());
        const width: f64 = @floatFromInt(toplevel.chrome_width);
        const outside_x = if (vertical) ly < 0 or ly >= @as(f64, @floatFromInt(toplevel.chrome_height)) else lx < 0 or lx >= width;
        if (toplevel.tab_drag.pointerBounds(@floatCast(if (vertical) lx - @as(f64, @floatFromInt(toplevel.railLayout().x)) else ly), band, outside_x)) changed = true;
    }
    if (snapReorder(toplevel, owner.?)) changed = true;
    if (changed) toplevel.syncChrome(false, nowMs()) catch {};
    return toplevel.tab_drag.dragging();
}

/// The button came up: a press that never travelled selects the tab, a
/// reorder that ended elsewhere asks the client to move it. In a tab group a
/// reorder that ends among another member's tabs goes where a drop from
/// outside would (`reorderAcross`). The client commits the result; until
/// then the strip shows the old order.
pub fn tabRelease(toplevel: *Toplevel) void {
    if (!toplevel.tab_drag.pressed()) return;
    const id = toplevel.tab_drag.id;
    const dragged = toplevel.tab_drag.dragging();
    if (tabOwner(toplevel, id)) |owner| {
        var storage: [max_tabs]chrome_tabs.Tab = undefined;
        const strip = toplevel.tabStrip(&storage);
        const layout = chrome_tabs.geometry(toplevel.chrome_width - toplevel.controlInsets().right, toplevel.chromeDensity(), strip);
        const from = toplevel.tab_drag.from;
        if (toplevel.tab_drag.release(layout)) |move| {
            const segment = segmentAt(strip, from);
            if (toplevel.tab_group) |group| {
                reorderAcross(toplevel, group, strip, segment, owner, move.index);
            } else owner.published.sendMove(owner.id, move.index - segment.start);
        } else if (!dragged) selectTab(toplevel, id);
    }
    toplevel.tab_drag.cancel();
    if (dragged) toplevel.syncChrome(false, nowMs()) catch {};
}

/// Where a tab of a group's strip, reordered to `to` (its index once moved:
/// counted in the strip without it), lands. Among its own segment `own`'s
/// tabs it is a reorder of its own strip; outside, it goes where a drop from
/// outside the window would. A window's only tab moves its
/// whole window to the nearer segment edge (`.window`, the member index
/// counted without it, as `TabGroup.move` counts); another tab, touching a
/// segment of its own client, moves into that window's strip (`.move` within
/// its own, `.drop_on` into another), and otherwise its client tears it off
/// into a window that joins the group at the nearer edge (`.join`, a member
/// index). `index` is where the tab shows (the preview) or lands.
const Landing = struct {
    index: usize,
    action: union(enum) {
        move: usize,
        drop_on: struct { into: *Toplevel, index: usize },
        join: ?usize,
        window: ?usize,
    },
};

fn landing(group: *TabGroup, strip: chrome_tabs.Strip, own: title_tabs.Segment, owner: TabOwner, to: usize) ?Landing {
    // Among its own tabs it stays a reorder of its own strip.
    if (to >= own.start and to < own.start + own.len) return .{ .index = to, .action = .{ .move = to - own.start } };
    const whole = draggedWholeWindow(owner);
    // The strip without the dragged tab, which is where `to` counts.
    var rest: [TabGroup.max_members]title_tabs.Segment = undefined;
    var slots: [TabGroup.max_members]usize = undefined;
    var count: usize = 0;
    var shift: usize = 0;
    for (strip.segments, group.segment_slots[0..strip.segments.len]) |segment, slot| {
        if (segment.start == own.start) {
            shift = 1;
            if (whole) continue;
            rest[count] = .{ .start = segment.start, .len = segment.len - 1, .owner = segment.owner };
        } else rest[count] = .{ .start = segment.start - shift, .len = segment.len, .owner = segment.owner };
        slots[count] = slot;
        count += 1;
    }
    const segments = rest[0..count];
    if (whole) {
        const edge = title_tabs.snapToEdge(to, segments, strip.tabs.len - 1);
        const own_slot = group.indexOf(owner.toplevel) orelse return null;
        var index: ?usize = null;
        for (segments, slots[0..count]) |segment, slot| {
            if (segment.start == edge) index = if (slot > own_slot) slot - 1 else slot;
        }
        return .{ .index = edge, .action = .{ .window = index } };
    }
    const key = owner.published.clientKey();
    const snapped = title_tabs.snapToBoundary(to, segments, key);
    for (segments, slots[0..count]) |segment, slot| {
        if (segment.owner != key or snapped < segment.start or snapped > segment.start + segment.len) continue;
        const into = group.members.items[slot];
        if (into == owner.toplevel) return .{ .index = snapped, .action = .{ .move = snapped - segment.start } };
        const destination = into.titlebar_tabs orelse return null;
        if (!destination.detachable) return null;
        return .{ .index = snapped, .action = .{ .drop_on = .{ .into = into, .index = snapped - segment.start } } };
    }
    if (group.members.items.len >= TabGroup.max_members) return null;
    var index: ?usize = null;
    for (segments, slots[0..count]) |segment, slot| {
        if (segment.start == snapped) index = slot;
    }
    return .{ .index = snapped, .action = .{ .join = index } };
}

/// Carries out a reorder in a group's strip (`landing`).
fn reorderAcross(toplevel: *Toplevel, group: *TabGroup, strip: chrome_tabs.Strip, own: title_tabs.Segment, owner: TabOwner, to: usize) void {
    const found = landing(group, strip, own, owner, to) orelse return;
    switch (found.action) {
        .move => |index| owner.published.sendMove(owner.id, index),
        .drop_on => |drop| if (drop.into.titlebar_tabs) |destination| {
            _ = owner.published.sendDropOn(owner.id, destination, drop.index);
        },
        .join => |index| {
            const cursor = toplevel.server.input.cursor;
            _ = owner.published.sendTearOff(&toplevel.server.shell.titlebar_tabs, owner.id, cursor.x, cursor.y, .{ .into = toplevel.id, .index = index });
        },
        .window => |index| {
            TabGroup.move(owner.toplevel, index);
            TabGroup.bringToFront(owner.toplevel);
        },
    }
}

/// While a tab of a group's strip is reordered, the preview shows it where
/// it will land (`landing`), never among another application's tabs.
fn snapReorder(toplevel: *Toplevel, owner: TabOwner) bool {
    const group = toplevel.tab_group orelse return false;
    const before = toplevel.tab_drag.snapped;
    toplevel.tab_drag.snapped = null;
    if (toplevel.tab_drag.dragging() and !toplevel.tab_drag.out) {
        var storage: [max_tabs]chrome_tabs.Tab = undefined;
        const strip = toplevel.tabStrip(&storage);
        const layout = chrome_tabs.geometry(toplevel.chrome_width - toplevel.controlInsets().right, toplevel.chromeDensity(), strip);
        const own = segmentAt(strip, toplevel.tab_drag.from);
        const to = toplevel.tab_drag.rawTarget(layout);
        // A landing that cannot happen shows the tab back where it was.
        const index = if (landing(group, strip, own, owner, to)) |found| found.index else toplevel.tab_drag.from;
        if (index != to) toplevel.tab_drag.snapped = index;
    }
    return toplevel.tab_drag.snapped != before;
}

/// The leading button was pressed: tell the client where it is, in its
/// surface's coordinates, so a menu can open under it.
pub fn activateLeading(toplevel: *Toplevel) void {
    const published = toplevel.titlebar_tabs orelse return;
    var storage: [max_tabs]chrome_tabs.Tab = undefined;
    const strip = toplevel.tabStrip(&storage);
    const layout = chrome_tabs.geometry(toplevel.chrome_width - toplevel.controlInsets().right, toplevel.chromeDensity(), strip);
    const leading = layout.leading orelse return;
    published.sendLeadingActivated(leading.x, leading.y, leading.w, leading.h, toplevel.clientLeft(), toplevel.titlebarHeight());
}

/// The strip a dragged-out tab would join, shown by `toplevel` with the
/// marker at `index` among its tabs:
/// * `.tab`: a strip of the tab's own client, `into` (the shown window or a
///   member of its tab group), at `tab_index` among its tabs; asked for with
///   `drop_on`.
/// * `.join`: another client's strip; the client tears the tab off and its
///   new window joins `toplevel`'s tab group (`TitlebarTabs.Join`).
/// * `.window`: for a window's only tab, any window's strip, whose tab group
///   the dragged window itself joins.
pub const DropTarget = struct {
    toplevel: *Toplevel,
    index: usize,
    kind: enum { tab, join, window } = .tab,
    /// `.tab`: the window whose strip takes the tab.
    into: ?*Toplevel = null,
    tab_index: usize = 0,
    /// `.join`, `.window`: where the joining window goes among the group's
    /// members; null for the end.
    member_index: ?usize = null,
};

/// Where a tab dropped at `sx` (frame coordinates) would go in this window's
/// strip; null when it has none.
pub fn tabDropIndex(toplevel: *Toplevel, sx: f64) ?usize {
    const published = toplevel.titlebar_tabs orelse return null;
    if (!published.active()) return null;
    var storage: [max_tabs]chrome_tabs.Tab = undefined;
    const strip = toplevel.tabStrip(&storage);
    const layout = chrome_tabs.geometry(toplevel.chrome_width - toplevel.controlInsets().right, toplevel.chromeDensity(), strip);
    return @import("ui").widgets.title_tabs.dropIndex(layout, @floatCast(sx));
}

/// Where a whole window dropped at `along` (frame coordinates, along the
/// strip) would join this window's tab group: the nearer edge of the segment
/// under the pointer, since one window's tabs never go inside another's.
pub fn windowDropAt(toplevel: *Toplevel, along: f64) ?DropTarget {
    const index = toplevel.tabDropIndex(along) orelse return null;
    var storage: [max_tabs]chrome_tabs.Tab = undefined;
    const strip = toplevel.tabStrip(&storage);
    const snapped = title_tabs.snapToEdge(index, strip.segments, strip.tabs.len);
    return .{ .toplevel = toplevel, .index = snapped, .kind = .window, .member_index = memberIndexAt(toplevel, strip, snapped) };
}

/// The member index a window joining at segment edge `edge` of `toplevel`'s
/// strip takes: the slot of the segment starting there, null for the end.
fn memberIndexAt(toplevel: *Toplevel, strip: chrome_tabs.Strip, edge: usize) ?usize {
    var member_index: ?usize = if (edge == 0) 0 else null;
    if (toplevel.tab_group) |group| for (strip.segments, 0..) |segment, i| {
        if (segment.start == edge) member_index = group.segment_slots[i];
    };
    return member_index;
}

/// Where one tab of `own` (a strip with other tabs too) dropped at `along`
/// (frame coordinates, along the strip) would go in this window's strip.
/// The marker snaps out of other clients' segments
/// (`title_tabs.snapToBoundary`). Touching a segment of the tab's own client,
/// even at its edge, the tab moves into that window's strip (`.tab`);
/// otherwise its client tears it off into a window that joins this one's
/// tab group there (`.join`). Null when neither can happen.
pub fn tabDropAt(toplevel: *Toplevel, along: f64, own: *const TitlebarTabs) ?DropTarget {
    const index = toplevel.tabDropIndex(along) orelse return null;
    var storage: [max_tabs]chrome_tabs.Tab = undefined;
    const strip = toplevel.tabStrip(&storage);
    const shown = toplevel.titlebar_tabs orelse return null;
    // A window not in a group is one segment, its own client's.
    const whole = [1]title_tabs.Segment{.{ .start = 0, .len = strip.tabs.len, .owner = shown.clientKey() }};
    const segments = if (strip.segments.len > 0) strip.segments else &whole;
    const snapped = title_tabs.snapToBoundary(index, segments, own.clientKey());
    for (segments, 0..) |segment, i| {
        if (segment.owner != own.clientKey()) continue;
        if (snapped < segment.start or snapped > segment.start + segment.len) continue;
        const into = if (toplevel.tab_group) |group| group.members.items[group.segment_slots[i]] else toplevel;
        const published = into.titlebar_tabs orelse return null;
        if (!published.active() or !published.detachable) return null;
        return .{ .toplevel = toplevel, .index = snapped, .into = into, .tab_index = snapped - segment.start };
    }
    if (!TabGroup.canTake(toplevel)) return null;
    return .{ .toplevel = toplevel, .index = snapped, .kind = .join, .member_index = memberIndexAt(toplevel, strip, snapped) };
}

/// Shows (or removes) the marker for a tab about to be dropped here.
pub fn setTabDrop(toplevel: *Toplevel, index: ?usize) void {
    if (toplevel.tab_drop == index) return;
    toplevel.tab_drop = index;
    toplevel.syncChrome(false, nowMs()) catch {};
}

/// The button came up after the tab left the window: ask the client to move it
/// into another of its strips, or into a new window of its own at the pointer
/// (`x`, `y`, layout coordinates), which joins `target`'s tab group when that
/// is another client's strip. Either only asks; the strip changes when the
/// client commits. A tab that cannot be asked for simply stays. A window's
/// only tab moves the whole window instead (`dropWindow`).
pub fn tabDetach(toplevel: *Toplevel, target: ?DropTarget, x: f64, y: f64) void {
    if (!toplevel.tab_drag.out) return toplevel.tabRelease();
    if (tabOwner(toplevel, toplevel.tab_drag.id)) |owner| {
        const manager = &toplevel.server.shell.titlebar_tabs;
        if (draggedWholeWindow(owner)) {
            dropWindow(owner.toplevel, target, x, y);
        } else if (target) |found| switch (found.kind) {
            .tab => if (found.into) |into| if (into.titlebar_tabs) |destination| {
                _ = owner.published.sendDropOn(owner.id, destination, found.tab_index);
            },
            .join => _ = owner.published.sendTearOff(manager, owner.id, x, y, .{ .into = found.toplevel.id, .index = found.member_index }),
            .window => {},
        } else _ = owner.published.sendTearOff(manager, owner.id, x, y, null);
    }
    toplevel.tab_drag.cancel();
    toplevel.syncChrome(false, nowMs()) catch {};
}

/// A window's only tab came up outside it: over another window's strip the
/// window joins that window's tab group, in front; anywhere else a member of a
/// group leaves it, under the pointer. A window of its own stays as it is.
fn dropWindow(window: *Toplevel, target: ?DropTarget, x: f64, y: f64) void {
    if (target) |found| {
        if (found.kind != .window) return;
        TabGroup.join(found.toplevel, window, found.member_index) catch return;
        TabGroup.bringToFront(window);
        return;
    }
    TabGroup.detachAt(window, x, y);
}
