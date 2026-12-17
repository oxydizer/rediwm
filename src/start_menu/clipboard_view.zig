//! The launcher's shell widgets, arranged for pinned and recent selections.
//! All preview text and pixels belong to the tree so removal and asynchronous
//! thumbnail completion never leave a stale slice in a closing panel.
const std = @import("std");
const i18n = @import("i18n");
const tr = i18n.tr;
const ui = @import("ui");
const Allocator = std.mem.Allocator;
const Widget = ui.layout.Widget;
const Theme = ui.theme.Theme;
const Icon = ui.layout.IconId;
const history = @import("../clipboard_history.zig");
const StartMenu = @import("StartMenu.zig");
const actions = @import("menu_clipboard.zig");
const view = @import("menu_view.zig");

pub fn build(menu: *StartMenu, a: Allocator, theme: Theme) !Widget {
    const picker = &menu.clipboard_picker;
    const width = menu.layoutWidth();
    const search = try view.searchField(a, picker.text(), menu.query_cursor, menu.query_anchor, tr("Search clipboard history…"), StartMenu.onQueryChanged, theme);
    var children: std.ArrayList(Widget) = .empty;
    try children.append(a, try title(menu, a, theme));
    try children.append(a, search);
    try children.append(a, try body(menu, a, theme, width));
    if (width >= 400) {
        try children.append(a, view.hairline(theme));
        try children.append(a, try footer(a, theme, width, picker.searching));
    }
    return view.panel(try children.toOwnedSlice(a), width, theme);
}

fn title(menu: *StartMenu, a: Allocator, theme: Theme) !Widget {
    const shortcut = try a.dupe(u8, @import("menu_commands.zig").shortcut(menu.server, a, .toggle_clipboard));
    if (shortcut.len == 1 or (shortcut.len > 1 and shortcut[shortcut.len - 2] == '+')) {
        const letter = &shortcut[shortcut.len - 1];
        letter.* = std.ascii.toUpper(letter.*);
    }
    return .{
        .kind = .container,
        .width = .{ .percent = 1 },
        .@"align" = .center,
        .padding = .{ .left = 19, .right = 14, .top = 12 },
        .gap = 10,
        .children = try a.dupe(Widget, &.{
            icon(.paste, theme.accent, 23),
            .{ .kind = .{ .text = .{ .content = tr("Clipboard"), .color = theme.fg, .font_size = theme.settings_title_size, .weight = 600 } }, .width = .{ .flex = 1 } },
            keycap(shortcut, theme),
            button(menu, 0, .close, tr("Close"), actions.close),
        }),
    };
}

fn body(menu: *StartMenu, a: Allocator, theme: Theme, width: f32) !Widget {
    const picker = &menu.clipboard_picker;
    const entries = menu.server.clipboard_history.entries();
    const query = std.mem.trim(u8, picker.text(), " \t");
    var rows: std.ArrayList(Widget) = .empty;
    var ids: std.ArrayList(usize) = .empty;
    var pins: std.ArrayList(*const history.Entry) = .empty;
    var recent: std.ArrayList(*const history.Entry) = .empty;
    for (entries) |*entry| {
        if (query.len != 0) {
            const content = if (entry.kind == .png) tr("PNG image") else entry.bytes;
            if (!ui.fold.contains(content[0..@min(content.len, 8192)], query, .{})) continue;
        }
        const group = if (entry.pinned) &pins else &recent;
        try group.append(a, entry);
    }
    const groups = .{
        .{ pins.items, picker.collapsed_pins, true },
        .{ recent.items, picker.collapsed_recent, false },
    };
    inline for (groups) |group| {
        const items, const collapsed, _ = group;
        if (!collapsed) for (items) |entry| try ids.append(a, entry.id);
    }
    picker.visible = ids.items;
    if (std.mem.indexOfScalar(usize, ids.items, picker.selected orelse 0) == null) {
        picker.selected = if (ids.items.len > 0) ids.items[0] else null;
    }
    inline for (groups) |group| {
        const items, const collapsed, const pinned = group;
        if (items.len > 0) {
            try rows.append(a, try heading(menu, a, theme, pinned, collapsed, items.len));
            if (!collapsed) for (items) |entry| try rows.append(a, try row(menu, a, theme, entry.*, width));
        }
    }
    if (rows.items.len == 0) {
        try rows.append(a, try view.note(a, if (entries.len == 0) tr("Copy text, files or an image to get started.") else tr("No matching items"), theme));
    }
    return .{
        .kind = .{ .scroll_container = .{} },
        .direction = .column,
        .width = .{ .percent = 1 },
        .height = .{ .flex = 1 },
        .gap = 3,
        .padding = .{ .left = view.body_pad_x, .right = view.body_pad_x, .bottom = 10 },
        .children = try rows.toOwnedSlice(a),
    };
}

