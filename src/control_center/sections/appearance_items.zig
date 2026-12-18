//! Appearance taskbar items: the reorderable list and its drag handling.

const Server = @import("../../Server.zig");
const save_jobs = @import("../../config_runtime/save_jobs.zig");
const std = @import("std");
const layout = @import("ui").layout;
const Widget = layout.Widget;
const main = @import("../../main.zig");
const panel = @import("../panel.zig");
const setting_save = @import("config").setting_save;
const taskbar_items = @import("config").taskbar_items;
const section = @import("appearance_dock.zig").section;
const Section = @import("appearance.zig").Section;

pub fn saveItems(self: *Section, items: taskbar_items.Config) void {
    const server = self.cc.server;
    save_jobs.queueWith(server, setting_save.saveCompositor, .{ "taskbar_items", items }, .{}, items, itemsSaved) catch |err|
        itemsSaved(server, items, err);
}

pub const item_row_height: f32 = 40;
pub const item_section_width: f32 = 170;

/// The row's Left/Center/Right buttons: the item moves to the end of that
/// section, the same result as dropping it there.
pub fn onItemSectionChanged(owner: ?*anyopaque, id: usize, index: usize) void {
    if (index > 2 or id >= taskbar_items.count) return;
    const self = section(owner);
    var items = self.cc.server.config.compositor.taskbar_items;
    const zone: taskbar_items.Section = @enumFromInt(index);
    const item = items.order[id];
    if (items.section(item) == zone) return;
    _ = items.place(id, zone, taskbar_items.count);
    self.item_focus = item;
    saveItems(self, items);
}

pub fn itemRowStyle(lifted: bool) layout.RectStyle {
    const pal = panel.palette();
    return .{ .color = if (lifted) pal.app_item_selected else pal.app_item, .radius = 8, .border_width = 1, .border_color = if (lifted) pal.accent else pal.app_item_border };
}

pub fn itemZoneStyle(target: bool) layout.RectStyle {
    const pal = panel.palette();
    return .{ .color = pal.app_bg, .radius = 10, .border_width = 1, .border_color = if (target) pal.accent else pal.app_item_border };
}

pub fn itemName(item: taskbar_items.Item, comptime suffix: []const u8) []const u8 {
    return switch (item) {
        inline else => |tag| "taskbar_" ++ @tagName(tag) ++ suffix,
    };
}

/// Points the rows at `items` (row `i` shows `order[i]`) and gives each
/// section's well its run of rows, or its placeholder. True when a well's
/// row count changed, which needs a layout.
pub fn syncItems(out: *Section, items: taskbar_items.Config, dragged: ?usize) bool {
    const pal = panel.palette();
    var presence = if (out.cc.server.network) |manager| manager.presence() else taskbar_items.Presence{};
    presence.transfers = if (out.cc.server.transfers) |client| client.model.present() else false;
    for (&out.item_rows, &out.item_controls, items.order, 0..) |*row, *controls, item, i| {
        const lifted = dragged == i;
        row.name = itemName(item, "_row");
        row.kind = .{ .rect = itemRowStyle(lifted) };
        controls[0].name = itemName(item, "_order");
        controls[0].kind.button.state = if (lifted) .press else .idle;
        controls[1].kind.text.content = item.label();
        // `panel.restyle` colors text by weight: a hidden item's label is dim.
        const shown = items.resolved(item, presence);
        controls[1].kind.text.weight = if (shown) 600 else 400;
        controls[1].kind.text.color = if (shown) pal.fg else pal.dim;
        controls[2].name = itemName(item, "_section");
        controls[2].kind.segmented.selected = @intFromEnum(items.section(item));
        controls[3].name = itemName(item, "_visible");
        controls[3].kind.toggle.on = shown;
        for (controls) |*control| control.markDirty();
        row.markDirty();
    }
    var changed = false;
    var start: usize = 0;
    for (&out.items_section_children, &out.items_placeholder, 0..) |*zone, *placeholder, index| {
        var end = start;
        while (end < taskbar_items.count and @intFromEnum(items.section(items.order[end])) == index) end += 1;
        const well = &zone[1];
        const rows: []Widget = if (end == start) placeholder else out.item_rows[start..end];
        changed = changed or rows.ptr != well.children.ptr or rows.len != well.children.len;
        well.children = rows;
        well.kind = .{ .rect = itemZoneStyle(dragged != null and start <= dragged.? and dragged.? < end) };
        well.linkParents();
        well.markDirty();
        start = end;
    }
    return changed;
}

/// The row whose grip, label or background is at (x, y): a whole row drags,
/// only its toggle does not.
pub fn itemHandle(self: *Section, x: f32, y: f32) ?usize {
    const ui = @import("ui");
    const hit = ui.input.hitTest(&self.cc.root, x, y) orelse return null;
    for (&self.item_rows, &self.item_controls, 0..) |*row, *controls, i| {
        if (hit == row or hit == &controls[0] or hit == &controls[1]) return i;
    }
    return null;
}

