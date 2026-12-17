//! The Item dropdown: one item per catalogue group, with the few tokens that
//! matter most for it (the rest are behind More…) and the widget factory
//! page that shows it, if one does. Only depends on `ui` and the factory's
//! pages.
const std = @import("std");
const ui = @import("ui");
const catalogue = ui.theme_catalogue;
const pages = @import("../widget_factory/pages.zig");
const Group = catalogue.Group;

pub const Item = struct {
    group: Group,
    /// 2 to 5 keys, all in `group`.
    keys: []const []const u8,
    /// The factory page that shows the item, or null when only the preview
    /// session does (compositor surfaces).
    preview: ?pages.Id = null,
};

pub const items = [_]Item{
    .{ .group = .palette, .keys = &.{ "accent", "bg", "fg", "surface", "border" }, .preview = .buttons },
    .{ .group = .typography, .keys = &.{ "font", "font_size", "app_text_size", "radius", "radius_lg" }, .preview = .text },
    .{ .group = .window_titlebar, .keys = &.{ "window_bg", "window_fg", "chrome_height", "window_close_hover" } },
    .{ .group = .window_frame, .keys = &.{ "window_border", "window_border_hover", "window_border_width", "shadow" } },
    .{ .group = .lighting, .keys = &.{ "border_glow_enabled", "border_glow", "button_hover_glow_enabled", "relief_light_angle" }, .preview = .relief },
    .{ .group = .controls, .keys = &.{ "field_bg", "field_border", "toggle_on", "slider_track", "button_relief" }, .preview = .choice },
    .{ .group = .dialogs, .keys = &.{ "dialog_backdrop", "dialog_title_size", "dialog_inset_radius", "dialog_frame_relief" }, .preview = .buttons },
    .{ .group = .taskbar, .keys = &.{ "taskbar_bg", "taskbar_size", "taskbar_radius", "taskbar_chip_relief" } },
    .{ .group = .start_menu, .keys = &.{ "start_menu_bg", "start_menu_border", "start_menu_selected_bg", "start_menu_radius" } },
    .{ .group = .dock, .keys = &.{ "dock_bg", "dock_border", "dock_radius", "dock_item_bg" } },
    .{ .group = .switcher, .keys = &.{ "switcher_bg", "switcher_fg", "switcher_selected_border", "switcher_radius" } },
    .{ .group = .popups, .keys = &.{ "popup_bg", "popup_border", "popup_radius", "popup_card_bg" } },
    .{ .group = .notifications, .keys = &.{ "notification_bg", "notification_fg", "notification_border", "notification_radius" } },
    .{ .group = .apps, .keys = &.{ "app_bg", "app_fg", "app_sidebar", "app_sidebar_fg", "app_item_selected" }, .preview = .lists },
    .{ .group = .settings, .keys = &.{ "settings_card_bg", "settings_card_radius", "settings_title_size", "settings_card_relief" }, .preview = .ranges },
    .{ .group = .desktop, .keys = &.{ "desktop_fg", "desktop_selection", "desktop_text_size", "desktop_text_shadow" } },
    .{ .group = .lock, .keys = &.{ "lock_bg", "lock_fg", "lock_dim", "lock_wallpaper_opacity" } },
    .{ .group = .screenshot, .keys = &.{ "screenshot_shade", "screenshot_border", "screenshot_fg" } },
    .{ .group = .terminal, .keys = &.{ "terminal_bg", "terminal_fg", "terminal_cursor", "terminal_red", "terminal_blue" } },
};

/// The item for `group`.
pub fn of(group: Group) *const Item {
    for (&items) |*item| if (item.group == group) return item;
    unreachable;
}

test "one item per group, each key in its own group" {
    try std.testing.expectEqual(std.enums.values(Group).len, items.len);
    for (std.enums.values(Group)) |group| _ = of(group);
    for (items) |item| {
        try std.testing.expect(item.keys.len >= 2 and item.keys.len <= 5);
        for (item.keys) |key| {
            const entry = catalogue.find(key) orelse {
                std.debug.print("unknown key {s}\n", .{key});
                return error.UnknownKey;
            };
            std.testing.expectEqual(item.group, entry.group) catch |err| {
                std.debug.print("{s} is in {s}, not {s}\n", .{ key, @tagName(entry.group), @tagName(item.group) });
                return err;
            };
        }
    }
}
