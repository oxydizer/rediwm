//! The start menu's view of one running application (`menu_view.Spec.windows`):
//! a back row, its open windows with Float/Tile and Close buttons, and window
//! manager actions. Pure, like `menu_view.zig`; `menu_windows.zig` feeds it.

const i18n = @import("i18n");
const std = @import("std");
const Allocator = std.mem.Allocator;
const ui = @import("ui");
const layout = ui.layout;
const Widget = layout.Widget;
const Theme = ui.theme.Theme;

pub const Window = struct {
    title: []const u8,
    /// "WS 2 · Tiled · Focused".
    detail: []const u8,
    focused: bool = false,
    /// Null when the window cannot switch between floating and tiled here.
    floating: ?bool = null,
};

pub const Action = enum { new_window, move_here, toggle_split, close_all };

pub const ActionRow = struct {
    action: Action,
    label: []const u8,
    /// A keyboard shortcut, drawn faint on the right.
    hint: []const u8 = "",
};

pub const Callback = *const fn (owner: ?*anyopaque, id: usize) void;

pub const Callbacks = struct {
    back: Callback,
    focus: Callback,
    toggle_float: Callback,
    close: Callback,
    action: Callback,
};

pub const Spec = struct {
    /// The app's result index (its icon) and name.
    app_index: usize,
    app_name: []const u8,
    fallback_icon: layout.IconId = .generic,
    windows: []const Window,
    actions: []const ActionRow,
    /// Keyboard selection over the windows, then the actions.
    selected: ?usize = 0,
    /// Actions per line: the centred launcher lays them out two by two.
    action_columns: usize = 1,
    preview_cards: bool = false,
    preview_band: ?layout.Underlay = null,
    callbacks: Callbacks,
};

pub const row_height: f32 = 44;
const control_size: f32 = 26;
const control_gap: f32 = 4;
const card_control_inset: f32 = 7;
pub fn cardHeight(width: f32) f32 {
    // Reserve enough height for a 16:9 window to reach both sides. Portrait
    // windows still letterbox; no preview is stretched or cut to fit.
    return @max(148, @ceil(width * 9 / 16));
}
pub const icon_size: f32 = 28;

pub fn rowCount(spec: Spec) usize {
    return spec.windows.len + spec.actions.len;
}

/// The children of the body's scroll container.
pub fn build(a: Allocator, owner: ?*anyopaque, spec: Spec, theme: Theme, available_width: f32) ![]Widget {
    var kids: std.ArrayList(Widget) = .empty;
    if (!spec.preview_cards) try kids.append(a, try backRow(a, owner, spec, theme));
    if (!spec.preview_cards) try kids.append(a, try openWindowsHeading(a, theme, 0, null));
    for (spec.windows, 0..) |window, i| {
        // Scroll placement reuses the measured child height. A spacer
        // separates cards without a child margin that would be reapplied.
        if (spec.preview_cards and i != 0) try kids.append(a, .{ .kind = .container, .height = .{ .fixed = 4 } });
        try kids.append(a, if (spec.preview_cards)
            try windowCard(a, owner, spec, window, i, theme, cardHeight(available_width))
        else
            try windowRow(a, owner, spec, window, i, theme));
    }
    if (!spec.preview_cards and spec.actions.len > 0) {
        try kids.append(a, .{ .kind = .container, .height = .{ .fixed = 6 } });
        try kids.append(a, try heading(a, i18n.tr("Window Manager"), theme));
        if (spec.action_columns > 1) {
            var start: usize = 0;
            while (start < spec.actions.len) : (start += spec.action_columns) {
                const line = try a.alloc(Widget, @min(spec.action_columns, spec.actions.len - start));
                for (line, 0..) |*cell, i| {
                    cell.* = try actionRow(a, owner, spec, spec.actions[start + i], start + i, theme);
                    cell.width = .{ .flex = 1 };
                }
                try kids.append(a, .{ .name = "action_line", .kind = .container, .direction = .row, .gap = 6, .width = .{ .percent = 1 }, .children = line });
            }
        } else for (spec.actions, 0..) |action, i| try kids.append(a, try actionRow(a, owner, spec, action, i, theme));
    }
    return kids.toOwnedSlice(a);
}

