//! Classic toast widget construction, typography and age formatting.
//! No scene nodes, notification manager or event ownership.
const std = @import("std");
const i18n = @import("i18n");
const ui = @import("ui");
const theme = ui.theme;
const Widget = ui.layout.Widget;
const Content = @import("content.zig").Content;
const typography = @import("typography.zig");
const action_layout = @import("card_actions.zig");
const body_size = typography.body_size;
const max_body_lines = typography.toast_body_lines;
pub const Callback = *const fn (?*anyopaque, usize) void;
pub const Callbacks = struct { close: Callback, action: Callback };
pub const Tree = struct {
    arena: std.heap.ArenaAllocator,
    root: Widget,
    age: *Widget,
    icon: *Widget,
    close: *Widget,
    default: ?*Widget = null,
};

pub fn build(allocator: std.mem.Allocator, data: Content, icon: anytype, urgency: u8, width: f32, owner: ?*anyopaque, callbacks: Callbacks) !Tree {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const tokens = theme.global;

    // A generous icon tile beside the text, like the other charcoal shell panels.
    const tile_children = try a.alloc(Widget, 1);
    tile_children[0] = .{
        .kind = .{ .image = .{
            .pixels = if (data.image) |img| img.pixels else if (icon) |entry| entry.pixels else null,
            .width = if (data.image) |img| img.width else if (icon) |entry| entry.size else 0,
            .height = if (data.image) |img| img.height else if (icon) |entry| entry.size else 0,
            .radius = 6,
            .fallback_icon = .notification,
        } },
        .width = .{ .fixed = 40 },
        .height = .{ .fixed = 40 },
    };
    const plan = action_layout.Plan.init(data.actions, data.actions.len);
    // Preserve readable content at the pre-existing tiny-output fallback.
    const rail = plan.default_index != null and width >= 220;
    const header = try a.alloc(Widget, if (rail) 2 else 3);
    header[0] = .{
        .kind = .{ .text = .{
            .content = if (data.summary.len > 0) data.summary else if (data.app_name.len > 0) data.app_name else i18n.tr("Notification"),
            .font_size = typography.title_size,
            .weight = 600,
            .color = tokens.notification_fg orelse tokens.window_fg,
        } },
        .width = .{ .flex = 1 },
    };
    header[1] = .{
        .kind = .{ .text = .{ .content = i18n.tr("now"), .font_size = typography.metadata_size, .color = tokens.notification_dim orelse tokens.window_dim } },
        .width = .{ .fixed = ageWidth() },
    };
    const close: Widget = .{
        .kind = .{ .button = .{
            .variant = if (rail) .ghost else .chrome,
            .icon = .close,
            .icon_scale = if (rail) action_layout.glyph_scale else 0.5,
            .owner = owner,
            .id = 999999,
            .on_click = callbacks.close,
        } },
        .automation_id = "close",
        .width = .{ .fixed = if (rail) action_layout.visual_side else 24 },
        .height = .{ .fixed = if (rail) action_layout.visual_side else 24 },
    };
    if (!rail) header[2] = close;
    const lines = try bodyLines(a, data.body, @max(1, width - 104 - (if (rail) action_layout.visual_side + 16 else 0)));
    const action_count = plan.named_count;
    const content = try a.alloc(Widget, 1 + lines.len + @as(usize, if (action_count > 0) 1 else 0));
    content[0] = .{
        .kind = .container,
        .direction = .row,
        .gap = 6,
        .@"align" = .center,
        .width = .{ .percent = 1 },
        .children = header,
    };
    for (lines, 0..) |line, i| {
        content[i + 1] = .{
            .kind = .{ .text = .{ .content = line, .font_size = body_size, .color = tokens.notification_dim orelse tokens.window_dim } },
            .width = .{ .percent = 1 },
        };
    }
    if (action_count > 0) {
        const buttons = try a.alloc(Widget, action_count);
        var j: usize = 0;
        for (data.actions, 0..) |act, i| {
            if (std.mem.eql(u8, act.key, "default")) continue;
            buttons[j] = .{
                .kind = .{ .button = .{ .label = act.label, .owner = owner, .id = i, .on_click = callbacks.action } },
                .width = .{ .flex = 1 },
            };
            j += 1;
        }
        content[content.len - 1] = .{
            .kind = .container,
            .direction = .row,
            .gap = 8,
            .width = .{ .percent = 1 },
            .children = buttons,
        };
    }
    const root_children = try a.alloc(Widget, if (rail) 3 else 2);
    root_children[0] = .{
        .kind = .{ .rect = .{ .color = tokens.notification_icon_bg orelse tokens.surface, .radius = 10 } },
        .padding = ui.layout.Edges.all(8),
        .width = .{ .fixed = 56 },
        .height = .{ .fixed = 56 },
        .children = tile_children,
    };
    root_children[1] = .{
        .kind = .container,
        .direction = .column,
        .gap = 5,
        .width = .{ .flex = 1 },
        .children = content,
    };

    var close_widget: ?*Widget = if (rail) null else &header[2];
    var default_widget: ?*Widget = null;
    if (rail) {
        const widgets = try a.alloc(Widget, 2);
        widgets[0] = close;
        const index = plan.default_index.?;
        widgets[1] = .{
            .kind = .{ .button = .{
                .variant = .ghost,
                .size = .sm,
                .label = @import("center_view.zig").defaultActionLabel(data.actions[index].label),
                .icon = .open,
                .icon_color = tokens.accent,
                .icon_scale = action_layout.glyph_scale,
                .owner = owner,
                .id = index,
                .on_click = callbacks.action,
            } },
            .automation_id = "default-action",
            .width = .{ .fixed = action_layout.visual_side },
            .height = .{ .fixed = action_layout.visual_side },
        };
        root_children[2] = .{
            .kind = .container,
            .direction = .column,
            .gap = action_layout.inset,
            .width = .{ .fixed = action_layout.visual_side },
            .children = widgets,
        };
        close_widget = &widgets[0];
        default_widget = &widgets[1];
    }

    const border_col = if (urgency == 2)
        [4]f32{ 0.95, 0.25, 0.25, 0.95 } // Urgent red
    else
        tokens.notification_border orelse tokens.border;

    const root: Widget = .{
        .kind = .{ .rect = .{
            .color = tokens.notification_bg orelse tokens.window_bg,
            .radius = tokens.notification_radius,
            .border_width = if (urgency == 2) 2 else 1,
            .border_color = border_col,
        } },
        .direction = .row,
        .padding = ui.layout.Edges.all(16),
        .@"align" = if (rail) .start else .center,
        .gap = 16,
        .width = .{ .fixed = width },
        .children = root_children,
    };
    return .{ .arena = arena, .root = root, .age = &header[1], .icon = &tile_children[0], .close = close_widget.?, .default = default_widget };
}

