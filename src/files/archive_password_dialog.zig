//! Password prompt used when archive extraction requires authentication.
const std = @import("std");
const i18n = @import("i18n");
const tr = i18n.tr;
const App = @import("app.zig").App;
const header = @import("header.zig");
const ui = @import("ui");
const shell_ui = ui.cairo;
const ui_theme = ui.theme;
const ui_dialog = ui.widgets.dialog;
const ui_button = ui.widgets.button;
const ui_field = ui.widgets.field;
const app_draw = @import("app_draw.zig");
const c = @import("c_gfx");

const State = @import("app_model.zig").ArchivePasswordState;
const dialog_footer = ui.widgets.dialog_footer;
const footerOrder = @import("app_dialog_buttons.zig").footerOrder;
const FooterAction = enum { cancel, submit };
const Footer = dialog_footer.Footer(FooterAction);
pub const Geometry = struct {
    panel: header.Rect,
    centered: header.Rect,
    titlebar: f64,
    close: header.Rect,
    field_label_y: f64,
    field: header.Rect,
    note_y: f64,
    cancel: header.Rect,
    submit: header.Rect,
};

fn titlebarHeight() f64 {
    return @floatFromInt((ui.window_chrome.Metrics{}).titlebarHeight());
}

pub fn centeredPanel(w: i32, h: i32) header.Rect {
    const window_width: f64 = @floatFromInt(w);
    const window_height: f64 = @floatFromInt(h);
    const width = @min(460, window_width - 24);
    const height = @min(252, window_height - 24);
    return .{ .x = @round((window_width - width) / 2), .y = @round((window_height - height) / 2), .w = width, .h = height };
}

pub fn geometry(w: i32, h: i32, placement: ui_dialog.Placement, order: dialog_footer.Order) Geometry {
    const centered = centeredPanel(w, h);
    const placed = placement.box(centered.ui(), w, h);
    const panel = header.Rect{ .x = placed.x, .y = placed.y, .w = placed.w, .h = placed.h };
    const top = panel.y + titlebarHeight();
    const pad: f64 = 20;
    const close = ui_dialog.closeBox(@floatCast(panel.w));
    const buttons_y = panel.y + panel.h - 48;
    const actions = [_]Footer.Action{
        .{ .id = .submit, .role = .primary, .width = 96 },
        .{ .id = .cancel, .role = .cancel, .width = 92 },
    };
    const area: shell_ui.Rect = .{ .x = @floatCast(panel.x + pad), .y = @floatCast(buttons_y), .w = @floatCast(@max(0, panel.w - 2 * pad)), .h = 30 };
    const buttons = Footer.layout(&actions, order, area, .{ .height = 30, .min_width = 0 });
    return .{
        .panel = panel,
        .centered = centered,
        .titlebar = titlebarHeight(),
        .close = .{ .x = panel.x + close.x, .y = panel.y + close.y, .w = close.w, .h = close.h },
        .field_label_y = top + 55,
        .field = .{ .x = panel.x + pad, .y = top + 64, .w = panel.w - 2 * pad, .h = 36 },
        .note_y = top + 119,
        .cancel = rectOf(buttons.rect(.cancel)),
        .submit = rectOf(buttons.rect(.submit)),
    };
}

fn rectOf(rect: ?shell_ui.Rect) header.Rect {
    const r = rect orelse return .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    return .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h };
}

pub fn pointerButton(self: *App, x: f64, y: f64, pressed: bool) bool {
    const state = if (self.dialog) |*dlg| &dlg.archive_password.? else return false;
    return state.placement.button(centeredPanel(self.w, self.h).ui(), self.w, self.h, x, y, pressed);
}

pub fn motion(self: *App, x: f64, y: f64) bool {
    const state = if (self.dialog) |*dlg| &dlg.archive_password.? else return false;
    return state.placement.motion(centeredPanel(self.w, self.h).ui(), self.w, self.h, x, y);
}

pub fn open(self: *App, archive_tag: u64, wrong_password: bool) void {
    const storage = self.allocator.alloc(u8, 4096) catch {
        self.setStatusNotice(tr("Could not open password prompt"), true);
        return;
    };
    self.dialog = .{
        .kind = .archive_password,
        .title = tr("Archive Password"),
        .archive_password = .{
            .allocator = self.allocator,
            .archive_tag = archive_tag,
            .password = .{ .storage = storage },
            .retrying_wrong_password = wrong_password,
        },
    };
    self.invalidate();
}