fn rowStyles(theme: Theme, selected: bool) struct { base: layout.RectStyle, hover: layout.RectStyle } {
    return .{
        .base = .{ .color = .{ 0, 0, 0, 0 }, .radius = theme.radius },
        .hover = .{
            .color = if (selected) theme.start_menu_selected_bg else theme.surface_hover,
            .radius = theme.radius,
            .border_width = 1,
            .border_color = if (selected) withAlpha(theme.accent, 0.55) else theme.border_soft,
        },
    };
}

pub fn backRow(a: Allocator, owner: ?*anyopaque, spec: Spec, theme: Theme) !Widget {
    const styles = rowStyles(theme, false);
    var children: std.ArrayList(Widget) = .empty;
    try children.appendSlice(a, &.{
        .{ .kind = .{ .icon = .{ .id = .chevron_left, .color = theme.dim } }, .width = .{ .fixed = 14 }, .height = .{ .fixed = 14 } },
        .{ .kind = .{ .image = .{ .radius = 7, .fallback_icon = spec.fallback_icon } }, .width = .{ .fixed = 32 }, .height = .{ .fixed = 32 } },
        .{ .kind = .{ .text = .{ .content = spec.app_name, .font_size = 14, .weight = 600, .color = theme.fg } }, .width = .{ .flex = 1 } },
    });
    if (!spec.preview_cards) try children.append(a, try countLabel(a, spec.windows.len, theme));
    return .{
        .name = "drill_back",
        .kind = .{ .row = .{
            .owner = owner,
            .id = spec.app_index,
            .on_click = spec.callbacks.back,
            .background = styles.base,
            .hover_background = styles.hover,
        } },
        .direction = .row,
        .@"align" = .center,
        .gap = 10,
        .padding = .{ .left = 6, .right = 10 },
        .width = .{ .percent = 1 },
        .height = .{ .fixed = 48 },
        .children = try children.toOwnedSlice(a),
    };
}

fn countLabel(a: Allocator, count: usize, theme: Theme) !Widget {
    const text = try i18n.allocPrint(a, i18n.trn("{count} window", "{count} windows", count), .{ .count = count });
    return .{
        .name = "drill_window_count",
        .kind = .{ .text = .{ .content = text, .font_size = 10.5, .family = .mono, .color = theme.accent } },
    };
}

pub fn openWindowsHeading(a: Allocator, theme: Theme, inset: f32, count: ?usize) !Widget {
    var row = try heading(a, i18n.tr("Open Windows"), theme);
    row.name = "drill_open_windows";
    row.padding.left += inset;
    row.padding.right = inset + card_control_inset;
    if (count) |n| {
        row.gap = 8;
        row.children = try a.dupe(Widget, &.{
            row.children[0],
            .{
                .name = "drill_action_hint",
                .kind = .{ .text = .{ .content = "", .font_size = 11.5, .right_aligned = true, .color = theme.dim } },
                .width = .{ .flex = 1 },
                .height = .{ .fixed = 20 },
            },
            try countLabel(a, n, theme),
        });
    }
    return row;
}

pub fn appHeader(a: Allocator, owner: ?*anyopaque, spec: Spec, theme: Theme, body_inset: f32) !Widget {
    var back = try backRow(a, owner, spec, theme);
    back.kind.row.hover_with_children = true;
    back.padding.right = body_inset + card_control_inset;
    if (spec.actions.len > 0) {
        // The row owns the entire hover surface. Nested buttons still win
        // hit testing before the Back action on the enclosing row.
        const children = try a.alloc(Widget, back.children.len + 1);
        @memcpy(children[0..back.children.len], back.children);
        children[children.len - 1] = try actionButtons(a, owner, spec);
        back.children = children;
    }
    return .{
        .name = "drill_header",
        .kind = .container,
        .direction = .row,
        .@"align" = .center,
        .width = .{ .percent = 1 },
        .height = .{ .fixed = 48 },
        .children = try a.dupe(Widget, &.{back}),
    };
}

