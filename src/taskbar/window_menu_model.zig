//! The window menu both desktops show for a window: its rows and their order,
//! labels, size and look. The desktop supplies the facts and runs the action.
const std = @import("std");
const ui = @import("ui");
const i18n = @import("i18n");
const interaction_surface = ui.interaction_surface;

pub const Action = enum {
    /// This window only, as Super+Ctrl+V.
    float_window,
    tile_window,
    /// A choice saved for the window's app.
    always_float_app,
    always_tile_app,
    forget_app,
    /// Checked while the window is Always on Top.
    always_on_top,
    close,
    force_close,

    pub fn label(action: Action) []const u8 {
        return switch (action) {
            .float_window => i18n.tr("Float"),
            .tile_window => i18n.tr("Tile"),
            .always_float_app => i18n.tr("Always float this app"),
            .always_tile_app => i18n.tr("Always tile this app"),
            .forget_app => i18n.tr("Forget choice for this app"),
            .always_on_top => i18n.tr("Always on Top"),
            .close => i18n.tr("Close"),
            .force_close => i18n.tr("Force Close"),
        };
    }

    /// These rows need the wide menu.
    pub fn floating(action: Action) bool {
        return switch (action) {
            .float_window, .tile_window, .always_float_app, .always_tile_app, .forget_app => true,
            .always_on_top, .close, .force_close => false,
        };
    }
};

pub const Facts = struct {
    /// Where the window's workspace tiles; null elsewhere.
    tiling: ?Tiling = null,
    /// Always on Top applies to the window.
    stacks: bool = true,

    pub const Tiling = struct {
        /// Dialogs and fixed-size windows cannot tile, so they get no
        /// Float/Tile row.
        can_toggle: bool,
        floats: bool,
        /// Null when no choice can be saved for the window's app.
        app: ?App,
    };
    pub const App = struct { saved: ?bool };
};

pub const Rows = struct {
    items: [6]Action = undefined,
    len: usize = 0,

    pub fn init(facts: Facts) Rows {
        var rows: Rows = .{};
        if (facts.tiling) |tiling| {
            if (tiling.can_toggle) rows.add(if (tiling.floats) .tile_window else .float_window);
            if (tiling.app) |app| {
                rows.add(if (app.saved orelse false) .always_tile_app else .always_float_app);
                if (app.saved != null) rows.add(.forget_app);
            }
        }
        if (facts.stacks) rows.add(.always_on_top);
        rows.add(.close);
        rows.add(.force_close);
        return rows;
    }

    fn add(self: *Rows, action: Action) void {
        self.items[self.len] = action;
        self.len += 1;
    }

    pub fn slice(self: *const Rows) []const Action {
        return self.items[0..self.len];
    }

    pub fn width(self: *const Rows) i32 {
        for (self.slice()) |action| if (action.floating()) return wide;
        return narrow;
    }
};

pub const narrow = 216;
pub const wide = 248;
pub const padding = 6;
pub const row_height = 32;
/// Between rows; its middle holds the separator line.
pub const gap = 7;

pub fn height(count: i32) i32 {
    return padding * 2 + row_height * count + gap * (count - 1);
}

pub const Row = struct {
    label: []const u8,
    hovered: bool,
    /// Reads as the chosen one of several rows; a toggle only shows its check.
    selected: bool = false,
    separator: bool,
    checked: bool = false,
    /// Keeps the label clear of a check, shown or not.
    checkable: bool = false,
    danger: bool = false,
    glow: interaction_surface.ProximitySample,

    pub fn of(action: Action, on_top: bool) Row {
        return .{
            .label = action.label(),
            .hovered = false,
            .separator = false,
            .checked = action == .always_on_top and on_top,
            .checkable = action == .always_on_top,
            .danger = action == .force_close,
            .glow = interaction_surface.inactive_sample,
        };
    }
};

/// `rect` is the row in the menu, whose palette the renderer has.
pub fn paintRow(renderer: *ui.paint.Renderer, menu_width: f32, rect: interaction_surface.Rect, row: Row) void {
    const palette = renderer.palette.?;
    if (row.separator) renderer.fillRect(12, rect.y - 4, @max(0, menu_width - 24), 1, .{ .color = palette.border_soft });
    const widget: ui.layout.Widget = .{
        .kind = .{ .row = .{ .state = if (row.hovered) .hover else .idle, .selected = row.selected } },
        .computed_x = rect.x,
        .computed_y = rect.y,
        .computed_width = rect.w,
        .computed_height = rect.h,
        .proximity = .{
            .rect = .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = rect.h },
            .distance = row.glow.distance,
            .x = row.glow.x,
            .y = row.glow.y,
        },
    };
    ui.paint.paint(&widget, renderer);
    renderer.drawText(18, rect.y, @max(0, menu_width - @as(f32, if (row.checkable) 58 else 36)), row_height, .{ .content = row.label, .font_size = palette.font_size, .color = if (row.danger) palette.danger else palette.window_fg });
    if (row.checked) renderer.drawIcon(menu_width - 34, rect.y + 8, 16, 16, .{ .id = .checkmark, .color = palette.accent });
}

test "rows follow the workspace, the saved choice and what the window can do" {
    const t = std.testing;
    const plain: Rows = .init(.{});
    try t.expectEqualSlices(Action, &.{ .always_on_top, .close, .force_close }, plain.slice());
    try t.expectEqual(@as(i32, 216), plain.width());
    const tiled: Rows = .init(.{ .tiling = .{ .can_toggle = true, .floats = false, .app = .{ .saved = true } } });
    try t.expectEqualSlices(Action, &.{ .float_window, .always_tile_app, .forget_app, .always_on_top, .close, .force_close }, tiled.slice());
    try t.expectEqual(@as(i32, 248), tiled.width());
    const dialog: Rows = .init(.{ .tiling = .{ .can_toggle = false, .floats = true, .app = .{ .saved = null } } });
    try t.expectEqualSlices(Action, &.{ .always_float_app, .always_on_top, .close, .force_close }, dialog.slice());
    const unsaved: Rows = .init(.{ .tiling = .{ .can_toggle = true, .floats = true, .app = null }, .stacks = false });
    try t.expectEqualSlices(Action, &.{ .tile_window, .close, .force_close }, unsaved.slice());
}