fn heading(menu: *StartMenu, a: Allocator, theme: Theme, pinned: bool, collapsed: bool, count: usize) !Widget {
    const label = try std.fmt.allocPrint(a, "{s}  ({d})", .{ if (pinned) tr("Pinned") else tr("Recent"), count });
    return .{
        .kind = .{ .row = .{ .owner = menu, .id = @intFromBool(pinned), .on_click = actions.collapse } },
        .@"align" = .center,
        .width = .{ .percent = 1 },
        .height = .{ .fixed = 34 },
        .padding = .{ .left = 10, .right = 14 },
        .gap = 10,
        .children = try a.dupe(Widget, &.{
            icon(if (pinned) .pin else .clock, if (pinned) theme.accent else theme.dim, 17),
            .{ .kind = .{ .text = .{ .content = label, .color = theme.fg, .font_size = theme.title_size, .weight = 600 } }, .width = .{ .flex = 1 } },
            icon(if (collapsed) .chevron_down else .chevron_up, theme.dim, 13),
        }),
    };
}

fn icon(id: Icon, color: [4]f32, size: f32) Widget {
    return .{ .kind = .{ .icon = .{ .id = id, .color = color } }, .width = .{ .fixed = size }, .height = .{ .fixed = size } };
}

fn button(menu: *StartMenu, id: usize, glyph: Icon, label: []const u8, callback: view.Callback) Widget {
    return .{
        .kind = .{ .button = .{
            .owner = menu,
            .id = id,
            .on_click = callback,
            .variant = if (glyph == .paste) .primary else .ghost,
            .icon = glyph,
            .label = label,
            .icon_scale = 0.56,
            .size = .sm,
        } },
        .width = .{ .fixed = 30 },
        .height = .{ .fixed = 30 },
    };
}

fn row(menu: *StartMenu, a: Allocator, theme: Theme, entry: history.Entry, width: f32) !Widget {
    const selected = menu.clipboard_picker.selected == entry.id;
    var children: std.ArrayList(Widget) = .empty;
    const preview = try describe(a, entry);
    if (width >= 360) {
        if (entry.thumbnail) |pixels| {
            try children.append(a, .{
                .kind = .{ .image = .{ .pixels = try a.dupe(u32, pixels), .width = history.thumb_width, .height = history.thumb_height, .radius = theme.radius } },
                .width = .{ .fixed = history.thumb_width / 2 },
                .height = .{ .fixed = history.thumb_height / 2 },
            });
        } else {
            try children.append(a, .{
                .kind = .{ .rect = .{ .color = theme.surface_hover, .radius = theme.radius } },
                .@"align" = .center,
                .justify = .center,
                .width = .{ .fixed = 34 },
                .height = .{ .fixed = 32 },
                .children = try a.dupe(Widget, &.{icon(preview.glyph, theme.fg, 18)}),
            });
        }
    }
    const labels = try a.alloc(Widget, if (preview.detail.len == 0) 1 else 2);
    labels[0] = .{ .kind = .{ .text = .{
        .content = preview.label,
        .color = theme.fg,
        .font_size = theme.font_size,
        .sensitive = true,
        .highlight_query = menu.clipboard_picker.text(),
    } } };
    if (labels.len > 1) labels[1] = .{ .kind = .{ .text = .{ .content = preview.detail, .color = theme.dim, .font_size = theme.app_status_size, .sensitive = true } } };
    try children.append(a, .{
        .kind = .container,
        .direction = .column,
        .@"align" = .stretch,
        .gap = 1,
        .width = .{ .flex = 1 },
        .children = labels,
    });
    if (width >= (if (selected) @as(f32, 540) else 400)) {
        var time: [64]u8 = undefined;
        const stamp = ui.value_format.dateTime(entry.timestamp, &time, menu.server.config.region.timeFormat());
        var now: [64]u8 = undefined;
        const today = ui.value_format.dateTime(@import("c").time(null), &now, menu.server.config.region.timeFormat());
        const label = if (stamp.len > 11 and today.len > 11 and std.mem.eql(u8, stamp[0..10], today[0..10]))
            try std.fmt.allocPrint(a, "{s} {s}", .{ tr("Today"), stamp[11..] })
        else
            try a.dupe(u8, stamp);
        try children.append(a, .{ .kind = .{ .text = .{ .content = label, .font_size = theme.app_status_size, .color = theme.dim } } });
    }
    var pin = button(menu, entry.id, .pin, if (entry.pinned) tr("Unpin") else tr("Pin"), actions.pin);
    pin.kind.button.selected = entry.pinned;
    if (selected and width >= 300) {
        try children.append(a, .{
            .kind = .container,
            .@"align" = .center,
            .gap = 3,
            .children = try a.dupe(Widget, &.{
                button(menu, entry.id, .paste, tr("Paste"), actions.paste),
                button(menu, entry.id, .copy, tr("Copy again"), actions.copy),
                pin,
                button(menu, entry.id, .trash, tr("Delete"), actions.remove),
            }),
        });
    } else try children.append(a, pin);
    return .{
        .name = "clipboard_row",
        .kind = .{ .row = .{ .owner = menu, .id = entry.id, .on_click = actions.paste, .selected = selected, .hover_with_children = true } },
        .@"align" = .center,
        .gap = 10,
        .padding = .{ .left = 10, .right = 6 },
        .width = .{ .percent = 1 },
        .height = .{ .fixed = if (labels.len > 1) 52 else 41 },
        .children = try children.toOwnedSlice(a),
    };
}