/// The general input dispatcher retains row hover on pointer leave. This
/// header ends its hover immediately, including when a child held it.
pub fn clearAppHeaderHover(dispatcher: *ui.input.Dispatcher) void {
    var hovered = dispatcher.hovered;
    while (hovered) |widget| : (hovered = widget.parent) {
        if (std.mem.eql(u8, widget.name orelse "", "drill_header")) {
            dispatcher.setHovered(null);
            return;
        }
    }
}

fn heading(a: Allocator, label: []const u8, theme: Theme) !Widget {
    return .{
        .name = "section_heading",
        .kind = .container,
        .direction = .row,
        .@"align" = .center,
        .padding = .{ .left = 6, .right = 6 },
        .width = .{ .percent = 1 },
        .height = .{ .fixed = 26 },
        .children = try a.dupe(Widget, &.{.{ .kind = .{ .text = .{ .content = label, .font_size = 11.5, .weight = 600, .color = theme.dim } } }}),
    };
}

fn windowCard(a: Allocator, owner: ?*anyopaque, spec: Spec, window: Window, index: usize, theme: Theme, height: f32) !Widget {
    const selected = spec.selected == index;
    const styles = rowStyles(theme, selected);
    var controls: std.ArrayList(Widget) = .empty;
    try controls.append(a, .{ .kind = .container, .width = .{ .flex = 1 } });
    if (window.floating) |floating| try controls.append(a, iconButton(
        "window_float",
        if (floating) .desktop_tiles else .desktop_canvas,
        if (floating) i18n.tr("Tile window") else i18n.tr("Float window"),
        owner,
        index,
        spec.callbacks.toggle_float,
    ));
    try controls.append(a, iconButton("window_close", .close, i18n.tr("Close window"), owner, index, spec.callbacks.close));
    for (controls.items[1..]) |*control| control.kind.button.variant = .secondary;
    return .{
        .name = "drill_window",
        .kind = .{ .row = .{
            .owner = owner,
            .id = index,
            .on_click = spec.callbacks.focus,
            .selected = selected,
            .background = .{ .color = theme.surface, .radius = theme.radius, .border_width = 1, .border_color = theme.border_soft },
            .hover_background = styles.hover,
        } },
        .direction = .column,
        .@"align" = .stretch,
        .padding = .{ .left = 7, .right = card_control_inset, .top = 6, .bottom = 6 },
        .width = .{ .percent = 1 },
        .height = .{ .fixed = height },
        .underlay = spec.preview_band,
        .children = try a.dupe(Widget, &.{
            .{ .name = "preview_controls", .kind = .container, .direction = .row, .gap = control_gap, .height = .{ .fixed = control_size }, .children = try controls.toOwnedSlice(a) },
            .{ .kind = .container, .direction = .row, .@"align" = .center, .justify = .center, .height = .{ .flex = 1 }, .children = try a.dupe(Widget, &.{
                .{ .kind = .{ .icon = .{ .id = spec.fallback_icon, .color = theme.dim } }, .width = .{ .fixed = 27 }, .height = .{ .fixed = 27 } },
            }) },
            .{ .name = "preview_caption", .kind = .container, .direction = .column, .@"align" = .stretch, .height = .{ .fixed = 34 }, .children = try a.dupe(Widget, &.{
                .{ .kind = .{ .text = .{ .content = window.title, .font_size = 13, .weight = 600, .color = theme.fg } }, .height = .{ .fixed = 18 } },
                .{ .kind = .{ .text = .{ .content = window.detail, .font_size = 10.5, .family = .mono, .color = if (window.focused) theme.accent else theme.dim } }, .height = .{ .fixed = 16 } },
            }) },
        }),
    };
}