pub fn render(self: *App, cr: *c.cairo_t) void {
    const dlg = if (self.dialog) |*active_dialog| active_dialog else return;
    const state = dlg.archive_password orelse return;
    const geo = geometry(self.w, self.h, state.placement, footerOrder(dlg));
    const palette = ui_theme.shellPalette();
    const size = shell_ui.textSize();

    app_draw.setSource(cr, ui_dialog.backdropColor());
    c.cairo_rectangle(cr, 0, 0, @floatFromInt(self.w), @floatFromInt(self.h));
    c.cairo_fill(cr);

    if (shell_ui.Layer.begin(cr, .{
        .x = @floatCast(geo.panel.x),
        .y = @floatCast(geo.panel.y),
        .w = @floatCast(geo.panel.w),
        .h = @floatCast(geo.panel.h),
    })) |begun| {
        var layer = begun;
        var layer_palette = palette;
        layer_palette.fg = ui_theme.global.window_fg;
        layer_palette.font_size = size;
        layer_palette.button_font_size = size;
        layer.renderer.palette = layer_palette;
        ui_dialog.paintWindowFrame(&layer.renderer, layer.local(), ui_theme.global.app_toolbar);
        ui_dialog.paintWindowTitle(&layer.renderer, layer.local(), tr("Archive Password"), .lock, null);
        ui_button.paint(&layer.renderer, ui_dialog.closeBox(@floatCast(geo.panel.w)), .{
            .icon = .close,
            .variant = .chrome,
            .label = tr("Close"),
        }, dlg.buttons.close.state);
        layer.finish();
    }

    app_draw.setSource(cr, palette.fg);
    app_draw.drawText(cr, tr("Password"), geo.field.x, geo.field_label_y, size, false);
    if (shell_ui.Layer.begin(cr, .{
        .x = @floatCast(geo.field.x),
        .y = @floatCast(geo.field.y),
        .w = @floatCast(geo.field.w),
        .h = @floatCast(geo.field.h),
    })) |begun| {
        var layer = begun;
        layer.renderer.palette = palette;
        _ = ui_field.paintSecret(
            &layer.renderer,
            layer.local(),
            .{ .trailing = .reveal },
            .{
                .focused = true,
                .revealed = state.revealed,
                .trailing_focused = geo.field.contains(self.mouse_x, self.mouse_y),
            },
            &state.password,
            tr("Enter archive password"),
        );
        layer.finish();
    }
    app_draw.setSource(cr, app_draw.withAlpha(palette.fg, 0.68));
    app_draw.drawEllipsis(
        cr,
        if (state.retrying_wrong_password)
            tr("That password did not work. Try again.")
        else
            tr("This archive is password-protected."),
        geo.panel.x + 20,
        geo.note_y,
        geo.panel.w - 40,
        shell_ui.statusSize(),
        false,
    );

    if (shell_ui.Layer.begin(cr, .{
        .x = @floatCast(geo.cancel.x),
        .y = @floatCast(geo.cancel.y),
        .w = @floatCast(geo.cancel.w),
        .h = @floatCast(geo.cancel.h),
    })) |begun| {
        var layer = begun;
        layer.renderer.palette = palette;
        ui_button.paint(&layer.renderer, layer.local(), .{ .label = tr("Cancel"), .variant = .secondary }, dlg.buttons.footer[1].state);
        layer.finish();
    }
    if (shell_ui.Layer.begin(cr, .{
        .x = @floatCast(geo.submit.x),
        .y = @floatCast(geo.submit.y),
        .w = @floatCast(geo.submit.w),
        .h = @floatCast(geo.submit.h),
    })) |begun| {
        var layer = begun;
        layer.renderer.palette = palette;
        ui_button.paint(&layer.renderer, layer.local(), .{ .label = tr("Retry"), .variant = .primary }, dlg.buttons.footer[0].state);
        layer.finish();
    }
}

pub fn click(self: *App, x: f64, y: f64) void {
    const dlg = self.dialog orelse return;
    const state = if (dlg.kind == .archive_password) &self.dialog.?.archive_password.? else return;
    const geo = geometry(self.w, self.h, state.placement, footerOrder(&dlg));
    if (geo.close.contains(x, y) or geo.cancel.contains(x, y)) {
        cancel(self);
        return;
    }
    if (geo.submit.contains(x, y)) {
        submit(self);
        return;
    }
    if (geo.field.contains(x, y)) {
        const layout = ui_field.arrange(geo.field.ui(), .{ .trailing = .reveal }, ui_theme.shellPalette());
        if (layout.trailing) |eye| {
            if (x >= eye.x and x < eye.x + eye.w and y >= eye.y and y < eye.y + eye.h) {
                state.revealed = !state.revealed;
            } else {
                state.password.cursor = state.password.len;
            }
        }
        self.invalidate();
    }
}

fn submit(self: *App) void {
    const dlg = self.dialog orelse return;
    const state = dlg.archive_password orelse return;
    const password = state.password.value();
    if (password.len == 0) {
        self.setStatusNotice(tr("Enter a password or cancel"), true);
        return;
    }
    if (@import("app_archives.zig").retryWithPassphrase(self, state.archive_tag, password))
        self.closeDialog();
}

pub fn confirm(self: *App) void {
    submit(self);
}

fn cancel(self: *App) void {
    const dlg = self.dialog orelse return;
    const state = dlg.archive_password orelse return;
    @import("app_archives.zig").cancelPasswordPrompt(self, state.archive_tag);
    self.closeDialog();
}

pub fn handleKey(self: *App, sym: u32, utf8: []const u8) void {
    const dlg = self.dialog orelse return;
    const state = if (dlg.kind == .archive_password) &self.dialog.?.archive_password.? else return;
    if (sym == c.XKB_KEY_Escape) return cancel(self);
    if (sym == c.XKB_KEY_Return or sym == c.XKB_KEY_KP_Enter) return submit(self);
    switch (sym) {
        c.XKB_KEY_Left => state.password.left(),
        c.XKB_KEY_Right => state.password.right(),
        c.XKB_KEY_Home => state.password.cursor = 0,
        c.XKB_KEY_End => state.password.cursor = state.password.len,
        c.XKB_KEY_BackSpace => state.password.backspace(),
        c.XKB_KEY_Delete => state.password.delete(),
        else => if (utf8.len > 0) {
            _ = state.password.insert(utf8);
        },
    }
    self.invalidate();
}