pub fn beginItemDrag(self: *Section, x: f32, y: f32) bool {
    const index = itemHandle(self, x, y) orelse return false;
    // Keep the rows still if the handle was grabbed during a wheel glide.
    const scroll = &self.cc.body_children[1].kind.scroll_container;
    scroll.glide.cancel(scroll.scroll_offset);
    self.item_drag = .{ .index = index, .press_y = y, .items = self.cc.server.config.compositor.taskbar_items };
    @import("ui").input.reset();
    previewItems(self);
    return true;
}

pub fn previewItems(self: *Section) void {
    const drag = self.item_drag;
    const items = if (drag) |active| active.items else self.cc.server.config.compositor.taskbar_items;
    if (syncItems(self, items, if (drag) |active| active.index else null)) self.cc.layoutContent();
    self.cc.requestRepaint();
}

/// Rows move live: the pointer's section is the one whose title it is at or
/// below, its slot the count of that section's other rows whose middle it has passed.
pub fn moveItemDrag(self: *Section, y: f32) void {
    const drag = if (self.item_drag) |*active| active else return;
    if (!drag.moved and @abs(y - drag.press_y) < 4) return;
    drag.moved = true;
    var zone: usize = 0;
    for (1..3) |candidate| {
        if (y >= self.items_children[2 + candidate].computed_y) zone = candidate;
    }
    const current = @intFromEnum(drag.items.section(drag.items.order[drag.index]));
    var slot: usize = 0;
    var current_slot: usize = 0;
    for (drag.items.order, 0..) |item, i| {
        const zone_index = @intFromEnum(drag.items.section(item));
        if (i == drag.index) continue;
        if (zone_index == current and i < drag.index) current_slot += 1;
        if (zone_index == zone and y > self.item_rows[i].computed_y + self.item_rows[i].computed_height / 2) slot += 1;
    }
    if (zone == current and slot == current_slot) return;
    drag.index = drag.items.place(drag.index, @enumFromInt(zone), slot);
    previewItems(self);
}

pub fn endItemDrag(self: *Section, commit: bool) void {
    const drag = self.item_drag orelse return;
    self.item_drag = null;
    self.item_focus = drag.items.order[drag.index];
    const saved = self.cc.server.config.compositor.taskbar_items;
    if (commit and !(std.meta.eql(drag.items.order, saved.order) and std.meta.eql(drag.items.sections, saved.sections))) {
        // A config reload during the grab can change visibility independently.
        var items = saved;
        items.order = drag.items.order;
        items.sections = drag.items.sections;
        items.normalize();
        saveItems(self, items);
    }
    previewItems(self);
    if (!self.cc.refresh_pending) restoreItemFocus(self);
}

pub fn restoreItemFocus(self: *Section) void {
    const item = self.item_focus orelse return;
    for (self.cc.server.config.compositor.taskbar_items.order, 0..) |candidate, i| {
        if (item == candidate) @import("ui").input.current.focus(&self.cc.root, &self.item_controls[i][0]);
    }
    self.item_focus = null;
}

pub fn captureItemFocus(self: *Section) void {
    if (self.item_focus != null) return;
    const focused = @import("ui").input.current.focused orelse return;
    for (&self.item_controls) |*controls| {
        if (focused != &controls[0]) continue;
        for (std.enums.values(taskbar_items.Item)) |item| {
            if (std.mem.eql(u8, controls[1].kind.text.content, item.label())) self.item_focus = item;
        }
        return;
    }
}

/// Up/Down on a focused grip moves its item one step, across sections too.
pub fn itemKey(self: *Section, key: @import("ui").input.Key) bool {
    if (self.item_drag != null) {
        if (key == .escape) endItemDrag(self, false);
        return true;
    }
    if (key != .up and key != .down) return false;
    const focused = @import("ui").input.current.focused orelse return false;
    for (&self.item_controls, 0..) |*controls, i| {
        if (focused != &controls[0]) continue;
        const before = self.cc.server.config.compositor.taskbar_items;
        var items = before;
        self.item_focus = items.order[i];
        items.move(i, key == .down);
        if (!std.meta.eql(items, before)) saveItems(self, items);
        return true;
    }
    return false;
}

pub fn ItemToggle(comptime index: usize) type {
    return struct {
        pub fn changed(owner: ?*anyopaque, _: usize, on: bool) void {
            const server = section(owner).cc.server;
            var items = server.config.compositor.taskbar_items;
            items.setVisible(items.order[index], on);
            saveItems(section(owner), items);
        }
    };
}

pub fn itemsSaved(server: *Server, items: taskbar_items.Config, result: anyerror!void) void {
    if (result) |_| {
        server.config.compositor.taskbar_items = items;
        server.refreshTaskbarsGeometry();
    } else |err| {
        std.log.warn("could not save taskbar items: {}", .{err});
    }
    if (server.input.open_control_center) |cc| cc.refresh();
}
