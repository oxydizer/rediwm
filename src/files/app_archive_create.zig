//! Create Archive window: selection snapshot, ZIP options and submission.
const std = @import("std");
const i18n = @import("i18n");
const tr = i18n.tr;
const App = @import("app.zig").App;
const Dialog = @import("app_model.zig").Dialog;
const State = @import("archive_create_dialog.zig").State;
const archive_create = @import("archive_create.zig");
const selection_name = @import("selection_name.zig");
const app_requests = @import("app_requests.zig");
const app_archives = @import("app_archives.zig");
const ops = @import("ops.zig");
const header = @import("header.zig");
const ui = @import("ui");
const shell_ui = ui.cairo;
const ui_theme = ui.theme;
const ui_dialog = ui.widgets.dialog;
const ui_button = ui.widgets.button;
const ui_field = ui.widgets.field;
const app_draw = @import("app_draw.zig");
const c = @import("c.zig").api;

pub fn fieldRect(self: *App) header.Rect {
    const state = if (self.dialog) |*dlg| dlg.archive_create orelse return .{ .x = 0, .y = 0, .w = 0, .h = 0 } else return .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    return @import("archive_create_dialog.zig").geometry(self.w, self.h, state.placement).name;
}

pub fn eligible(self: *App) bool {
    if (self.chooser != null or self.loading or self.isRecent() or
        self.trashReadOnly() or self.history.archive_len != 0 or
        self.history.torrent or self.transfer_browse_root != null or
        self.changedOnly() or self.repository() != null)
        return false;

    var count: usize = 0;
    for (self.items.items) |item| {
        if (!item.selected) continue;
        if (item.missing or item.transfer_ghost or item.transfer_stub or item.is_broken)
            return false;
        switch (item.mode & c.S_IFMT) {
            c.S_IFREG, c.S_IFDIR, c.S_IFLNK => {},
            else => return false,
        }
        count += 1;
    }
    return count != 0;
}

fn nameExists(self: *App, name: []const u8) bool {
    for (self.items.items) |item| {
        if (std.mem.eql(u8, item.name, name)) return true;
    }
    return false;
}

fn suggestedFilename(self: *App, base: []const u8) ![]u8 {
    const first = try std.fmt.allocPrint(self.allocator, "{s}.zip", .{base});
    if (!nameExists(self, first)) return first;
    self.allocator.free(first);

    var suffix: usize = 1;
    while (true) : (suffix += 1) {
        const candidate = try ops.duplicateName(self.allocator, base, suffix, ".zip");
        if (!nameExists(self, candidate)) return candidate;
        self.allocator.free(candidate);
    }
}

pub fn open(self: *App) void {
    if (!eligible(self)) return;

    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(self.allocator);
    var naming: selection_name.Builder = .{};

    for (self.items.items) |item| {
        if (!item.selected) continue;
        paths.append(self.allocator, item.path) catch return;
        const stem = if (item.is_dir and !item.is_symlink)
            item.name
        else
            std.fs.path.stem(item.name);
        naming.add(stem);
    }

    const filename = suggestedFilename(self, naming.name(tr("Archive"))) catch {
        self.setStatusNotice(tr("Could not prepare archive name"), true);
        return;
    };
    defer self.allocator.free(filename);

    const owned_paths = app_requests.dupeAll(self.allocator, paths.items) catch {
        self.setStatusNotice(tr("Could not prepare archive"), true);
        return;
    };

    var state: State = .{
        .allocator = self.allocator,
        .paths = owned_paths,
        .navigation = self.navigation_count,
    };
    var dialog: Dialog = .{
        .kind = .create_archive,
        .title = tr("Create Archive"),
        .archive_create = state,
    };
    dialog.edit.text.appendSlice(self.allocator, filename) catch {
        state.deinit();
        self.setStatusNotice(tr("Could not prepare archive name"), true);
        return;
    };
    dialog.edit.cursor = dialog.edit.text.items.len;
    dialog.edit.anchor = 0;
    self.closeDialog();
    self.dialog = dialog;
    self.invalidate();
}

