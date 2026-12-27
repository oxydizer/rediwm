//! A window with a tab strip moved by a move grab (its titlebar, or
//! Super+drag) and released over another window's strip joins that window's
//! tab group, with all its tabs, at the nearer segment edge, in front; a tab
//! group moved this way joins with every member. While the pointer is over
//! such a strip, the strip shows the drop marker and the moved window fades,
//! so the marker under it shows. A window's only tab dragged out of its strip
//! does the same (`tab_drop.zig`); this is the way for a window with several.
const Input = @import("../Input.zig");
const Toplevel = @import("../Toplevel.zig");
const TabGroup = @import("../TabGroup.zig");
const scene_data = @import("../scene_data.zig");

/// How opaque the moved window is while it would join a strip under it.
pub const faded: f32 = 0.45;

const Under = struct { toplevel: *Toplevel, sx: f64, sy: f64 };

/// The topmost window at the pointer other than `moved`, if the pointer is
/// on its strip. The moved window is under the pointer itself, so the usual
/// hit test would find only it.
fn stripUnder(input: *Input, moved: *Toplevel) ?Under {
    const server = input.server;
    server.world.syncPresentationForInput();
    var iterator = server.world.tree.children.iterator(.reverse);
    while (iterator.next()) |node| {
        if (!node.enabled) continue;
        const data = scene_data.SceneData.fromNode(node) orelse continue;
        if (data.role != .toplevel) continue;
        const top = data.role.toplevel;
        if (top == moved or !top.in_world) continue;
        _ = server.world.projection.nodeAtIn(node, input.cursor.x, input.cursor.y) orelse continue;
        // The first window there covers whatever lies below it.
        const local = top.frameLocal(input.cursor.x, input.cursor.y);
        if (!top.hasTabStrip() or !top.onTitle(local.x, local.y)) return null;
        return .{ .toplevel = top, .sx = local.x, .sy = local.y };
    }
    return null;
}

/// Where `moved` would join if released now.
fn target(input: *Input, moved: *Toplevel) ?Toplevel.DropTarget {
    if (!moved.hasTabStrip()) return null;
    const under = stripUnder(input, moved) orelse return null;
    if (!TabGroup.canTakeWindow(under.toplevel, moved)) return null;
    return under.toplevel.windowDropAt(if (under.toplevel.sideTabs()) under.sy else under.sx);
}

/// The move grab moved `moved`: keep the marker on the strip under the
/// pointer, and fade `moved` while there is one.
pub fn update(input: *Input, moved: *Toplevel, allow: bool) void {
    const found = if (allow) target(input, moved) else null;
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
    moved.setStripDropFade(found != null);
}

/// The move grab ended. With `apply` (a release, not a cancel) over a strip,
/// `moved` joins that window's tab group in front; true then, and the move
/// needs no placing or snapping.
pub fn finish(input: *Input, moved: *Toplevel, apply: bool) bool {
    const found = if (apply) target(input, moved) else null;
    if (input.tab_drop_target) |previous| previous.setTabDrop(null);
    input.tab_drop_target = null;
    moved.setStripDropFade(false);
    const drop = found orelse return false;
    TabGroup.joinWindow(drop.toplevel, moved, drop.member_index) catch return false;
    TabGroup.bringToFront(moved);
    return true;
}
