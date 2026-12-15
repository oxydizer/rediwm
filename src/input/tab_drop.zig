//! A tab dragged out of its window: which strip it hovers (one of the same
//! client, or for a window's only tab any window's), the marker that strip
//! shows, and what happens when the button comes up.
const Input = @import("../Input.zig");
const Toplevel = @import("../Toplevel.zig");
const scene_data = @import("../scene_data.zig");
const TabGroup = @import("../TabGroup.zig");
const tabs = @import("../toplevel/tabs.zig");

/// The strip under the pointer that may take the tab, if the drag is out. A
/// window's only tab takes the whole window to any window's strip; other tabs
/// go only to strips of their own client.
pub fn target(input: *Input, source: *Toplevel) ?Toplevel.DropTarget {
    if (!source.tab_drag.out) return null;
    const owner = source.tabOwner(source.tab_drag.id) orelse return null;
    const own = owner.published;
    const whole_window = tabs.draggedWholeWindow(owner);
    if (!own.detachable and !whole_window) return null;
    const res = switch (scene_data.hitTest(input.server, input.cursor.x, input.cursor.y)) {
        .chrome => |chrome| chrome,
        else => return null,
    };
    if (res.toplevel == source) return null;
    if (!res.toplevel.onTitle(res.sx, res.sy)) return null;
    const along = if (res.toplevel.sideTabs()) res.sy else res.sx;
    if (whole_window) {
        if (!TabGroup.canJoin(res.toplevel, owner.toplevel)) return null;
        return res.toplevel.windowDropAt(along);
    }
    // Strip indices of a tab group mix applications' tabs: dropping one tab
    // into one is the next step (docs/plans/heterogeneous-tabs.md, phase 2).
    if (res.toplevel.tab_group != null) return null;
    const other = res.toplevel.titlebar_tabs orelse return null;
    if (!other.active() or !other.detachable) return null;
    // Never another application's strip.
    if (other.resource.getClient() != own.resource.getClient()) return null;
    const index = res.toplevel.tabDropIndex(along) orelse return null;
    return .{ .toplevel = res.toplevel, .index = index };
}

/// Keeps the drop marker on the strip under the pointer, and only there.
pub fn update(input: *Input, source: *Toplevel) void {
    if (source.tab_drag.out) input.tab_ghost.follow(input, source) else input.tab_ghost.hide();
    const found = target(input, source);
    if (input.tab_drop_target) |previous| {
        if (found == null or found.?.toplevel != previous) {
            previous.setTabDrop(null);
            input.tab_drop_target = null;
        }
    }
    if (found) |drop| {
        drop.toplevel.setTabDrop(drop.index);
        input.tab_drop_target = drop.toplevel;
    }
}

pub fn clear(input: *Input) void {
    input.tab_ghost.hide();
    if (input.tab_drop_target) |previous| previous.setTabDrop(null);
    input.tab_drop_target = null;
}

/// The button came up on a pressed tab.
pub fn finish(input: *Input, source: *Toplevel) void {
    const found = target(input, source);
    clear(input);
    source.tabDetach(found, input.cursor.x, input.cursor.y);
}
