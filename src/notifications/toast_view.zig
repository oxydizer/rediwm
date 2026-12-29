//! Classic toast widget construction, typography and age formatting.
//! No scene nodes, notification manager or event ownership.
const std = @import("std");
const i18n = @import("i18n");
const ui = @import("ui");
const theme = ui.theme;
const Widget = ui.layout.Widget;
const Content = @import("content.zig").Content;
const body_size = 13;
const max_body_lines = 4;
pub const Callback = *const fn (?*anyopaque, usize) void;
pub const Callbacks = struct { close: Callback, action: Callback };
pub const Tree = struct {
    arena: std.heap.ArenaAllocator,
    root: Widget,
    age: *Widget,
    icon: *Widget,
    close: *Widget,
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
    const header = try a.alloc(Widget, 3);
    header[0] = .{
        .kind = .{ .text = .{
            .content = if (data.summary.len > 0) data.summary else if (data.app_name.len > 0) data.app_name else i18n.tr("Notification"),
            .font_size = 15,
            .weight = 600,
            .color = tokens.notification_fg orelse tokens.window_fg,
        } },
        .width = .{ .flex = 1 },
    };
    header[1] = .{
        .kind = .{ .text = .{ .content = i18n.tr("now"), .font_size = 11, .color = tokens.notification_dim orelse tokens.window_dim } },
        .width = .{ .fixed = ageWidth() },
    };
    header[2] = .{
        .kind = .{ .button = .{
            .variant = .chrome,
            .icon = .close,
            .owner = owner,
            .id = 999999,
            .on_click = callbacks.close,
        } },
        .automation_id = "close",
        .width = .{ .fixed = 24 },
        .height = .{ .fixed = 24 },
    };
    const lines = try bodyLines(a, data.body, @max(1, width - 104));
    var action_count: usize = 0;
    for (data.actions) |act| {
        if (!std.mem.eql(u8, act.key, "default")) action_count += 1;
    }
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
    const root_children = try a.alloc(Widget, 2);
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
        .@"align" = .center,
        .gap = 16,
        .width = .{ .fixed = width },
        .children = root_children,
    };
    return .{ .arena = arena, .root = root, .age = &header[1], .icon = &tile_children[0], .close = &header[2] };
}

/// Room for the longest age, so a passing minute does not move the header.
fn ageWidth() f32 {
    var width: f32 = 52;
    for ([_][]const u8{ i18n.tr("now"), i18n.tr("{count}m ago"), i18n.tr("{count}h ago") }) |format| {
        var buffer: [64]u8 = undefined;
        const text = i18n.fmt(&buffer, format, .{ .count = @as(i64, 59) }) catch continue;
        width = @max(width, @ceil(ui.measure.textNatural(text, .sans, 400, 11).w));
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
