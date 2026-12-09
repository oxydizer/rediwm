//! Settings → Displays: the arrangement card (drag displays, pick one to
//! edit, make one the main display).

const i18n = @import("i18n");
const std = @import("std");
const wlr = @import("wlroots");
const layout = @import("ui").layout;
const panel = @import("../panel.zig");
const Output = @import("../../Output.zig");
const Head = @import("../../Head.zig");
const split = @import("config").output_split;
const controls = @import("../../head/split_controls.zig");
const auto_place = @import("../../output/auto_place.zig");
const display = @import("display.zig");
const Section = display.Section;
const labelWidget = display.labelWidget;
const valueWidget = display.valueWidget;

pub fn buildArrangement(out: *Section, selected_name: []const u8) void {
    out.has_arrangement = false;
    out.make_main = false;
    out.arrangement_selected = null;
    const server = out.cc.server;
    const allocator = out.arena.allocator();
    var count: usize = 0;
    var it = server.heads.iterator(.forward);
    var has_split = false;
    while (it.next()) |head| {
        if (arrangeable(head) == null) continue;
        count += 1;
        has_split = has_split or head.isSplit();
    }
    if (count == 0 or (count == 1 and !has_split)) return;
    out.arrangement_names = allocator.alloc([]const u8, count) catch return;
    out.arrangement_items = allocator.alloc(layout.ArrangementItem, count) catch return;
    out.arrangement_origins = allocator.alloc(layout.ArrangementItem, count) catch return;
    const primary = server.effectivePrimaryOutput();
    var selected_is_main = false;
    var index: usize = 0;
    it = server.heads.iterator(.forward);
    while (it.next()) |head| {
        const box = arrangeable(head) orelse continue;
        const name = allocator.dupe(u8, std.mem.span(head.wlr_output.name)) catch return;
        out.arrangement_names[index] = name;
        // The mode as the screen stands: a portrait screen reads tall.
        var mode_w: i32 = 0;
        var mode_h: i32 = 0;
        head.wlr_output.transformedResolution(&mode_w, &mode_h);
        const selected = std.mem.eql(u8, name, selected_name);
        const is_main = if (primary) |output| output.head == head else false;
        out.arrangement_items[index] = .{
            .x = box.x,
            .y = box.y,
            .width = box.width,
            .height = box.height,
            .label = name,
            .detail = std.fmt.allocPrint(allocator, "{d} × {d}", .{ mode_w, mode_h }) catch "",
            .primary = is_main,
            .partitions = partitions(allocator, head, mode_w) catch &.{},
            .edit_partitions = selected and !head.split.custom,
        };
        if (selected) {
            out.arrangement_selected = index;
            selected_is_main = is_main;
        }
        index += 1;
    }
    @memcpy(out.arrangement_origins, out.arrangement_items);
    // A tall arrangement (stacked, or portrait screens) gets a taller canvas.
    var min_x: i32 = std.math.maxInt(i32);
    var min_y: i32 = std.math.maxInt(i32);
    var max_x: i32 = std.math.minInt(i32);
    var max_y: i32 = std.math.minInt(i32);
    for (out.arrangement_items) |item| {
        min_x = @min(min_x, item.x);
        min_y = @min(min_y, item.y);
        max_x = @max(max_x, item.x + item.width);
        max_y = @max(max_y, item.y + item.height);
    }
    const canvas_height: f32 = if (3 * (max_y - min_y) > 2 * (max_x - min_x)) 280 else 220;

    var hint = valueWidget(if (count > 1)
        i18n.tr("Drag displays to match your desk. Click one to edit it.")
    else if (out.arrangement_items[0].edit_partitions)
        i18n.tr("Drag a divider to resize the virtual monitors.")
    else
        i18n.tr("Edit custom rectangles in the configuration file."));
    hint.kind.text.font_size = 12;
    hint.width = .{ .flex = 1 };
    out.main_text_children = .{
        labelWidget(i18n.tr("Main display")),
        valueWidget(if (selected_is_main) i18n.tr("Desktop icons appear on this display.") else i18n.tr("Where desktop icons appear.")),
    };
    out.main_text_children[1].kind.text.font_size = 12;
    out.main_row_children = .{
        .{ .kind = .container, .direction = .column, .gap = 4, .width = .{ .flex = 1 }, .children = &out.main_text_children },
        .{ .name = "make_main", .kind = .{ .button = .{ .label = i18n.tr("Make main display"), .owner = out, .on_click = &onMakeMain } }, .height = .{ .fixed = 32 } },
    };
    // The selected display is already main: nothing to offer.
    out.main_row_count = if (selected_is_main or out.arrangement_selected == null) 1 else 2;
    out.arrangement_children = .{
        panel.sectionTitle(i18n.tr("Arrangement")),
        hint,
        .{ .name = "arrangement", .kind = .{ .arrangement = .{ .items = out.arrangement_items, .selected = out.arrangement_selected } }, .width = .{ .percent = 1 }, .height = .{ .fixed = canvas_height } },
        .{ .kind = .container, .direction = .row, .@"align" = .center, .gap = 12, .children = out.main_row_children[0..out.main_row_count] },
    };
    out.has_arrangement = true;
}