fn compressionLabel(compression: archive_create.Compression) []const u8 {
    return switch (compression) {
        .store => tr("Store"),
        .fast => tr("Fast"),
        .normal => tr("Normal"),
        .best => tr("Best"),
    };
}

fn compressionAt(state: *const State, x: f64, y: f64, g: @import("archive_create_dialog.zig").Geometry) bool {
    for (g.compressions, 0..) |rect, index| {
        if (!rect.contains(x, y)) continue;
        state.compression = switch (index) {
            0 => .store,
            1 => .fast,
            2 => .normal,
            3 => .best,
            else => unreachable,
        };
        return true;
    }
    return false;
}

fn paintOption(
    cr: *c.cairo_t,
    rect: header.Rect,
    label: []const u8,
    enabled: bool,
    selected: bool,
    hovered: bool,
) void {
    var layer = shell_ui.Layer.begin(cr, .{
        .x = @floatCast(rect.x),
        .y = @floatCast(rect.y),
        .w = @floatCast(rect.w),
        .h = @floatCast(rect.h),
    }) orelse return;
    ui_button.paint(&layer.renderer, layer.local(), .{
        .label = label,
        .variant = if (selected) .primary else .secondary,
    }, .{
        .pointer = if (!enabled) .disabled else if (hovered) .hover else .idle,
    });
    layer.finish();
}

pub fn render(self: *App, cr: *c.cairo_t) void {
    const dlg = self.dialog orelse return;
    const state = dlg.archive_create orelse return;
    const g = @import("archive_create_dialog.zig").geometry(self.w, self.h, state.placement);
    const t = ui_theme.shellPalette();
    const size = shell_ui.textSize();

    app_draw.setSource(cr, ui_dialog.backdropColor());
    c.cairo_rectangle(cr, 0, 0, @floatFromInt(self.w), @floatFromInt(self.h));
    c.cairo_fill(cr);

    if (shell_ui.Layer.begin(cr, .{
        .x = @floatCast(g.panel.x),
        .y = @floatCast(g.panel.y),
        .w = @floatCast(g.panel.w),
        .h = @floatCast(g.panel.h),
    })) |begun| {
        var layer = begun;
        var palette = t;
        palette.fg = ui_theme.global.window_fg;
        palette.font_size = size;
        palette.button_font_size = size;
        layer.renderer.palette = palette;
        ui_dialog.paintWindowFrame(&layer.renderer, layer.local(), ui_theme.global.app_toolbar);
        ui_dialog.paintWindowTitle(&layer.renderer, layer.local(), tr("Create Archive"), .folder, null);
        ui_button.paint(&layer.renderer, ui_dialog.closeBox(@floatCast(g.panel.w)), .{
            .icon = .close,
            .variant = .chrome,
            .label = tr("Close"),
        }, .{
            .pointer = if (g.close.contains(self.mouse_x, self.mouse_y)) .hover else .idle,
        });
        layer.finish();
    }

    var count_buf: [100]u8 = undefined;
    const count = if (state.paths.len == 1)
        tr("1 selected item")
    else
        i18n.fmt(&count_buf, tr("{count} selected items"), .{ .count = state.paths.len }) catch tr("Selected items");

    app_draw.setSource(cr, t.fg);
    app_draw.drawText(cr, count, g.panel.x + 20, g.selection_y, size, true);
    app_draw.setSource(cr, ui_theme.global.app_divider);
    c.cairo_rectangle(cr, g.panel.x + 20, g.selection_y + 14, g.panel.w - 40, 1);
    c.cairo_fill(cr);

    app_draw.setSource(cr, t.fg);
    app_draw.drawText(cr, tr("Archive name"), g.name.x, g.name_label_y, size, false);
    self.renderEditor(cr, &self.dialog.?.edit, g.name, true, false);

    app_draw.setSource(cr, t.fg);
    app_draw.drawText(cr, tr("Format"), g.formats[0].x, g.format_label_y, size, false);
    const format_labels = [_][]const u8{ "ZIP (.zip)", "TAR.GZ", "RAR" };
    for (g.formats, 0..) |rect, index| {
        paintOption(cr, rect, format_labels[index], index == 0, index == 0, index == 0 and rect.contains(self.mouse_x, self.mouse_y));
    }

    app_draw.setSource(cr, t.fg);
    app_draw.drawText(cr, tr("Compression"), g.compressions[0].x, g.compression_label_y, size, false);
    const compression_values = [_]archive_create.Compression{ .store, .fast, .normal, .best };
    for (g.compressions, compression_values) |rect, value| {
        paintOption(cr, rect, compressionLabel(value), true, state.compression == value, rect.contains(self.mouse_x, self.mouse_y));
    }

    if (g.password.h > 0) {
        app_draw.setSource(cr, t.fg);
        app_draw.drawText(cr, tr("Password protection"), g.password.x, g.password_label_y, size, false);
        for ([_]header.Rect{ g.password, g.password_confirm }, 0..) |rect, index| {
            if (shell_ui.Layer.begin(cr, .{
                .x = @floatCast(rect.x),
                .y = @floatCast(rect.y),
                .w = @floatCast(rect.w),
                .h = @floatCast(rect.h),
            })) |begun| {
                var layer = begun;
                _ = ui_field.paintFrame(&layer.renderer, layer.local(), .{}, .{});
                layer.finish();
            }
            app_draw.setSource(cr, app_draw.withAlpha(t.fg, 0.42));
            app_draw.drawText(cr, if (index == 0) tr("Password") else tr("Confirm password"), rect.x + 10, rect.y + rect.h / 2 + 5, size, false);
        }
    }

    app_draw.setSource(cr, app_draw.withAlpha(t.fg, 0.62));
    app_draw.drawEllipsis(cr, tr("Password protection and additional formats are not available yet."), g.panel.x + 20, g.note_y, g.panel.w - 40, shell_ui.statusSize(), false);

    self.renderButton(cr, g.cancel.x, g.cancel.y, g.cancel.w, g.cancel.h, tr("Cancel"), true, 2);
    self.renderButton(cr, g.create.x, g.create.y, g.create.w, g.create.h, tr("Create"), true, 1);
}