fn windowRow(a: Allocator, owner: ?*anyopaque, spec: Spec, window: Window, index: usize, theme: Theme) !Widget {
    const selected = spec.selected == index;
    const styles = rowStyles(theme, selected);
    var kids: std.ArrayList(Widget) = .empty;
    try kids.append(a, try leadingIcon(a, .maximize, if (window.focused) theme.accent else theme.dim, 12));
    try kids.append(a, .{
        .kind = .container,
        .direction = .column,
        .gap = 1,
        .@"align" = .stretch,
        .width = .{ .flex = 1 },
        .children = try a.dupe(Widget, &.{
            .{ .kind = .{ .text = .{ .content = window.title, .font_size = 13, .color = theme.fg } } },
            .{ .kind = .{ .text = .{ .content = window.detail, .font_size = 10.5, .family = .mono, .color = if (window.focused) theme.accent else theme.dim } } },
        }),
    });
    if (window.floating) |floating| try kids.append(a, iconButton(
        "window_float",
        if (floating) .desktop_tiles else .desktop_canvas,
        if (floating) i18n.tr("Tile window") else i18n.tr("Float window"),
        owner,
        index,
        spec.callbacks.toggle_float,
    ));
    try kids.append(a, iconButton("window_close", .close, i18n.tr("Close window"), owner, index, spec.callbacks.close));
    return .{
        .name = "drill_window",
        .kind = .{ .row = .{
            .owner = owner,
            .id = index,
            .on_click = spec.callbacks.focus,
            .selected = selected,
            .background = styles.base,
            .hover_background = styles.hover,
        } },
        .direction = .row,
        .@"align" = .center,
        .gap = 6,
        .padding = .{ .left = 4, .right = 6 },
        .width = .{ .percent = 1 },
        .height = .{ .fixed = row_height },
        .children = try kids.toOwnedSlice(a),
    };
}

fn actionIcon(action: Action) layout.IconId {
    return switch (action) {
        .new_window => .plus,
        .move_here => .squares,
        .toggle_split => .desktop_tiles,
        .close_all => .close,
    };
}

fn actionButtons(a: Allocator, owner: ?*anyopaque, spec: Spec) !Widget {
    var buttons: std.ArrayList(Widget) = .empty;
    // Keep the two rightmost columns paired with Float/Tile and Close.
    const order = [_]Action{ .move_here, .toggle_split, .new_window, .close_all };
    for (order) |action| {
        for (spec.actions, 0..) |row, index| {
            if (row.action != action) continue;
            var button = iconButton("drill_window_action", actionIcon(action), row.label, owner, index, spec.callbacks.action);
            button.kind.button.variant = .secondary;
            button.kind.button.destructive = action == .close_all;
            button.kind.button.selected = spec.selected == spec.windows.len + index;
            try buttons.append(a, button);
        }
    }
    const width = @as(f32, @floatFromInt(buttons.items.len)) * control_size +
        @as(f32, @floatFromInt(buttons.items.len -| 1)) * control_gap;
    return .{
        .name = "drill_actions",
        .kind = .container,
        .direction = .row,
        .@"align" = .center,
        .gap = control_gap,
        .width = .{ .fixed = width },
        .height = .{ .fixed = control_size },
        .children = try buttons.toOwnedSlice(a),
    };
}

/// Explain a hovered or keyboard-selected icon using spare space in the
/// heading. There is no separate action row or idle label.
pub fn syncActionHint(root: *Widget) bool {
    var controls: []Widget = &.{};
    var hint: ?*Widget = null;
    for (root.children) |*child| {
        const name = child.name orelse continue;
        if (std.mem.eql(u8, name, "drill_header")) {
            for (child.children[0].children) |*item| {
                if (std.mem.eql(u8, item.name orelse "", "drill_actions")) controls = item.children;
            }
        }
        if (std.mem.eql(u8, name, "drill_open_windows") and child.children.len == 3)
            hint = &child.children[1];
    }
    const label_widget = hint orelse return false;
    var label: []const u8 = "";
    for (controls) |*button| {
        const data = button.kind.button;
        if (data.selected) label = data.label;
    }
    for (controls) |*button| {
        const data = button.kind.button;
        if (data.state == .hover or data.state == .press) {
            label = data.label;
            break;
        }
    }
    if (std.mem.eql(u8, label_widget.kind.text.content, label)) return false;
    label_widget.kind.text.content = label;
    label_widget.markPaintDirty();
    return true;
}

