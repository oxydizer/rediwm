//! The `rediwm-share-picker --xdpw-dmenu` window: a list of sources to share,
//! in the app kit's window host. Labels stay opaque; the selected stdin line
//! is returned unchanged. The layout constants are part of the test contract
//! in tests/screencast.py.
const std = @import("std");
const i18n = @import("i18n");
const c = @import("c_gfx");
const sources = @import("sources.zig");
const cairo = @import("ui").cairo;
const ui_button = @import("ui").widgets.button;
const ui_theme = @import("ui").theme;

pub const window_w: i32 = 420;
pub const window_h: i32 = 320;
pub const header_h: i32 = 64;
pub const row_h: i32 = 44;
pub const pad: i32 = 16;

const Point = struct { x: f64, y: f64 };

pub fn run(init: std.process.Init, labels: []const []const u8) !sources.Decision {
    var app: App = .{ .labels = labels };
    try @import("app_kit").window.run(App, &app, init, .{
        .display_name = init.minimal.environ.getPosix("REDIWM_PICKER_DISPLAY"),
        .app_id = "rediwm-share-picker",
        .default_width = window_w,
        .default_height = window_h,
        .min_width = 320,
        .min_height = 200,
    });
    return app.decision;
}

const App = struct {
    labels: []const []const u8,
    /// Cancelled unless a row is chosen before the window closes.
    decision: sources.Decision = .cancel,
    hover: ?usize = null,
    selected: usize = 0,
    /// Where the pointer is, while it is over the window.
    pointer: ?Point = null,
    // What the host reads and sets (app_kit/window.zig).
    w: i32 = window_w,
    h: i32 = window_h,
    scale: i32 = 1,
    density: f64 = 1,
    dirty: bool = true,
    closed: bool = false,
    suspended: bool = false,
    focused: bool = false,
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,

    pub fn getTitle(_: *const App) [*:0]const u8 {
        return i18n.trZ("Share screen");
    }

    pub fn requestClose(self: *App) void {
        self.closed = true;
    }

    pub fn setSuspended(self: *App, suspended: bool) void {
        self.suspended = suspended;
    }

    pub fn cancelDrag(_: *App) void {}

    pub fn resize(self: *App, width: i32, height: i32) void {
        self.w = width;
        self.h = @max(header_h + row_h, height);
        self.dirty = true;
    }

    fn rowRect(self: *const App, index: usize) ui_button.Rect {
        const y = header_h + @as(i32, @intCast(index)) * row_h + 4;
        return .{
            .x = @floatFromInt(pad - 4),
            .y = @floatFromInt(y),
            .w = @floatFromInt(self.w - pad * 2 + 8),
            .h = @floatFromInt(row_h - 8),
        };
    }

    fn rowAt(self: *const App, y: f64) ?usize {
        if (y < @as(f64, @floatFromInt(header_h))) return null;
        const row: usize = @intFromFloat((y - @as(f64, @floatFromInt(header_h))) / @as(f64, @floatFromInt(row_h)));
        return if (row < self.labels.len) row else null;
    }

    /// How near the pointer is to a row, for the row's border glow.
    fn rowProximity(self: *const App, index: usize, point: ?Point) ui_button.ProximitySample {
        const at = point orelse return .{ .distance = std.math.inf(f32), .x = 0, .y = 0 };
        return ui_button.sampleProximity(self.rowRect(index), @floatCast(at.x), @floatCast(at.y), .{
            .x = 0,
            .y = @floatFromInt(header_h),
            .w = @floatFromInt(self.w),
            .h = @floatFromInt(@max(0, self.h - header_h)),
        });
    }

    /// Whether any row's glow differs between the two pointer positions.
    fn glowChanged(self: *const App, from: ?Point, to: Point) bool {
        const reach = ui_theme.global.border_glow_reach;
        if (!ui_theme.global.button_hover_glow_enabled or reach <= 0) return false;
        for (self.labels, 0..) |_, index| {
            if (@min(self.rowProximity(index, from).distance, self.rowProximity(index, to).distance) <= reach) return true;
        }
        return false;
    }

    pub fn handleMotion(self: *App, x: f64, y: f64) void {
        const to: Point = .{ .x = x, .y = y };
        if (self.glowChanged(self.pointer, to)) self.dirty = true;
        self.pointer = to;
        const row = self.rowAt(y);
        if (row == self.hover) return;
        self.hover = row;
        if (row) |index| self.selected = index;
        self.dirty = true;
    }

    pub fn pointerLeave(self: *App) void {
        self.pointer = null;
        self.hover = null;
        self.dirty = true;
    }

    fn choose(self: *App, index: usize) void {
        self.decision = .{ .select = self.labels[index] };
        self.closed = true;
    }

    pub fn handleButton(self: *App, button: u32, pressed: bool) void {
        if (button != 0x110 or !pressed) return;
        const point = self.pointer orelse return;
        if (self.rowAt(point.y)) |row| self.choose(row);
    }

    pub fn handleKey(self: *App, sym: u32, _: []const u8) void {
        const count = self.labels.len;
        switch (sym) {
            c.XKB_KEY_Escape => self.closed = true,
            c.XKB_KEY_Return, c.XKB_KEY_KP_Enter => if (self.selected < count) self.choose(self.selected),
            c.XKB_KEY_Up => if (count > 0) {
                self.selected = if (self.selected == 0) count - 1 else self.selected - 1;
                self.dirty = true;
            },
            c.XKB_KEY_Down => if (count > 0) {
                self.selected = (self.selected + 1) % count;
                self.dirty = true;
            },
            else => {},
        }
    }

    pub fn keyRepeats(_: *const App, _: u32, _: []const u8) bool {
        return false;
    }

    pub fn cursorName(_: *const App) [*:0]const u8 {
        return "default";
    }

    pub fn render(self: *App, cr: *c.cairo_t) void {
        const palette = ui_theme.shellPalette();
        // The background may be translucent and the buffer holds an earlier
        // frame: replace its pixels.
        c.cairo_set_operator(cr, c.CAIRO_OPERATOR_SOURCE);
        cairo.setSource(cr, palette.window_bg);
        c.cairo_rectangle(cr, 0, 0, @floatFromInt(self.w), @floatFromInt(self.h));
        c.cairo_fill(cr);
        c.cairo_set_operator(cr, c.CAIRO_OPERATOR_OVER);

        cairo.setSource(cr, palette.fg);
        cairo.drawText(cr, i18n.tr("Share screen"), pad, 28, 16, true);
        cairo.setSource(cr, palette.dim);
        cairo.drawText(cr, i18n.tr("Choose a source. Escape cancels."), pad, 48, 12, false);

        if (self.labels.len == 0) {
            cairo.setSource(cr, palette.dim);
            cairo.drawText(cr, i18n.tr("No sources available."), pad, header_h + 24, 13, false);
            return;
        }

        for (self.labels, 0..) |label, index| {
            const row = self.rowRect(index);
            const proximity = self.rowProximity(index, self.pointer);
            var layer = cairo.Layer.begin(cr, .{ .x = row.x, .y = row.y, .w = row.w, .h = row.h }) orelse continue;
            ui_button.paint(&layer.renderer, layer.local(), .{
                .variant = .secondary,
                .size = .md,
                .alignment = .left,
                .label = label,
            }, .{
                .selected = self.hover == index or self.selected == index,
                .pointer = if (self.hover == index) .hover else .idle,
                .proximity_distance = proximity.distance,
                .proximity_x = proximity.x,
                .proximity_y = proximity.y,
            });
            layer.finish();
        }
    }
};