/// Room for the longest age, so a passing minute does not move the header.
fn ageWidth() f32 {
    var width: f32 = 52;
    for ([_][]const u8{ i18n.tr("now"), i18n.tr("{count}m ago"), i18n.tr("{count}h ago") }) |format| {
        var buffer: [64]u8 = undefined;
        const text = i18n.fmt(&buffer, format, .{ .count = @as(i64, 59) }) catch continue;
        width = @max(width, @ceil(ui.measure.textNatural(text, .sans, 400, typography.metadata_size).w));
    }
    return width;
}

pub fn ageMinute(now_ms: i64, created_at_ms: i64) i64 {
    return @max(0, @divTrunc(now_ms - created_at_ms, 60000));
}
pub fn ageLabel(buffer: []u8, minute: i64) []const u8 {
    return if (minute == 0) i18n.tr("now") else i18n.fmt(buffer, if (minute < 60) i18n.tr("{count}m ago") else i18n.tr("{count}h ago"), .{
        .count = if (minute < 60) minute else @divTrunc(minute, 60),
    }) catch i18n.tr("earlier");
}
pub fn palette() theme.Theme {
    var colors = theme.global;
    colors.fg = colors.notification_fg orelse colors.fg;
    colors.dim = colors.notification_dim orelse colors.dim;
    colors.window_fg = colors.notification_fg orelse colors.window_fg;
    colors.window_dim = colors.notification_dim orelse colors.window_dim;
    return colors;
}
/// The body's lines, at most `max_body_lines`; the last ends in an ellipsis
/// when there is more text. Slices of `text` except for that one.
fn bodyLines(allocator: std.mem.Allocator, text: []const u8, width: f32) ![][]const u8 {
    var wrapped = ui.measure.TextLines.init(.{ .content = text, .font_size = body_size, .color = theme.global.window_dim }, width, 1);
    var list: std.ArrayList([]const u8) = .empty;
    while (list.items.len < max_body_lines) {
        const line = wrapped.next() orelse break;
        const cut = list.items.len + 1 == max_body_lines and std.mem.trim(u8, wrapped.remaining, " \n").len > 0;
        try list.append(allocator, if (cut) try std.mem.concat(allocator, u8, &.{ line, "…" }) else line);
    }
    return list.toOwnedSlice(allocator);
}

test "a toast body wraps with and without spaces and marks what it cuts" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const english = try bodyLines(arena.allocator(), "This is a notification with a fairly long body text that wraps.", 200);
    try std.testing.expect(english.len >= 2);
    for (english) |line| try std.testing.expect(!std.mem.endsWith(u8, line, "…"));

    const chinese = "系统更新已下载完成，将在下次重新启动计算机时安装。请在安装之前保存所有打开的文件。";
    const lines = try bodyLines(arena.allocator(), chinese ++ chinese ++ chinese ++ chinese ++ chinese ++ chinese, 200);
    try std.testing.expectEqual(max_body_lines, lines.len);
    try std.testing.expect(std.mem.endsWith(u8, lines[max_body_lines - 1], "…"));
    try std.testing.expectEqualStrings(chinese, (try bodyLines(arena.allocator(), chinese, 10_000))[0]);
}

