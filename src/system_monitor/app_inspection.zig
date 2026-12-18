//! Read-only snapshot of the monitor's actual input geometry.
const std = @import("std");
const ui = @import("ui");
const host = @import("app.zig");
const App = host.App;
const inspection = ui.client_inspection;
const Rect = inspection.Rect;

fn bounds(widget: ui.layout.Widget, title: f64) Rect {
    return .{ .x = widget.computed_x, .y = widget.computed_y + title, .w = widget.computed_width, .h = widget.computed_height };
}

pub fn snapshot(app: *const App, allocator: std.mem.Allocator, titlebar_height: i32, offset: u32, count: u32) !inspection.Snapshot {
    const title: f64 = @floatFromInt(titlebar_height);
    const list = app.listBox();
    var result: inspection.Snapshot = .{
        .width = app.w,
        .height = app.h + titlebar_height,
        .scale = app.scale,
        .folder = "",
        .list_view = true,
        .location_field = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
        .toolbar = &.{},
        .breadcrumbs = &.{},
        .sidebar_rows = &.{},
        .viewport = .{ .x = list.x, .y = list.y + title, .w = list.w, .h = list.h },
        .entries = &.{},
        .entries_offset = 0,
        .entries_total = 0,
    };
    if (!app.initialized or app.suspended or app.closed) return result;
    if (app.confirmation != null) {
        const buttons = try allocator.alloc(inspection.DialogButton, app.modal_buttons.len);
        for (&app.modal_buttons, buttons) |widget, *button| button.* = .{
            .id = widget.name.?,
            .rect = bounds(widget, title),
        };
        result.dialog = .{ .kind = "force_quit", .buttons = buttons };
        return result;
    }

    var controls: std.ArrayList(inspection.Control) = .empty;
    for ([_][]const ui.layout.Widget{ &app.cards, &app.toolbar, &app.headers, app.footer[1..] }, 0..) |group, index| {
        for (group) |widget| {
            const rect = bounds(widget, title);
            if (rect.w <= 0 or rect.h <= 0) continue;
            try controls.append(allocator, .{ .id = widget.name.?, .rect = rect, .enabled = index != 3 or app.manageable() });
        }
    }
    result.toolbar = controls.items;
    const data = app.model.snapshot orelse return result;
    const total = app.model.rows.items.len;
    const visible_start: usize = @intFromFloat(@floor(app.model.scroll / host.row_h));
    const first = @min(total, if (count == 0) visible_start else offset);
    const amount = @min(inspection.max_entries, if (count == 0) @as(usize, @intFromFloat(@ceil(list.h / host.row_h))) + 1 else count);
    const entries = try allocator.alloc(inspection.Entry, @min(total - first, amount));
    const selected = app.model.selected;
    for (entries, first..) |*entry, index| {
        const process = data.processes[app.model.rows.items[index]];
        const row = app.rowBox(@floatFromInt(index));
        const y = @max(row.y, list.y);
        const h = @max(0, @min(row.y + row.h, list.y + list.h) - y);
        // Only the PID/start pair crosses inspection, not process arguments.
        const id = try std.fmt.allocPrint(allocator, "{d}:{d}", .{ process.identity.pid, process.identity.start });
        entry.* = .{
            .name = id,
            .path = id,
            .rect = .{ .x = row.x, .y = y + title, .w = @max(0, row.w), .h = h },
            .visible = h > 0 and row.w > 0,
            .selected = if (selected) |identity| identity.eql(process.identity) else false,
        };
    }
    result.entries = entries;
    result.entries_total = @intCast(total);
    result.entries_offset = @intCast(first);
    return result;
}