fn actionRow(a: Allocator, owner: ?*anyopaque, spec: Spec, row: ActionRow, index: usize, theme: Theme) !Widget {
    const selected = spec.selected == spec.windows.len + index;
    const styles = rowStyles(theme, selected);
    const danger = row.action == .close_all;
    const icon = actionIcon(row.action);
    var kids: std.ArrayList(Widget) = .empty;
    try kids.append(a, try leadingIcon(a, icon, if (danger) theme.danger else theme.dim, 14));
    try kids.append(a, .{ .kind = .{ .text = .{ .content = row.label, .font_size = 13, .color = if (danger) theme.danger else theme.fg } }, .width = .{ .flex = 1 } });
    if (row.hint.len > 0) try kids.append(a, .{ .kind = .{ .text = .{ .content = row.hint, .font_size = 10.5, .family = .mono, .color = theme.faint } } });
    return .{
        .name = "drill_action",
        .kind = .{ .row = .{
            .owner = owner,
            .id = index,
            .on_click = spec.callbacks.action,
            .selected = selected,
            .background = styles.base,
            .hover_background = styles.hover,
        } },
        .direction = .row,
        .@"align" = .center,
        .gap = 6,
        .padding = .{ .left = 4, .right = 12 },
        .width = .{ .percent = 1 },
        .height = .{ .fixed = 38 },
        .children = try kids.toOwnedSlice(a),
    };
}

/// An icon centred in a fixed column, so rows line their text up.
fn leadingIcon(a: Allocator, icon: layout.IconId, color: [4]f32, size: f32) !Widget {
    return .{
        .kind = .container,
        .direction = .row,
        .@"align" = .center,
        .justify = .center,
        .width = .{ .fixed = 26 },
        .height = .{ .fixed = 26 },
        .children = try a.dupe(Widget, &.{.{ .kind = .{ .icon = .{ .id = icon, .color = color } }, .width = .{ .fixed = size }, .height = .{ .fixed = size } }}),
    };
}

fn iconButton(name: []const u8, icon: layout.IconId, label: []const u8, owner: ?*anyopaque, id: usize, on_click: Callback) Widget {
    return .{
        .name = name,
        .kind = .{ .button = .{
            .label = label,
            .icon = icon,
            .icon_scale = 0.55,
            .variant = .ghost,
            .size = .sm,
            .owner = owner,
            .id = id,
            .on_click = on_click,
        } },
        .width = .{ .fixed = control_size },
        .height = .{ .fixed = control_size },
    };
}

fn withAlpha(color: [4]f32, alpha: f32) [4]f32 {
    return .{ color[0], color[1], color[2], alpha };
}

/// "WS 2 · Tiled · Focused": where a window is and how it is placed.
pub fn detail(buf: []u8, workspace: ?u8, floating: ?bool, minimized: bool, focused: bool) []const u8 {
    var w = std.Io.Writer.fixed(buf);
    var first = true;
    const parts = [_]?[]const u8{
        if (workspace) |_| "" else null,
        if (minimized) i18n.tr("Minimized") else if (floating) |state| (if (state) i18n.tr("Floating") else i18n.tr("Tiled")) else null,
        if (focused) i18n.tr("Focused") else null,
    };
    for (parts, 0..) |part, i| {
        const text = part orelse continue;
        if (!first) w.writeAll(" · ") catch break;
        first = false;
        if (i == 0) {
            var ws_buf: [24]u8 = undefined;
            // i18n: short for workspace, as in "WS 2".
            w.writeAll(i18n.fmt(&ws_buf, i18n.tr("WS {number}"), .{ .number = workspace.? }) catch "") catch break;
        } else w.writeAll(text) catch break;
    }
    return buf[0..w.end];
}

test "window details join what is known" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("WS 2 · Tiled · Focused", detail(&buf, 2, false, false, true));
    try std.testing.expectEqualStrings("Floating", detail(&buf, null, true, false, false));
    try std.testing.expectEqualStrings("WS 1 · Minimized", detail(&buf, 1, false, true, false));
    try std.testing.expectEqualStrings("", detail(&buf, null, null, false, false));
}

/// Up and down through the windows, then the actions.
pub fn moveSelection(spec: Spec, delta: isize) ?usize {
    const count = rowCount(spec);
    if (count == 0) return null;
    const cur: isize = @intCast(spec.selected orelse return 0);
    return @intCast(std.math.clamp(cur + delta, 0, @as(isize, @intCast(count - 1))));
}