pub fn click(self: *App, x: f64, y: f64) void {
    const state = if (self.dialog) |*dlg| dlg.archive_create orelse return else return;
    const g = @import("archive_create_dialog.zig").geometry(self.w, self.h, state.placement);

    if (g.close.contains(x, y) or g.cancel.contains(x, y)) return self.closeDialog();
    if (g.create.contains(x, y)) return confirm(self);
    if (g.name.contains(x, y)) {
        self.placeCaret(x, self.shift);
        self.text_dragging = true;
        self.invalidate();
        return;
    }
    if (compressionAt(&state, x, y, g)) self.invalidate();
}

pub fn confirm(self: *App) void {
    const dlg = self.dialog orelse return;
    const state = dlg.archive_create orelse return;
    if (state.navigation != self.navigation_count) {
        self.closeDialog();
        return;
    }

    const entered = std.mem.trim(u8, dlg.edit.text.items, " \t\r\n");
    if (entered.len == 0) {
        self.setStatusNotice(tr("Enter an archive name"), true);
        return;
    }

    const has_zip_extension = entered.len >= 4 and
        std.ascii.eqlIgnoreCase(entered[entered.len - 4 ..], ".zip");
    const stem = if (has_zip_extension)
        entered[0 .. entered.len - 4]
    else
        entered;
    ops.validateFilename(stem) catch {
        self.setStatusNotice(tr("Enter a valid archive name"), true);
        return;
    };
    if (std.mem.indexOfAny(u8, stem, "\\:") != null or
        !std.unicode.utf8ValidateSlice(stem) or stem.len + 4 > 255)
    {
        self.setStatusNotice(tr("Enter a valid archive name"), true);
        return;
    }
    const final_name = std.fmt.allocPrint(self.allocator, "{s}.zip", .{stem}) catch return;
    defer self.allocator.free(final_name);

    if (app_archives.startCreation(
        self,
        self.history.current,
        final_name,
        state.paths,
        state.compression,
    )) self.closeDialog();
}

test {
    _ = @import("archive_create_dialog.zig");
}
