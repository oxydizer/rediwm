//! Inspect shared widget state and geometry at the IPC boundary.
const std = @import("std");
const ui = @import("ui");
const protocol = @import("protocol.zig");
const ClipRect = @import("handlers_panels.zig").ClipRect;

fn widgetTextWidth(w: *const ui.layout.Widget, label: []const u8) f64 {
    return switch (w.kind) {
        .text => |style| if (style.sensitive) 0 else ui.measure.textNaturalAtScale(label, style.family, style.weight, style.font_size, w.measured_scale).w,
        .button => |data| if (data.icon != null) 0 else ui.measure.textNaturalAtScale(label, .sans, 600, ui.widgets.button.metrics(ui.widgets.button.optionsOf(data).size, ui.theme.global).font_size, w.measured_scale).w,
        .select, .segmented => ui.measure.textNaturalAtScale(label, .sans, 600, ui.theme.global.font_size, w.measured_scale).w,
        else => ui.measure.textNaturalAtScale(label, .sans, 400, ui.theme.global.font_size, w.measured_scale).w,
    };
}

fn describe(w: *ui.layout.Widget, node: *protocol.WidgetNodeData, allocator: std.mem.Allocator) !void {
    switch (w.kind) {
        .button => |button| {
            node.label = button.label;
            node.semantic_id = try std.fmt.allocPrint(allocator, "btn_{s}", .{button.label});
            node.is_focused = ui.input.isFocused(w);
            node.is_disabled = button.state == .disabled;
        },
        .text => |text| {
            node.label = text.content;
        },
        .row => |row| {
            node.label = row.label;
            node.semantic_id = try std.fmt.allocPrint(allocator, "row_{d}", .{row.id});
            node.is_focused = if (row.radio) ui.input.isFocused(w) else row.selected;
            node.is_disabled = row.state == .disabled;
            node.selected = row.selected;
            if (row.radio) node.checked = row.selected;
        },
        .checkbox => |checkbox| {
            node.is_focused = ui.input.isFocused(w);
            node.is_disabled = checkbox.disabled;
            node.label = checkbox.label;
            node.semantic_id = try std.fmt.allocPrint(allocator, "cb_{s}", .{checkbox.label});
            node.checked = checkbox.checked;
            node.on = checkbox.checked;
        },
        .toggle => |toggle| {
            node.is_disabled = toggle.disabled;
            node.checked = toggle.on;
            node.on = toggle.on;
        },
        .slider => |slider| {
            node.is_disabled = slider.disabled;
            node.is_focused = ui.input.isFocused(w);
            node.value = slider.value;
            node.min = slider.min;
            node.max = slider.max;
            node.step = slider.step;
        },
        .stepper => |stepper| {
            node.value = stepper.value;
            node.min = stepper.min;
            node.max = stepper.max;
            node.step = stepper.step;
        },
        .select => |select| {
            node.is_disabled = select.disabled;
            node.selected_index = select.selected;
            node.open = select.open;
            node.options = select.labels;
            node.disabled_options = select.disabled_options;
        },
        .segmented => |seg| {
            node.selected_index = seg.selected;
            node.options = seg.labels;
            node.disabled_options = seg.disabled_options;
            node.is_disabled = !seg.hasChoice();
        },
        .swatch => |swatch| {
            node.selected = swatch.selected;
        },
        .text_input => |text_input| {
            node.is_focused = ui.input.isFocused(w);
            node.label = text_input.placeholder;
            node.semantic_id = "text_input";
            node.text_length = text_input.value.len;
        },
        // Expose focus for automation, never a secret's value or length.
        .secret_input => node.is_focused = ui.input.isFocused(w),
        .scroll_container => |scroll_container| {
            node.scroll_offset = scroll_container.scroll_offset;
            node.content_size = scroll_container.content_size;
        },
        .arrangement => |arrangement| {
            node.selected_index = arrangement.selected;
        },
        else => {},
    }
    if (node.label) |label| node.text_width = widgetTextWidth(w, label);
}

