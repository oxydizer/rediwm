//! Pointer input and the buttons' click callbacks.

const anim = @import("ui").anim;
const Output = @import("../Output.zig");
const ui = @import("ui");
const StartMenu = @import("StartMenu.zig");
const panel = @import("panel.zig");
const onCardClick = StartMenu.onCardClick;

pub fn onRowClick(owner: ?*anyopaque, id: usize) void {
    if (owner) |found| {
        const menu: *StartMenu = @ptrCast(@alignCast(found));
        menu.model.selected_index = id;
        @import("menu_list.zig").activate(menu, id);
    }
}

pub fn onSettingsButtonClick(owner: ?*anyopaque, _: usize) void {
    const menu: *StartMenu = @ptrCast(@alignCast(owner orelse return));
    if (Output.fromWlr(menu.wlr_output)) |output| {
        output.closeStartMenu();
        output.toggleControlCenter();
    }
}

pub fn onPowerButtonClick(owner: ?*anyopaque, _: usize) void {
    const menu: *StartMenu = @ptrCast(@alignCast(owner orelse return));
    if (Output.fromWlr(menu.wlr_output)) |output| {
        output.closeStartMenu();
        output.openPowerMenu();
    }
}

/// Project the control under the pointer from the start button
/// (`laser_scene.Projector.focusWidget`): the eligible target by value, none
/// over empty space, while a press or drag is held, or while the menu opens
/// or closes. It answers as soon as the menu has grown open, without waiting
/// for the outline to finish tracing. Runs on pointer events and every frame, so a rebuild, scroll or
/// relayout moves the beams with the control.
pub fn syncFocus(menu: *StartMenu, now_ms: i64) void {
    @import("menu_preview_band.zig").sync(menu);
    if (!menu.projector.on()) return;
    const d = &menu.dispatcher;
    const held = d.pressed != null or d.slider_drag != null or d.scroll_drag != null;
    // The projector holds it back until the menu has grown open.
    const target = if (held or menu.state == .closing or menu.preview_band_hover != null) null else if (menu.pointer_at) |at|
        ui.input.projectionTarget(&menu.root, at[0], at[1], panel.menuPalette())
    else
        null;
    menu.projector.focusWidget(target, now_ms);
}

pub fn pointerMotion(menu: *StartMenu, sx: f64, sy: f64) void {
    const revision = ui.layout.paint_revision;
    menu.pointer_at = .{ @floatCast(sx), @floatCast(sy) };
    menu.dispatcher.pointerMotion(&menu.root, @floatCast(sx), @floatCast(sy));
    syncFocus(menu, anim.nowMs());
    menu.syncHoverRow();
    menu.syncHoverItem();
    // A click or a drag-select moves the caret, and the next
    // rebuild would otherwise put it back at the end.
    menu.syncQueryState();
    if (revision != ui.layout.paint_revision) menu.requestWidgetRepaint();
}

/// The application whose row or card the pointer is held down on, which
/// can be dragged to the dock. Valid until the results change.
pub fn pressedApp(menu: *StartMenu) ?struct { id: []const u8, icon: ?[]const u8 } {
    const widget = menu.dispatcher.pressed orelse return null;
    // A tile's id is its result index; a list row's is its position.
    const index = switch (widget.kind) {
        .row => |data| if (data.owner != @as(?*anyopaque, menu))
            return null
        else if (data.on_click == onCardClick)
            data.id
        else if (data.on_click == onRowClick)
            @import("menu_list.zig").appAt(menu, data.id) orelse return null
        else
            return null,
        else => return null,
    };
    if (index >= menu.model.results.len) return null;
    const result = menu.model.results[index];
    if (result.app_entry == null) return null;
    return .{ .id = result.id, .icon = result.icon };
}

/// A press became a drag: rebuild so no row stays pressed and the release
/// is not a click.
pub fn cancelPress(menu: *StartMenu) void {
    menu.preview_band_press = null;
    const scroll = menu.currentScrollOffset();
    menu.buildTree();
    menu.restoreScrollOffset(scroll);
    menu.requestRepaint();
}

pub fn pointerButtonDown(menu: *StartMenu, sx: f64, sy: f64, shift: bool, primary: bool) void {
    if (menu.mode == .emoji and !primary) return @import("menu_emoji.zig").secondary(menu, @floatCast(sx), @floatCast(sy), true);
    if (@import("menu_preview_band.zig").press(menu, @floatCast(sx), @floatCast(sy), primary)) return;
    menu.dispatcher.pointerButtonDownWithMods(&menu.root, @floatCast(sx), @floatCast(sy), .{ .shift = shift });
    if (menu.mode == .emoji) {
        if (menu.dispatcher.pressed) |target| {
            if (target.kind == .text_input) menu.emoji_picker.navigating = false;
        }
    }
    if (menu.mode == .clipboard) {
        if (menu.dispatcher.pressed) |target| {
            if (target.kind == .text_input) menu.clipboard_picker.searching = true;
        }
    }
    syncFocus(menu, anim.nowMs());
    // A click or a drag-select moves the caret, and the next
    // rebuild would otherwise put it back at the end.
    menu.syncQueryState();
    menu.requestRepaint();
}

/// The pointer is over something else: the scrollbar thumb stops being hovered.
pub fn pointerLeave(menu: *StartMenu) void {
    const revision = ui.layout.paint_revision;
    menu.pointer_at = null;
    menu.dispatcher.pointerLeave(&menu.root);
    @import("menu_view_windows.zig").clearAppHeaderHover(&menu.dispatcher);
    syncFocus(menu, anim.nowMs());
    menu.clearHoverItem();
    if (revision != ui.layout.paint_revision) menu.requestWidgetRepaint();
}

pub fn pointerButtonUp(menu: *StartMenu, sx: f64, sy: f64, primary: bool) void {
    if (menu.mode == .emoji and !primary) return @import("menu_emoji.zig").secondary(menu, @floatCast(sx), @floatCast(sy), false);
    if (@import("menu_preview_band.zig").release(menu, @floatCast(sx), @floatCast(sy), primary)) return;
    menu.dispatcher.pointerButtonUp(&menu.root, @floatCast(sx), @floatCast(sy));
    syncFocus(menu, anim.nowMs());
    // A click or a drag-select moves the caret, and the next
    // rebuild would otherwise put it back at the end.
    menu.syncQueryState();
    menu.requestRepaint();
}

/// `notch` is a detented wheel click, which glides; see `Dispatcher.scrollWheel`.
pub fn scrollWheel(menu: *StartMenu, sx: f64, sy: f64, delta_px: f32, notch: bool) void {
    menu.preview_band_press = null;
    const revision = ui.layout.paint_revision;
    if (menu.dispatcher.scrollWheel(&menu.root, @floatCast(sx), @floatCast(sy), delta_px, if (notch) anim.nowMs() else null)) {
        menu.scroll_gliding = true;
        menu.wlr_output.scheduleFrame();
    }
    if (revision != ui.layout.paint_revision) menu.requestWidgetRepaint();
}

pub fn containsPoint(menu: *StartMenu, lx: f64, ly: f64) bool {
    const box = menu.panel_box;
    return lx >= @as(f64, @floatFromInt(box.x)) and lx < @as(f64, @floatFromInt(box.x + box.width)) and
        ly >= @as(f64, @floatFromInt(box.y)) and ly < @as(f64, @floatFromInt(box.y + box.height));
}
