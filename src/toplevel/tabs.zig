//! Toplevel tab strip.

const std = @import("std");
const Toplevel = @import("../Toplevel.zig");
const geometry = @import("../geometry.zig");
const nowMs = Toplevel.nowMs;

const chrome_tabs = @import("../chrome_tabs.zig");
const max_tabs = @import("ui").tab_strip.max_tabs;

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
    if (toplevel.titlebar_tabs) |published| if (published.active()) return published.fill(storage, strip);
    strip.tabs = storage[0..0];
    return 0;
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

pub fn stepTab(toplevel: *Toplevel, forward: bool) void {
    if (toplevel.titlebar_tabs) |published| if (published.active()) published.step(forward);
}

/// A left press on a tab of a published strip. Whether it is a click or a
/// reorder depends on where the pointer goes, so nothing is sent yet:
/// `tabRelease` does. `lx` is the pointer's x in the frame's coordinates.
/// False when the press is not on such a tab, and nothing is tracked.
pub fn tabPress(toplevel: *Toplevel, sx: f64, sy: f64, lx: f64) bool {
    const published = toplevel.titlebar_tabs orelse return false;
    if (!published.active()) return false;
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
    const alive = if (toplevel.titlebar_tabs) |published| published.active() and published.has(toplevel.tab_drag.id) else false;
    if (!alive) {
        const was_dragging = toplevel.tab_drag.dragging();
        toplevel.tab_drag.cancel();
        if (was_dragging) toplevel.syncChrome(false, nowMs()) catch {};
        return false;
    }
    const vertical = toplevel.sideTabs();
    var changed = toplevel.tab_drag.motion(@floatCast(if (vertical) ly else lx), toplevel.chromeDensity());
    if (toplevel.titlebar_tabs.?.detachable) {
        const band: f32 = @floatFromInt(if (vertical) toplevel.railLayout().width else toplevel.titlebarHeight());
        const width: f64 = @floatFromInt(toplevel.chrome_width);
        const outside_x = if (vertical) ly < 0 or ly >= @as(f64, @floatFromInt(toplevel.chrome_height)) else lx < 0 or lx >= width;
        if (toplevel.tab_drag.pointerBounds(@floatCast(if (vertical) lx - @as(f64, @floatFromInt(toplevel.railLayout().x)) else ly), band, outside_x)) changed = true;
    }
    if (changed) toplevel.syncChrome(false, nowMs()) catch {};
    return toplevel.tab_drag.dragging();
}

/// The button came up: a press that never travelled selects the tab, a
/// reorder that ended elsewhere asks the client to move it. The client
/// commits the result; until then the strip shows the old order.
pub fn tabRelease(toplevel: *Toplevel) void {
    if (!toplevel.tab_drag.pressed()) return;
    const id = toplevel.tab_drag.id;
    const dragged = toplevel.tab_drag.dragging();
    if (toplevel.titlebar_tabs) |published| if (published.active() and published.has(id)) {
        var storage: [max_tabs]chrome_tabs.Tab = undefined;
        const strip = toplevel.tabStrip(&storage);
        const layout = chrome_tabs.geometry(toplevel.chrome_width - toplevel.controlInsets().right, toplevel.chromeDensity(), strip);
        if (toplevel.tab_drag.release(layout)) |move| {
            published.sendMove(move.id, move.index);
        } else if (!dragged) published.sendSelect(id);
    };
    toplevel.tab_drag.cancel();
    if (dragged) toplevel.syncChrome(false, nowMs()) catch {};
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

/// Another strip of the same client that a dragged-out tab would join.
pub const DropTarget = struct { toplevel: *Toplevel, index: usize };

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

/// Shows (or removes) the marker for a tab about to be dropped here.
pub fn setTabDrop(toplevel: *Toplevel, index: ?usize) void {
    if (toplevel.tab_drop == index) return;
    toplevel.tab_drop = index;
    toplevel.syncChrome(false, nowMs()) catch {};
}

/// The button came up after the tab left the window: ask the client to move it
/// into `target`, or into a new window of its own at the pointer (`x`, `y`,
/// layout coordinates). Either only asks; the strip changes when the client
/// commits. A tab that cannot be asked for simply stays.
pub fn tabDetach(toplevel: *Toplevel, target: ?DropTarget, x: f64, y: f64) void {
    if (!toplevel.tab_drag.out) return toplevel.tabRelease();
    const id = toplevel.tab_drag.id;
    if (toplevel.titlebar_tabs) |published| if (published.active() and published.has(id)) {
        if (target) |found| {
            if (found.toplevel.titlebar_tabs) |destination| _ = published.sendDropOn(id, destination, found.index);
        } else _ = published.sendTearOff(&toplevel.server.shell.titlebar_tabs, id, x, y);
    };
    toplevel.tab_drag.cancel();
    toplevel.syncChrome(false, nowMs()) catch {};
}
