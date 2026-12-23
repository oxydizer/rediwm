//! Rebuilding the widget tree (`menu_start.zig` builds it), keeping the
//! results' scroll offset across rebuilds.

const std = @import("std");
const ui = @import("ui");
const Widget = ui.layout.Widget;
const StartMenu = @import("StartMenu.zig");
const menu_start = @import("menu_start.zig");
const menu_windows = @import("menu_windows.zig");

pub fn refreshCatalog(menu: *StartMenu) void {
    if (menu.mode == .clipboard or menu.mode == .emoji) return;
    const snap = menu.server.start_menu_catalog.retainSnapshot();
    defer snap.release();
    const scroll = menu.currentScrollOffset();
    menu.model.bindSnapshot(snap, true) catch return;
    // The item under the pointer may be another app now.
    menu.hover_item = null;
    menu.buildTree();
    menu.relayout();
    menu.restoreScrollOffset(scroll);
}

pub fn currentScrollOffset(menu: *StartMenu) f32 {
    for (menu.root.children) |*viewport| {
        if (viewport.kind == .scroll_container) return ui.widgets.scroll_container.restingOffset(viewport);
    }
    return 0;
}

pub fn restoreScrollOffset(menu: *StartMenu, offset: f32) void {
    for (menu.root.children) |*viewport| {
        if (viewport.kind == .scroll_container) {
            ui.widgets.scroll_container.scrollBy(viewport, offset - viewport.kind.scroll_container.scroll_offset);
            return;
        }
    }
}

pub fn buildTree(menu: *StartMenu) void {
    menu.dispatcher.reset();
    // Fresh rows carry no pointer state; let the hover fill fade out.
    menu.setHoverRow(null);
    menu.syncSelectionGlide();
    if (menu.mode == .emoji) {
        @import("menu_emoji.zig").build(menu);
        finish(menu);
        return;
    }
    if (menu.mode == .clipboard) {
        @import("menu_clipboard.zig").build(menu);
        finish(menu);
        return;
    }
    menu_start.build(menu);
    finish(menu);
    menu.windows_signature = menu_windows.signature(menu);
    menu.windows_dirty = false;
}

/// Focus, parents and, once the panel has a size, layout.
fn finish(menu: *StartMenu) void {
    // Typing always goes to the search box.
    menu.dispatcher.focused = findNamed(&menu.root, "search_input");
    menu.root.linkParents();
    // Bind before the opening click release, which otherwise clears search focus.
    menu.dispatcher.tree = &menu.root;
    if (menu.panel_box.width > 0 and menu.panel_box.height > 0) {
        const width: f32 = @floatFromInt(menu.panel_box.width);
        const height: f32 = @floatFromInt(menu.panel_box.height);
        menu.root.width = .{ .fixed = width };
        menu.root.height = .{ .fixed = height };
        ui.measure.measureAtScale(&menu.root, width, height, menu.wlr_output.scale);
        ui.arrange.arrange(&menu.root, 0, 0, width, height);
    }
}

fn findNamed(widget: *Widget, name: []const u8) ?*Widget {
    if (std.mem.eql(u8, widget.name orelse "", name)) return widget;
    for (widget.children) |*child| if (findNamed(child, name)) |hit| return hit;
    return null;
}