fn arrangeable(head: *Head) ?wlr.Box {
    const output = head.outputs.first() orelse return null;
    if (!output.isAvailable()) return null;
    var box: wlr.Box = undefined;
    output.server.output_layout.getBox(output.wlr_output, &box);
    if (box.width <= 0 or box.height <= 0) return null;
    const offset = auto_place.offsetOf(output);
    box.x -= offset[0];
    box.y -= offset[1];
    if (head.split_width) |width| {
        box.width = width;
        var views = head.outputs.iterator(.forward);
        while (views.next()) |view| box.height = @max(box.height, view.cached_box.y + view.cached_box.height - box.y);
    }
    return box;
}

fn partitions(a: std.mem.Allocator, head: *Head, width: i32) ![]layout.ArrangementPartition {
    if (!head.isSplit()) return &.{};
    const result = try a.alloc(layout.ArrangementPartition, head.split.count);
    for (head.split.slice(), result, 0..) |rect, *part, i| {
        const scale = head.split.scales[i] orelse head.wlr_output.scale;
        part.* = .{
            .left = @floatCast(rect.x),
            .top = @floatCast(rect.y),
            .right = @floatCast(rect.x + rect.width),
            .bottom = @floatCast(rect.y + rect.height),
            .min_width = split.min_width * scale / @as(f32, @floatFromInt(@max(1, width))),
            .label = try std.fmt.allocPrint(a, "{d}", .{i + 1}),
        };
    }
    return result;
}

fn onMakeMain(owner: ?*anyopaque, _: usize) void {
    const out: *Section = @ptrCast(@alignCast(owner orelse return));
    out.make_main = true;
}

fn arrangementData(out: *Section) ?*layout.ArrangementData {
    if (!out.has_arrangement or out.arrangement_children[2].kind != .arrangement) return null;
    return &out.arrangement_children[2].kind.arrangement;
}

/// After a drop: every display's new position, shifted so the arrangement
/// starts at 0,0 (X11 has no negative screen coordinates). Section-arena memory.
pub fn pendingArrangement(out: *Section) ?[]Output.Placement {
    const data = arrangementData(out) orelse return null;
    if (data.drag != null) return null;
    var moved = false;
    var min_x: i32 = std.math.maxInt(i32);
    var min_y: i32 = std.math.maxInt(i32);
    for (data.items, out.arrangement_origins) |item, origin| {
        if (item.x != origin.x or item.y != origin.y) moved = true;
        min_x = @min(min_x, item.x);
        min_y = @min(min_y, item.y);
    }
    if (!moved) return null;
    // Once: the rebuild that follows applying it starts from the new layout.
    @memcpy(out.arrangement_origins, data.items);
    const server = out.cc.server;
    const placements = out.arena.allocator().alloc(Output.Placement, data.items.len) catch return null;
    for (data.items, out.arrangement_names, placements) |item, name, *placement| {
        const head = controls.find(server, name) orelse return null;
        const output = head.outputs.first() orelse return null;
        const offset = auto_place.offsetOf(output);
        placement.* = .{ .output = output, .x = item.x - min_x + offset[0], .y = item.y - min_y + offset[1] };
    }
    return placements;
}

pub fn pendingDivider(out: *Section) ?split.Patch {
    const data = arrangementData(out) orelse return null;
    if (data.drag != null) return null;
    const index = data.changed_partitions orelse return null;
    data.changed_partitions = null;
    const name = out.arrangement_names[index];
    const head = controls.find(out.cc.server, name) orelse return null;
    var value = head.split;
    if (value.custom or value.count != data.items[index].partitions.len) return null;
    for (data.items[index].partitions, 0..) |part, i| {
        value.rects[i].x = @round(@as(f64, part.left) * 1e6) / 1e6;
        value.rects[i].width = @round(@as(f64, part.right) * 1e6) / 1e6 - value.rects[i].x;
    }
    var text: std.Io.Writer.Allocating = .init(out.arena.allocator());
    split.writePercentages(&value, &text.writer) catch return null;
    return .{ .output = name, .split = text.toOwnedSlice() catch return null, .save = true };
}

/// The output name of a display picked in the arrangement.
pub fn pendingArrangementSelection(out: *Section) ?[]const u8 {
    const data = arrangementData(out) orelse return null;
    const selected = data.selected orelse return null;
    if (data.drag != null or selected == out.arrangement_selected or selected >= out.arrangement_names.len) return null;
    out.arrangement_selected = selected;
    return out.arrangement_names[selected];
}

pub fn pendingMakeMain(out: *Section) bool {
    defer out.make_main = false;
    return out.has_arrangement and out.make_main;
}