test "Classic age and notification palette keep the existing display policy" {
    const t = std.testing;
    const saved = theme.global;
    defer theme.global = saved;
    theme.global.notification_fg = .{ 0.1, 0.2, 0.3, 0.4 };
    theme.global.notification_dim = .{ 0.5, 0.6, 0.7, 0.8 };
    const colors = palette();
    try t.expectEqualDeep(theme.global.notification_fg.?, colors.fg);
    try t.expectEqualDeep(theme.global.notification_fg.?, colors.window_fg);
    try t.expectEqualDeep(theme.global.notification_dim.?, colors.dim);
    try t.expectEqualDeep(theme.global.notification_dim.?, colors.window_dim);
    try t.expectEqual(@as(i64, 0), ageMinute(900, 1000));
    try t.expectEqual(@as(i64, 1), ageMinute(61000, 1000));
    var shown: [96]u8 = undefined;
    var expected: [96]u8 = undefined;
    try t.expectEqualStrings(i18n.tr("now"), ageLabel(&shown, 0));
    try t.expectEqualStrings(try i18n.fmt(&expected, i18n.tr("{count}m ago"), .{ .count = @as(i64, 59) }), ageLabel(&shown, 59));
    try t.expectEqualStrings(try i18n.fmt(&expected, i18n.tr("{count}h ago"), .{ .count = @as(i64, 2) }), ageLabel(&shown, 120));
}

test "Classic toast builds a compact default control under X without consuming a named row" {
    const t = std.testing;
    const noop = struct {
        fn click(_: ?*anyopaque, _: usize) void {}
    }.click;
    const actions = [_]@import("content.zig").ActionPair{
        .{ .key = "archive", .label = "Archive" },
        .{ .key = "default", .label = "Activate" },
        .{ .key = "reply", .label = "Reply" },
    };
    const data: Content = .{
        .app_name = "Browser",
        .app_icon = "",
        .summary = "Synthetic notification",
        .body = "A notification body that occupies its own text column.",
        .actions = &actions,
    };
    var tree = try build(t.allocator, data, @as(?struct { pixels: []const u32, size: i32 }, null), 1, 480, null, .{ .close = noop, .action = noop });
    defer tree.arena.deinit();
    tree.root.linkParents();
    ui.measure.measure(&tree.root, 480, 2000);
    ui.arrange.arrange(&tree.root, 0, 0, 480, tree.root.computed_height);
    const open = tree.default orelse return error.MissingDefaultAction;
    try t.expectEqual(@as(?ui.layout.IconId, .open), open.kind.button.icon);
    try t.expectEqualStrings("Activate", open.kind.button.label);
    try t.expectEqual(@as(usize, 1), open.kind.button.id);
    try t.expectEqual(tree.close.computed_x, open.computed_x);
    try t.expectEqual(tree.close.computed_y + tree.close.computed_height + action_layout.inset, open.computed_y);
    try t.expectEqual(action_layout.visual_side, open.computed_width);
    try t.expectEqual(action_layout.visual_side, open.computed_height);
    try t.expect(ui.input.hitTest(&tree.root, open.computed_x + open.computed_width / 2, open.computed_y + open.computed_height / 2) == open);
    try t.expect(ui.input.hitTest(&tree.root, tree.close.computed_x + tree.close.computed_width / 2, tree.close.computed_y + tree.close.computed_height / 2) == tree.close);
    const text_column = &tree.root.children[1];
    const named = text_column.children[text_column.children.len - 1].children;
    try t.expectEqual(@as(usize, 2), named.len);
    try t.expectEqual(@as(usize, 0), named[0].kind.button.id);
    try t.expectEqual(@as(usize, 2), named[1].kind.button.id);
    try t.expectEqual(named[0].computed_y, named[1].computed_y);
    try t.expect(text_column.computed_x + text_column.computed_width < open.computed_x);
    for ([_]f32{ 1, 1.25, 1.5 }) |scale| {
        const w = ui.text.devicePixels(480, scale);
        const h = ui.text.devicePixels(@intFromFloat(@ceil(tree.root.computed_height)), scale);
        const pixels = try t.allocator.alloc(u32, @intCast(w * h));
        defer t.allocator.free(pixels);
        @memset(pixels, 0);
        var renderer = ui.paint.Renderer.init(pixels, w, h, scale);
        renderer.palette = theme.global;
        ui.paint.paintTree(&tree.root, &renderer);
        const x: usize = @intCast(ui.text.devicePixels(@intFromFloat(open.computed_x + open.computed_width / 2), scale));
        const y: usize = @intCast(ui.text.devicePixels(@intFromFloat(open.computed_y + open.computed_height / 2), scale));
        try t.expect(pixels[y * @as(usize, @intCast(w)) + x] != 0);
    }
}