const Description = struct { glyph: Icon, label: []const u8, detail: []const u8 = "" };

fn describe(a: Allocator, entry: history.Entry) !Description {
    const bytes = entry.bytes;
    if (entry.kind == .png) {
        const width = std.mem.readInt(u32, bytes[16..20], .big);
        const height = std.mem.readInt(u32, bytes[20..24], .big);
        var buf: [32]u8 = undefined;
        return .{
            .glyph = .region,
            .label = tr("PNG image"),
            .detail = try std.fmt.allocPrint(a, "{d} × {d}  ·  {s}", .{ width, height, ui.value_format.formatSize(@intCast(bytes.len), &buf) }),
        };
    }
    var lines = std.mem.tokenizeAny(u8, bytes, "\r\n");
    const first = lines.next() orelse return .{ .glyph = .edit, .label = tr("Blank text") };
    const second = lines.next();
    const link = std.mem.startsWith(u8, first, "https://") or std.mem.startsWith(u8, first, "http://");
    const file = entry.kind == .files or first[0] == '/';
    return .{
        .glyph = if (link) .globe else if (file) .folder else if (second != null) .terminal else .edit,
        .label = try line(a, first, entry.kind == .files),
        .detail = if (second) |more| try line(a, more, entry.kind == .files) else "",
    };
}

fn line(a: Allocator, bytes: []const u8, file: bool) ![]const u8 {
    const decoded = if (file and bytes.len <= 4096) @import("../files/clipboard.zig").decodeLocalPath(a, bytes) catch bytes else bytes;
    const text = if (std.unicode.utf8ValidateSlice(decoded)) decoded else bytes;
    var len = @min(256, text.len);
    while (len > 0 and len < text.len and text[len] & 0xc0 == 0x80) len -= 1;
    const label = try a.dupe(u8, text[0..len]);
    for (label) |*char| if (char.* < ' ') {
        char.* = ' ';
    };
    return label;
}

fn keycap(label: []const u8, theme: Theme) Widget {
    return .{ .kind = .{ .text = .{ .content = label, .color = theme.fg, .font_size = theme.app_status_size, .pill = true } } };
}

fn footer(a: Allocator, theme: Theme, width: f32, searching: bool) !Widget {
    var hints: std.ArrayList(Widget) = .empty;
    const pin = tr("Pin / unpin");
    for ([_][2][]const u8{ .{ "↑ ↓", tr("Navigate") }, .{ "Enter", tr("Paste") }, .{ "Ctrl+C", tr("Copy again") }, .{ if (searching) "Ctrl+P" else "P", pin }, .{ "Del", tr("Delete") } }, 0..) |hint, i| {
        if (width < 600 and (i == 0 or i == 2)) continue;
        try hints.append(a, .{
            .kind = .container,
            .@"align" = .center,
            .gap = 5,
            .children = try a.dupe(Widget, &.{
                keycap(hint[0], theme),
                .{ .kind = .{ .text = .{ .content = hint[1], .color = theme.dim, .font_size = theme.app_status_size } } },
            }),
        });
    }
    return .{
        .kind = .container,
        .width = .{ .percent = 1 },
        .@"align" = .center,
        .justify = .space_between,
        .padding = ui.layout.Edges.xy(16, 12),
        .children = try hints.toOwnedSlice(a),
    };
}
