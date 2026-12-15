//! Create Archive window: selection snapshot, format options and submission.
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
const secret_input = ui.widgets.secret_input;
const app_draw = @import("app_draw.zig");
const c = @import("c_gfx");

pub fn fieldRect(self: *App) header.Rect {
    const state = if (self.dialog) |*dlg| dlg.archive_create orelse return .{ .x = 0, .y = 0, .w = 0, .h = 0 } else return .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    return @import("archive_create_dialog.zig").geometry(self.w, self.h, state.placement).name;
}

pub fn traceRect(self: *App) ?header.Rect {
    const dlg = self.dialog orelse return null;
    const state = dlg.archive_create orelse return null;
    if (state.open_dropdown != null) return null;
    const geo = @import("archive_create_dialog.zig").geometry(self.w, self.h, state.placement);
    const rect = switch (state.input_focus) {
        .name => geo.name,
        .password => if (state.format == .zip) geo.password else return null,
        .password_confirm => if (state.format == .zip) geo.password_confirm else return null,
    };
    return if (rect.w > 0 and rect.h > 0) rect else null;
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
    const first = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ base, archive_create.Format.zip.extension() });
    if (!nameExists(self, first)) return first;
    self.allocator.free(first);

    var suffix: usize = 1;
    while (true) : (suffix += 1) {
        const candidate = try ops.duplicateName(self.allocator, base, suffix, archive_create.Format.zip.extension());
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
    const password_storage = self.allocator.alloc(u8, 4096) catch {
        for (owned_paths) |path| self.allocator.free(path);
        self.allocator.free(owned_paths);
        self.setStatusNotice(tr("Could not prepare archive"), true);
        return;
    };
    const confirm_storage = self.allocator.alloc(u8, 4096) catch {
        self.allocator.free(password_storage);
        for (owned_paths) |path| self.allocator.free(path);
        self.allocator.free(owned_paths);
        self.setStatusNotice(tr("Could not prepare archive"), true);
        return;
    };

    var state: State = .{
        .allocator = self.allocator,
        .paths = owned_paths,
        .navigation = self.navigation_count,
        .password = .{ .storage = password_storage },
        .password_confirm = .{ .storage = confirm_storage },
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

fn formatLabel(format: archive_create.Format) []const u8 {
    return switch (format) {
        .zip => "ZIP (.zip)",
        .tar_gz => "TAR.GZ (.tar.gz)",
    };
}

/// Replace a previously selected archive extension without disturbing the
/// filename stem. Unknown user-entered extensions are preserved.
fn filenameForFormat(
    allocator: std.mem.Allocator,
    filename: []const u8,
    format: archive_create.Format,
) ![]u8 {
    var stem = filename;
    for ([_]archive_create.Format{ .zip, .tar_gz }) |known_format| {
        const extension = known_format.extension();
        if (filename.len >= extension.len and
            std.ascii.eqlIgnoreCase(filename[filename.len - extension.len ..], extension))
        {
            stem = filename[0 .. filename.len - extension.len];
            break;
        }
    }
    return std.fmt.allocPrint(allocator, "{s}{s}", .{
        stem,
        format.extension(),
    });
}

fn keyboardFocus(
    format: archive_create.Format,
    focus: @import("archive_create_dialog.zig").InputFocus,
) @import("archive_create_dialog.zig").InputFocus {
    return if (format == .tar_gz and focus != .name) .name else focus;
}

fn compressionAt(state: *State, x: f64, y: f64, geo: @import("archive_create_dialog.zig").Geometry) bool {
    for (geo.compressions, 0..) |rect, index| {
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
    variant: ui_button.Variant,
    feedback: ui_button.State,
) void {
    var layer = shell_ui.Layer.begin(cr, .{
        .x = @floatCast(rect.x),
        .y = @floatCast(rect.y),
        .w = @floatCast(rect.w),
        .h = @floatCast(rect.h),
    }) orelse return;
    ui_button.paint(&layer.renderer, layer.local(), .{
        .label = label,
        .variant = variant,
        .trailing_icon = .chevron_down,
    }, feedback);
    layer.finish();
}

/// Paint a dropdown as an opaque popup containing ordinary menu entries.
fn paintDropdown(
    cr: *c.cairo_t,
    rects: []const header.Rect,
    labels: []const []const u8,
    enabled: []const bool,
    selected: usize,
    mouse_x: f64,
    mouse_y: f64,
) void {
    if (rects.len == 0 or rects.len != labels.len or rects.len != enabled.len)
        return;

    const first = rects[0];
    const last = rects[rects.len - 1];
    const popup = header.Rect{
        .x = first.x,
        .y = first.y,
        .w = first.w,
        .h = last.y + last.h - first.y,
    };

    if (shell_ui.Layer.begin(cr, .{
        .x = @floatCast(popup.x),
        .y = @floatCast(popup.y),
        .w = @floatCast(popup.w),
        .h = @floatCast(popup.h),
    })) |begun| {
        var layer = begun;
        const palette = ui_theme.shellPalette();
        layer.renderer.palette = palette;

        var background = palette.bg;
        background[3] = 1;
        layer.renderer.fillRect(
            0,
            0,
            @floatCast(popup.w),
            @floatCast(popup.h),
            .{
                .color = background,
                .radius = palette.radius,
                .border_width = 1,
                .border_color = palette.border_hover,
            },
        );

        for (rects, labels, enabled, 0..) |rect, label, is_enabled, index| {
            const local = ui_button.Rect{
                .x = 0,
                .y = @floatCast(rect.y - popup.y),
                .w = @floatCast(rect.w),
                .h = @floatCast(rect.h),
            };
            const local_mouse_x = mouse_x - popup.x;
            const local_mouse_y = mouse_y - popup.y;
            const hovered = is_enabled and
                local_mouse_x >= local.x and
                local_mouse_x < local.x + local.w and
                local_mouse_y >= local.y and
                local_mouse_y < local.y + local.h;

            ui_button.paint(&layer.renderer, local, .{
                .label = label,
                .variant = .ghost,
                .size = .sm,
            }, .{
                .pointer = if (!is_enabled)
                    .disabled
                else if (hovered)
                    .hover
                else
                    .idle,
                .selected = index == selected and !hovered,
            });
        }
        layer.finish();
    }
}

pub fn render(self: *App, cr: *c.cairo_t) void {
    const dlg = if (self.dialog) |*active_dialog| active_dialog else return;
    const state = if (dlg.archive_create) |*archive| archive else return;
    const geo = @import("archive_create_dialog.zig").geometry(self.w, self.h, state.placement);
    const tokens = ui_theme.shellPalette();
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
        var palette = tokens;
        palette.fg = ui_theme.global.window_fg;
        palette.font_size = size;
        palette.button_font_size = size;
        layer.renderer.palette = palette;
        ui_dialog.paintWindowFrame(&layer.renderer, layer.local(), ui_theme.global.app_toolbar);
        ui_dialog.paintWindowTitle(&layer.renderer, layer.local(), tr("Create Archive"), .folder, null);
        ui_button.paint(&layer.renderer, ui_dialog.closeBox(@floatCast(geo.panel.w)), .{
            .icon = .close,
            .variant = .chrome,
            .label = tr("Close"),
        }, dlg.buttons.close.state);
        layer.finish();
    }

    var count_buf: [100]u8 = undefined;
    const count = if (state.paths.len == 1)
        tr("1 selected item")
    else
        i18n.fmt(&count_buf, tr("{count} selected items"), .{ .count = state.paths.len }) catch tr("Selected items");

    app_draw.setSource(cr, tokens.fg);
    app_draw.drawText(cr, count, geo.panel.x + 20, geo.selection_y, size, true);
    app_draw.setSource(cr, ui_theme.global.app_divider);
    c.cairo_rectangle(cr, geo.panel.x + 20, geo.selection_y + 14, geo.panel.w - 40, 1);
    c.cairo_fill(cr);

    app_draw.setSource(cr, tokens.fg);
    app_draw.drawText(cr, tr("Archive name"), geo.name.x, geo.name_label_y, size, false);
    self.renderEditor(cr, &self.dialog.?.edit, geo.name, state.input_focus == .name, false);

    app_draw.setSource(cr, tokens.fg);
    app_draw.drawText(cr, tr("Format"), geo.format.x, geo.format_label_y, size, false);
    paintOption(
        cr,
        geo.format,
        formatLabel(state.format),
        .primary,
        dlg.buttons.format.state,
    );

    app_draw.setSource(cr, tokens.fg);
    app_draw.drawText(cr, tr("Compression"), geo.compression.x, geo.compression_label_y, size, false);
    paintOption(
        cr,
        geo.compression,
        compressionLabel(state.compression),
        .secondary,
        dlg.buttons.compression.state,
    );

    if (geo.password.h > 0) {
        app_draw.setSource(cr, tokens.fg);
        app_draw.drawText(cr, tr("Password protection"), geo.password.x, geo.password_label_y, size, false);
        const secret_options: ui_field.Options = .{ .trailing = .reveal };
        for ([_]header.Rect{ geo.password, geo.password_confirm }, 0..) |rect, index| {
            if (shell_ui.Layer.begin(cr, .{
                .x = @floatCast(rect.x),
                .y = @floatCast(rect.y),
                .w = @floatCast(rect.w),
                .h = @floatCast(rect.h),
            })) |begun| {
                var layer = begun;
                layer.renderer.palette = tokens;
                const is_confirmation = index == 1;
                const password_focus: @TypeOf(state.input_focus) =
                    if (is_confirmation) .password_confirm else .password;
                _ = ui_field.paintSecret(
                    &layer.renderer,
                    layer.local(),
                    secret_options,
                    .{
                        .focused = state.input_focus == password_focus,
                        .trace_phase = if (state.input_focus == password_focus and state.open_dropdown == null) self.field_trace_phase else null,
                        .disabled = state.format != .zip,
                        .revealed = if (is_confirmation) state.password_confirm_revealed else state.password_revealed,
                        .trailing_focused = if (is_confirmation)
                            state.input_focus == .password_confirm and geo.password_confirm.contains(self.mouse_x, self.mouse_y)
                        else
                            state.input_focus == .password and geo.password.contains(self.mouse_x, self.mouse_y),
                    },
                    if (is_confirmation) &state.password_confirm else &state.password,
                    if (is_confirmation) tr("Confirm password") else tr("Password"),
                );
                layer.finish();
            }
        }
    }

    app_draw.setSource(cr, app_draw.withAlpha(tokens.fg, 0.62));
    app_draw.drawEllipsis(
        cr,
        if (state.format == .zip)
            tr("ZIP uses AES-256 encryption when a password is set. File names remain visible.")
        else
            tr("Password protection is available for ZIP archives only."),
        geo.panel.x + 20,
        geo.note_y,
        geo.panel.w - 40,
        shell_ui.statusSize(),
        false,
    );

    self.renderButton(cr, geo.cancel, tr("Cancel"), 2);
    self.renderButton(cr, geo.create, tr("Create"), 1);

    paintOpenDropdown(self, cr, state, geo);
}

fn paintOpenDropdown(self: *App, cr: *c.cairo_t, state: *const State, geo: @import("archive_create_dialog.zig").Geometry) void {
    // Popovers are painted last so they remain above the other form fields.
    if (state.open_dropdown) |dropdown| {
        switch (dropdown) {
            .format => {
                const labels = [_][]const u8{ "ZIP (.zip)", "TAR.GZ (.tar.gz)" };
                const enabled = [_]bool{ true, true };
                const selected: usize = switch (state.format) {
                    .zip => 0,
                    .tar_gz => 1,
                };
                paintDropdown(
                    cr,
                    &geo.format_options,
                    &labels,
                    &enabled,
                    selected,
                    self.mouse_x,
                    self.mouse_y,
                );
            },
            .compression => {
                const labels = [_][]const u8{
                    tr("Store"),
                    tr("Fast"),
                    tr("Normal"),
                    tr("Best"),
                };
                const enabled = [_]bool{ true, true, true, true };
                const selected: usize = switch (state.compression) {
                    .store => 0,
                    .fast => 1,
                    .normal => 2,
                    .best => 3,
                };
                paintDropdown(
                    cr,
                    &geo.compression_options,
                    &labels,
                    &enabled,
                    selected,
                    self.mouse_x,
                    self.mouse_y,
                );
            },
        }
    }
}

pub fn click(self: *App, x: f64, y: f64) void {
    const state = if (self.dialog) |*dlg| &dlg.archive_create.? else return;
    const geo = @import("archive_create_dialog.zig").geometry(self.w, self.h, state.placement);

    if (geo.close.contains(x, y) or geo.cancel.contains(x, y)) return self.closeDialog();
    if (geo.create.contains(x, y)) return confirm(self);
    if (geo.name.contains(x, y)) {
        if (state.input_focus != .name) {
            self.dialog.?.edit.interruptClicks();
            self.dialog.?.edit.scroll = 0;
        }
        state.input_focus = .name;
        @import("app_paint.zig").pressDialogEditor(self, x, y);
        self.invalidate();
        return;
    }
    if (state.format == .zip) {
        const secret_options: ui_field.Options = .{ .trailing = .reveal };
        if (geo.password.contains(x, y)) {
            const layout = ui_field.arrange(
                .{ .x = @floatCast(geo.password.x), .y = @floatCast(geo.password.y), .w = @floatCast(geo.password.w), .h = @floatCast(geo.password.h) },
                secret_options,
                ui_theme.shellPalette(),
            );
            if (layout.trailing) |eye| {
                if (x >= eye.x and x < eye.x + eye.w and y >= eye.y and y < eye.y + eye.h) {
                    state.password_revealed = !state.password_revealed;
                } else {
                    state.input_focus = .password;
                    state.password.cursor = state.password.len;
                }
            }
            self.invalidate();
            return;
        }
        if (geo.password_confirm.contains(x, y)) {
            const layout = ui_field.arrange(
                .{ .x = @floatCast(geo.password_confirm.x), .y = @floatCast(geo.password_confirm.y), .w = @floatCast(geo.password_confirm.w), .h = @floatCast(geo.password_confirm.h) },
                secret_options,
                ui_theme.shellPalette(),
            );
            if (layout.trailing) |eye| {
                if (x >= eye.x and x < eye.x + eye.w and y >= eye.y and y < eye.y + eye.h) {
                    state.password_confirm_revealed = !state.password_confirm_revealed;
                } else {
                    state.input_focus = .password_confirm;
                    state.password_confirm.cursor = state.password_confirm.len;
                }
            }
            self.invalidate();
            return;
        }
    }

    if (state.open_dropdown) |dropdown| {
        switch (dropdown) {
            .format => {
                for (geo.format_options, 0..) |rect, index| {
                    if (!rect.contains(x, y)) continue;
                    switch (index) {
                        0, 1 => {
                            const selected: archive_create.Format =
                                if (index == 0) .zip else .tar_gz;
                            const edit = &self.dialog.?.edit;
                            const updated = filenameForFormat(
                                self.allocator,
                                edit.text.items,
                                selected,
                            ) catch {
                                self.setStatusNotice(
                                    tr("Could not update archive name"),
                                    true,
                                );
                                return;
                            };
                            defer self.allocator.free(updated);
                            edit.set(self.allocator, updated) catch {
                                self.setStatusNotice(
                                    tr("Could not update archive name"),
                                    true,
                                );
                                return;
                            };
                            if (selected == .tar_gz) {
                                state.password.clear();
                                state.password_confirm.clear();
                                state.password_revealed = false;
                                state.password_confirm_revealed = false;
                                state.input_focus = .name;
                            }
                            state.format = selected;
                        },
                        else => unreachable,
                    }
                    state.open_dropdown = null;
                    self.invalidate();
                    return;
                }
            },
            .compression => {
                for (geo.compression_options, 0..) |rect, index| {
                    if (!rect.contains(x, y)) continue;
                    state.compression = switch (index) {
                        0 => .store,
                        1 => .fast,
                        2 => .normal,
                        3 => .best,
                        else => unreachable,
                    };
                    state.open_dropdown = null;
                    self.invalidate();
                    return;
                }
            },
        }
    }

    if (geo.format.contains(x, y)) {
        state.open_dropdown = if (state.open_dropdown == .format) null else .format;
        self.invalidate();
        return;
    }
    if (geo.compression.contains(x, y)) {
        state.open_dropdown = if (state.open_dropdown == .compression) null else .compression;
        self.invalidate();
        return;
    }
    if (state.open_dropdown != null) {
        state.open_dropdown = null;
        self.invalidate();
    }
}

pub fn confirm(self: *App) void {
    const dlg = self.dialog orelse return;
    const state = &self.dialog.?.archive_create.?;
    if (state.navigation != self.navigation_count) {
        self.closeDialog();
        return;
    }

    const entered = std.mem.trim(u8, dlg.edit.text.items, " \t\r\n");
    if (entered.len == 0) {
        self.setStatusNotice(tr("Enter an archive name"), true);
        return;
    }

    const selected_extension = state.format.extension();
    const has_selected_extension = entered.len >= selected_extension.len and
        std.ascii.eqlIgnoreCase(entered[entered.len - selected_extension.len ..], selected_extension);
    const other_extension: ?[]const u8 = if (std.ascii.endsWithIgnoreCase(entered, ".tar.gz"))
        ".tar.gz"
    else if (std.ascii.endsWithIgnoreCase(entered, ".zip"))
        ".zip"
    else
        null;
    const stem = if (has_selected_extension)
        entered[0 .. entered.len - selected_extension.len]
    else if (other_extension) |extension|
        entered[0 .. entered.len - extension.len]
    else
        entered;
    ops.validateFilename(stem) catch {
        self.setStatusNotice(tr("Enter a valid archive name"), true);
        return;
    };
    if (std.mem.indexOfAny(u8, stem, "\\:") != null or
        !std.unicode.utf8ValidateSlice(stem) or stem.len + selected_extension.len > 255)
    {
        self.setStatusNotice(tr("Enter a valid archive name"), true);
        return;
    }
    const final_name = std.fmt.allocPrint(self.allocator, "{s}{s}", .{ stem, selected_extension }) catch return;
    defer self.allocator.free(final_name);

    const password = if (state.format == .zip) state.password.value() else "";
    const confirmation = if (state.format == .zip) state.password_confirm.value() else "";
    if (password.len != confirmation.len or !std.mem.eql(u8, password, confirmation)) {
        state.input_focus = if (password.len == 0) .password else .password_confirm;
        self.setStatusNotice(tr("Passwords do not match"), true);
        self.invalidate();
        return;
    }

    if (app_archives.startCreationWithPassphrase(
        self,
        self.history.current,
        final_name,
        state.paths,
        state.format,
        state.compression,
        if (password.len == 0) null else password,
    )) self.closeDialog();
}

pub fn handleKey(self: *App, sym: u32, utf8: []const u8) void {
    const dlg = self.dialog orelse return;
    const state = if (dlg.kind == .create_archive) &self.dialog.?.archive_create.? else return;
    state.input_focus = keyboardFocus(state.format, state.input_focus);
    if (state.input_focus == .name) {
        if (sym == c.XKB_KEY_Tab) {
            if (state.format == .zip) state.input_focus = .password;
            self.invalidate();
            return;
        }
        if (sym == c.XKB_KEY_Escape) return self.closeDialog();
        if (sym == c.XKB_KEY_Return or sym == c.XKB_KEY_KP_Enter) return confirm(self);
        self.editKey(&self.dialog.?.edit, sym, utf8);
        return;
    }

    if (sym == c.XKB_KEY_Escape) return self.closeDialog();
    if (sym == c.XKB_KEY_Return or sym == c.XKB_KEY_KP_Enter) return confirm(self);
    if (sym == c.XKB_KEY_Tab) {
        state.input_focus = if (self.shift)
            (if (state.input_focus == .password_confirm) .password else .name)
        else if (state.input_focus == .password)
            .password_confirm
        else
            .name;
        self.invalidate();
        return;
    }

    const input = if (state.input_focus == .password)
        &state.password
    else
        &state.password_confirm;
    switch (sym) {
        c.XKB_KEY_Left => input.left(),
        c.XKB_KEY_Right => input.right(),
        c.XKB_KEY_Home => input.cursor = 0,
        c.XKB_KEY_End => input.cursor = input.len,
        c.XKB_KEY_BackSpace => input.backspace(),
        c.XKB_KEY_Delete => input.delete(),
        else => if (utf8.len > 0) {
            _ = input.insert(utf8);
        },
    }
    self.invalidate();
}

test {
    _ = @import("archive_create_dialog.zig");
}

test "archive filename follows format without accumulating extensions" {
    const allocator = std.testing.allocator;

    const tar_gz = try filenameForFormat(allocator, "Archive.zip", .tar_gz);
    defer allocator.free(tar_gz);
    try std.testing.expectEqualStrings("Archive.tar.gz", tar_gz);

    const zip = try filenameForFormat(allocator, tar_gz, .zip);
    defer allocator.free(zip);
    try std.testing.expectEqualStrings("Archive.zip", zip);

    const dotted = try filenameForFormat(allocator, "backup.daily.zip", .tar_gz);
    defer allocator.free(dotted);
    try std.testing.expectEqualStrings("backup.daily.tar.gz", dotted);

    const uppercase = try filenameForFormat(allocator, "Archive.ZIP", .tar_gz);
    defer allocator.free(uppercase);
    try std.testing.expectEqualStrings("Archive.tar.gz", uppercase);

    const custom = try filenameForFormat(allocator, "Archive.custom", .tar_gz);
    defer allocator.free(custom);
    try std.testing.expectEqualStrings("Archive.custom.tar.gz", custom);
}


test "TAR.GZ cannot retain keyboard focus in disabled password fields" {
    const InputFocus = @import("archive_create_dialog.zig").InputFocus;
    try std.testing.expectEqual(InputFocus.name, keyboardFocus(.tar_gz, .password));
    try std.testing.expectEqual(InputFocus.name, keyboardFocus(.tar_gz, .password_confirm));
    try std.testing.expectEqual(InputFocus.name, keyboardFocus(.tar_gz, .name));
    try std.testing.expectEqual(InputFocus.password, keyboardFocus(.zip, .password));
}
