//! Production power card tree and layout, shared by both compositor hosts.
const std = @import("std");
const platform = @import("platform");
const i18n = @import("i18n");
const ui = @import("ui");
const layout = ui.layout;
const theme = ui.theme;
const text_mod = ui.text;
const power_session = @import("session/power.zig");

const icon_size: f32 = 32;
pub const tile_width: f32 = 128;
pub const tile_height: f32 = 128;
pub const tile_gap: f32 = 20;
const panel_padding: f32 = 32;
pub const panel_radius: f32 = 16;

/// The theme's straight corners: the panel's, and three quarters for the tiles
/// and the selection outline (the same ratio as their radii). Zero is rounded.
pub fn panelBevel() f32 {
    return @max(0, theme.global.power_menu_bevel);
}

pub fn tileBevel() f32 {
    return panelBevel() * 0.75;
}

const label_size: f32 = 15;
const uptime_size: f32 = 13;
pub const panel_width: f32 = panel_padding * 2 + tile_width * tiles.len + tile_gap * (tiles.len - 1);

// The generic layout engine measures text width at scale 1, but font hinting
// at other output scales can round a run's advance a pixel or two wider than
// that. Every other label has slack around it to absorb this; the uptime
// label is flush against the panel's right edge with none, so it needs an
// explicit margin or it clips into an ellipsis on scaled outputs.
const uptime_width_slack: f32 = 4;

const Tile = struct {
    name: []const u8,
    icon: layout.IconId,
    label: i18n.Message,
    action: @import("config").keybinds.Action,
    // Null for tiles that don't go through logind (Lock, Log Out) and are
    // always offered; set for tiles whose availability tracks a
    // power_session.Manager capability.
    power_kind: ?power_session.Kind = null,
};

// Order matches how the menu reads left to right.
pub const tiles = [_]Tile{
    .{ .name = "lock", .icon = .lock, .label = i18n.msg("Lock"), .action = .lock_screen },
    .{ .name = "logout", .icon = .logout, .label = i18n.msg("Log Out"), .action = .quit },
    .{ .name = "restart", .icon = .reboot, .label = i18n.msg("Restart"), .action = .reboot, .power_kind = .reboot },
    .{ .name = "suspend", .icon = .@"suspend", .label = i18n.msg("Suspend"), .action = .@"suspend", .power_kind = .@"suspend" },
    .{ .name = "poweroff", .icon = .power, .label = i18n.msg("Power Off"), .action = .poweroff, .power_kind = .poweroff },
};

pub fn buildTree(menu: anytype, click: *const fn (?*anyopaque, usize) void) void {
    const tokens = theme.global;
    for (tiles, 0..) |tile, i| {
        const base = layout.RectStyle{
            .color = .{ 0, 0, 0, 0 },
            .radius = 12,
            .bevel = tileBevel(),
            .border_width = 2,
            .border_color = tokens.border_soft,
        };
        menu.tile_pairs[i] = .{
            .{
                .kind = .{ .icon = .{ .id = tile.icon, .color = tokens.fg } },
                .width = .{ .fixed = icon_size },
                .height = .{ .fixed = icon_size },
            },
            .{ .kind = .{ .text = .{ .content = tile.label.get(), .font_size = label_size, .color = tokens.fg } } },
        };
        menu.cards[i] = .{
            .name = tile.name,
            .kind = .{ .row = .{ .owner = menu, .id = i, .on_click = click, .background = base } },
            .direction = .column,
            .@"align" = .center,
            .justify = .center,
            .gap = 22,
            .width = .{ .flex = 1 },
            .height = .{ .fixed = tile_height },
            .children = &menu.tile_pairs[i],
        };
    }
    menu.header_children = .{
        .{ .kind = .{ .icon = .{ .id = .clock, .color = tokens.window_fg } }, .width = .{ .fixed = 15 }, .height = .{ .fixed = 15 } },
        .{ .kind = .{ .text = .{ .content = i18n.tr("Uptime unavailable"), .font_size = uptime_size, .color = tokens.window_fg } } },
    };
    menu.root_children = .{
        .{ .kind = .container, .direction = .row, .@"align" = .center, .justify = .end, .gap = 10, .height = .{ .fixed = 20 }, .children = &menu.header_children },
        .{ .kind = .container, .direction = .row, .gap = tile_gap, .height = .{ .fixed = tile_height }, .children = &menu.cards },
    };
    menu.root = .{
        .kind = .{ .rect = .{ .color = tokens.window_bg, .radius = panel_radius, .bevel = panelBevel(), .border_width = 1, .border_color = tokens.border } },
        .direction = .column,
        .@"align" = .stretch,
        .gap = 20,
        .padding = .{ .top = 20, .bottom = panel_padding, .left = panel_padding, .right = panel_padding },
        .width = .{ .fixed = panel_width },
        .height = .auto,
        .children = &menu.root_children,
    };
    _ = updateUptime(menu);
    menu.root.linkParents();
}

pub fn arrange(menu: anytype, width: i32, height: i32) struct { width: f32, height: f32 } {
    const target_width: f32 = @max(1, @min(panel_width, @as(f32, @floatFromInt(width)) - 40));
    // Stack cards on narrow outputs instead of clipping the rightmost actions.
    const narrow = target_width < 460;
    menu.root_children[1].direction = if (narrow) .column else .row;
    menu.root_children[1].@"align" = .stretch;
    menu.root_children[1].height = .{ .fixed = if (narrow) tiles.len * 72 + (tiles.len - 1) * 10 else tile_height };
    menu.root_children[1].gap = if (narrow) 10 else tile_gap;
    for (&menu.cards) |*card| {
        card.width = if (narrow) .auto else .{ .flex = 1 };
        card.height = .{ .fixed = if (narrow) 72 else tile_height };
        card.direction = if (narrow) .row else .column;
    }
    menu.root_children[1].children = &menu.cards;
    menu.root.width = .{ .fixed = target_width };
    ui.measure.measure(&menu.root, target_width, @floatFromInt(height));
    const target_height = menu.root.computed_height;
    ui.arrange.arrange(&menu.root, 0, 0, target_width, target_height);

    return .{ .width = target_width, .height = target_height };
}
pub fn updateUptime(menu: anytype) bool {
    var timespec: std.posix.timespec = undefined;
    if (std.posix.errno(std.posix.system.clock_gettime(platform.system.boot_clock, &timespec)) != .SUCCESS) return false;
    const minutes = @divTrunc(@max(0, timespec.sec), 60);
    if (menu.uptime_minutes == minutes) return false;
    menu.uptime_minutes = minutes;
    const content = i18n.fmt(&menu.uptime_text, i18n.tr("Uptime {hours}h {minutes}m"), .{ .hours = @divTrunc(minutes, 60), .minutes = @mod(minutes, 60) }) catch i18n.tr("Uptime unavailable");
    menu.header_children[1].kind.text.content = content;
    const natural = text_mod.measureWidth(content, .manrope, uptime_size, 1.0) catch 0;
    menu.header_children[1].min_width = @as(f32, @floatFromInt(natural)) + uptime_width_slack;
    return true;
}
