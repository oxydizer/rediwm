//! The same geometry as the view, with stable IDs for automation and tests.
const std = @import("std");
const kit = @import("app_kit");
const App = @import("app.zig").App;
const view = @import("view.zig");
const inspection = kit.ui.client_inspection;
const resize = @import("resize_dialog.zig");
const export_dialog = @import("export_dialog.zig");
const rename_dialog = @import("rename_dialog.zig");

fn rect(box: anytype, title: f64) inspection.Rect {
    return .{ .x = @floatCast(box.x), .y = @as(f64, @floatCast(box.y)) + title, .w = @floatCast(box.w), .h = @floatCast(box.h) };
}

fn append(controls: *std.ArrayList(inspection.Control), arena: std.mem.Allocator, id: []const u8, box: anytype, title: f64, enabled: bool) !void {
    if (box.w <= 0 or box.h <= 0) return;
    try controls.append(arena, .{ .id = id, .rect = rect(box, title), .enabled = enabled });
}

pub fn snapshot(self: *const App, arena: std.mem.Allocator, titlebar_height: i32, _: u32, _: u32) !inspection.Snapshot {
    const title: f64 = @floatFromInt(titlebar_height);
    const l = self.geometry();
    var controls: std.ArrayList(inspection.Control) = .empty;
    if (self.closed or self.suspended or self.chooser != null) {
        // No controls can be used while the app is suspended or the portal owns input.
    } else if (self.palette.visible) {
        controls.items = try self.palette.inspectionControls(arena, self.palette.layout(self.w, self.h), titlebar_height);
    } else if (self.rename_state) |*state| {
        const geometry = rename_dialog.Geometry.init(self.w, self.h);
        for (rename_dialog.targets) |item| try append(&controls, arena, item.id(), geometry.rect(item), title, item != .apply or state.valid());
    } else if (self.export_state) |*state| {
        const geometry = export_dialog.Geometry.init(self.w, self.h);
        for (export_dialog.targets) |item| try append(&controls, arena, item.id(), geometry.rect(item), title, state.enabled(item));
    } else if (self.resize_state) |*state| {
        const geometry = resize.Geometry.init(self.w, self.h);
        for (resize.targets) |item| try append(&controls, arena, item.id(), geometry.rect(item), title, item != .apply or state.valid());
    } else if (self.close_confirmation != null) {
        for ([_]view.Button{ .cancel_close, .confirm_close }) |button|
            try append(&controls, arena, @tagName(button), l.button(button), title, true);
    } else if (self.file_menu != null) {
        for (view.file_items) |button|
            try append(&controls, arena, @tagName(button), l.button(button), title, view.buttonEnabled(self, button));
    } else {
        // At zoom > Fit, only the visible clipped portion is actionable.
        const viewport = l.canvasViewport();
        const left = @max(l.canvas.x, viewport.x);
        const top = @max(l.canvas.y, viewport.y);
        const right = @min(l.canvas.x + l.canvas.w, viewport.x + viewport.w);
        const bottom = @min(l.canvas.y + l.canvas.h, viewport.y + viewport.h);
        try append(&controls, arena, "canvas", view.Rect{ .x = left, .y = top, .w = right - left, .h = bottom - top }, title, true);
        try append(&controls, arena, "canvas_viewport", viewport, title, true);
        for (l.toolbarButtons()) |button|
            try append(&controls, arena, @tagName(button), l.button(button), title, view.buttonEnabled(self, button));
        try append(&controls, arena, "size", l.size, title, true);
        try append(&controls, arena, "opacity", l.opacity, title, true);
        switch (self.inspector) {
            .color => {
                const picker = l.pickerLayout();
                try append(&controls, arena, "picker_square", picker.square, title, true);
                try append(&controls, arena, "picker_hue", picker.hue, title, true);
                try append(&controls, arena, "picker_alpha", picker.alpha, title, true);
                try append(&controls, arena, "hex_color", l.hexField(), title, true);
                for (0..view.swatches.len) |i| try append(&controls, arena, try std.fmt.allocPrint(arena, "swatch_{d}", .{i}), l.swatch(i), title, true);
            },
            .layers => {
                const count = self.canvas.layers.items.len;
                const available = count -| self.layer_scroll;
                for (0..@min(available, l.layerCapacity())) |slot| {
                    const layer = &self.canvas.layers.items[count - 1 - self.layer_scroll - slot];
                    try append(&controls, arena, try std.fmt.allocPrint(arena, "layer_{d}", .{layer.id}), l.layerRow(slot), title, true);
                    if (layer.id == self.canvas.active_layer_id)
                        try append(&controls, arena, "active_layer", l.layerRow(slot), title, true);
                }
                try append(&controls, arena, "layer_opacity", l.layerOpacity(), title, true);
            },
            .history => {
                const count = self.canvas.historyCount() + self.canvas.redoCount() + 1;
                for (0..@min(count -| self.history_scroll, l.historyCapacity())) |slot|
                    try append(&controls, arena, try std.fmt.allocPrint(arena, "history_{d}", .{self.history_scroll + slot}), l.historyRow(slot), title, true);
            },
        }
        if (l.fallback_tabs) {
            var storage: [kit.ui.tab_strip.max_tabs]kit.ui.client_tabs.Tab = undefined;
            const tabs = self.stripTabs(&storage);
            const g = l.tabGeometry(tabs, self.documents.active, self.fallback_strip.first, self.fallback_strip.leading);
            for (0..g.count) |slot| {
                const tab = tabs[g.first + slot];
                try append(&controls, arena, try std.fmt.allocPrint(arena, "tab_{d}", .{tab.id}), g.tab(slot), title, true);
                try append(&controls, arena, try std.fmt.allocPrint(arena, "tab_close_{d}", .{tab.id}), g.close(slot), title, true);
            }
            try append(&controls, arena, "tab_new", g.plus, title, true);
            if (g.leading) |leading| try append(&controls, arena, "file_menu", leading, title, true);
        }
    }
    return .{
        .width = self.w,
        .height = self.h + titlebar_height,
        .scale = self.scale,
        .folder = "",
        .list_view = false,
        .location_field = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
        .toolbar = controls.items,
        .breadcrumbs = &.{},
        .sidebar_rows = &.{},
        .viewport = rect(l.canvasViewport(), title),
        .entries = &.{},
        .entries_offset = 0,
        .entries_total = 0,
    };
}