pub fn walkWidgetTree(
    w: *ui.layout.Widget,
    list: *std.ArrayList(protocol.WidgetNodeData),
    allocator: std.mem.Allocator,
    ancestor_path: []const u8,
    parent_index: ?usize,
    panel_x: i32,
    panel_y: i32,
    scroll_clip: ?ClipRect,
) !void {
    var path: ?[]const u8 = null;
    var child_ancestor_path = ancestor_path;
    if (w.automation_id orelse w.name) |name| {
        if (ancestor_path.len > 0) {
            path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ ancestor_path, name });
        } else {
            path = try allocator.dupe(u8, name);
        }
        child_ancestor_path = path.?;
    }

    const current_index = list.items.len;

    var visible = true;
    var clipped = false;
    if (scroll_clip) |clip| {
        const left = @max(w.computed_x, clip.x);
        const right = @min(w.computed_x + w.computed_width, clip.x + clip.width);
        const top = @max(w.computed_y, clip.y);
        const bottom = @min(w.computed_y + w.computed_height, clip.y + clip.height);
        const intersects = (right > left and bottom > top);
        if (!intersects) {
            visible = false;
            clipped = true;
        } else {
            visible = true;
            const fully_inside = (w.computed_x >= clip.x and
                w.computed_x + w.computed_width <= clip.x + clip.width and
                w.computed_y >= clip.y and
                w.computed_y + w.computed_height <= clip.y + clip.height);
            clipped = !fully_inside;
        }
    } else {
        visible = (w.computed_width > 0 and w.computed_height > 0);
        clipped = false;
    }

    var node = protocol.WidgetNodeData{
        .id = @intFromPtr(w),
        .role = if (w.kind == .row and w.kind.row.radio) "radio" else @tagName(w.kind),
        .name = w.name,
        .path = path,
        .parent_index = parent_index,
        .box = .{
            .x = @intFromFloat(w.computed_x),
            .y = @intFromFloat(w.computed_y),
            .width = @intFromFloat(w.computed_width),
            .height = @intFromFloat(w.computed_height),
        },
        .global_box = .{
            .x = panel_x + @as(i32, @intFromFloat(w.computed_x)),
            .y = panel_y + @as(i32, @intFromFloat(w.computed_y)),
            .width = @intFromFloat(w.computed_width),
            .height = @intFromFloat(w.computed_height),
        },
        .visible = visible,
        .clipped = clipped,
    };
    try describe(w, &node, allocator);
    if (w.automation_id) |id| node.semantic_id = id;
    try list.append(allocator, node);

    // Screens in an arrangement are painted, not child widgets: report each
    // as its own node so tests can find and drag them.
    if (w.kind == .arrangement) {
        for (w.kind.arrangement.items, 0..) |*item, i| {
            const tile = ui.widgets.arrangement.tileRect(w, i);
            const tile_box: protocol.RectData = .{
                .x = @intFromFloat(@round(tile.x)),
                .y = @intFromFloat(@round(tile.y)),
                .width = @intFromFloat(@round(tile.w)),
                .height = @intFromFloat(@round(tile.h)),
            };
            try list.append(allocator, .{
                .id = @intFromPtr(item),
                .role = "arrangement_item",
                .name = item.label,
                .path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ child_ancestor_path, item.label }),
                .parent_index = current_index,
                .label = item.label,
                .box = tile_box,
                .global_box = .{ .x = panel_x + tile_box.x, .y = panel_y + tile_box.y, .width = tile_box.width, .height = tile_box.height },
                .visible = visible,
                .clipped = clipped,
                .selected = w.kind.arrangement.selected == i,
            });
        }
    }

    const child_clip: ?ClipRect = if (w.kind == .scroll_container) blk: {
        const my_clip = ClipRect{
            .x = w.computed_x,
            .y = w.computed_y,
            .width = w.computed_width,
            .height = w.computed_height,
        };
        break :blk if (scroll_clip) |clip| clip.intersect(my_clip) else my_clip;
    } else scroll_clip;

    for (w.children) |*child| {
        try walkWidgetTree(child, list, allocator, child_ancestor_path, current_index, panel_x, panel_y, child_clip);
    }
}
