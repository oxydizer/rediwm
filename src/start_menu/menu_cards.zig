//! Clicks on tiles and on the Pin / Unpin buttons.

const StartMenu = @import("StartMenu.zig");

pub fn onCardClick(owner: ?*anyopaque, id: usize) void {
    const menu: *StartMenu = @ptrCast(@alignCast(owner orelse return));
    menu.activateResult(id);
}

pub fn onLaunchClick(owner: ?*anyopaque, id: usize) void {
    const menu: *StartMenu = @ptrCast(@alignCast(owner orelse return));
    menu.launchResult(id);
}

pub fn onPinClick(owner: ?*anyopaque, id: usize) void {
    const menu: *StartMenu = @ptrCast(@alignCast(owner orelse return));
    if (id >= menu.model.results.len) return;
    const result = menu.model.results[id];
    if (result.app_entry == null) return;
    const scroll = menu.currentScrollOffset();
    menu.model.error_msg = null;
    menu.server.launcher_history.togglePin(menu.server, result.id);
    if (menu.model.snapshot) |snap| menu.model.bindSnapshot(snap, true) catch {};
    // The tile moved between Pinned and Recent; its buttons stay with the pointer.
    menu.hover_item = null;
    menu.buildTree();
    menu.restoreScrollOffset(scroll);
    menu.requestRepaint();
}
