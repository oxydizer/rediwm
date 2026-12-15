//! Files in chooser mode: the portal file dialog's footer, filters and results.

const std = @import("std");
const io_thread_guard = @import("io_thread_guard.zig");
const i18n = @import("i18n");
const tr = i18n.tr;
const App = @import("app.zig").App;
const c = @import("c_gfx");
const header = @import("header.zig");
const shell_ui = @import("ui").cairo;
const ui_button = @import("ui").widgets.button;
const ui_theme = @import("ui").theme;
const app_requests = @import("app_requests.zig");
const io_requests = @import("io_requests.zig");
const chooser_mod = @import("chooser.zig");
const completion = @import("app_chooser_completion.zig");
const multiple = @import("app_chooser_multiple.zig");
const Focus = @import("app_model.zig").Focus;
const setSource = @import("app_draw.zig").setSource;
const drawEllipsis = @import("app_draw.zig").drawEllipsis;
const drawText = @import("app_draw.zig").drawText;

pub const Submission = struct {
    source: enum { other, named, recent, selected, multiple } = .other,
    target: ?[]u8 = null,
    epoch: usize = 0,
    revision: usize = 0,
};

pub const Replace = struct { path: []u8, destination: ?[]u8, revision: usize };
pub const SubmitIntent = enum { accept, navigate };

pub fn invalidateChooserSubmission(self: *App) void {
    self.chooser_epoch +%= 1;
    if (self.chooser_replace) |replace| {
        self.allocator.free(replace.path);
        if (replace.destination) |path| self.allocator.free(path);
    }
    self.chooser_replace = null;
}

pub fn hasReplace(self: *const App) bool {
    const replace = self.chooser_replace orelse return false;
    return replace.revision == self.filename.text_revision;
}

fn cancelChooser(self: *App, dismiss_replace: bool) void {
    const close = !dismiss_replace or !hasReplace(self);
    invalidateChooserSubmission(self);
    if (close) self.chooser_done = true;
}

pub fn configureChooser(self: *App, options: chooser_mod.Options) !void {
    self.chooser = options;
    if (options.filters.len > 0) self.chooser.?.filter_index = @min(options.filter_index, options.filters.len - 1);
    for (options.filters) |filter| try self.chooser_filter_labels.append(self.allocator, filter.name);
    self.list_view = true;
    if (self.preferences_path) |path| self.allocator.free(path);
    self.preferences_path = null;
    self.setChooserName(options.current_name);
    for (options.choices) |choice| {
        var selected: []const u8 = if (choice.values.len == 0) "false" else choice.values[0].id;
        if (choice.values.len == 0 and std.mem.eql(u8, choice.selected, "true")) selected = "true";
        for (choice.values) |value| if (std.mem.eql(u8, choice.selected, value.id)) {
            selected = value.id;
        };
        try self.chooser_choices.append(self.allocator, selected);
    }
    self.h = @max(self.h, self.footerHeight() + 300);
    self.focus = if (options.mode == .save) .filename else .file_view;
    self.filename.selectStem();
    self.updateTitle();
}

pub fn setChooserName(self: *App, name: []const u8) void {
    self.filename.set(self.allocator, name) catch return;
    self.text_dragging = false;
    invalidateChooserSubmission(self);
    completion.dismiss(self);
}

pub fn chooserRect(self: *App, index: usize) header.Rect {
    const width: f64 = @floatFromInt(self.w);
    const top: f64 = @floatFromInt(self.h - self.footerHeight());
    // Accept (1) and Cancel (2) share the right end, in the user's order.
    if (index == 1 or index == 2) {
        const pair = @import("app_dialog_buttons.zig").cancelAndPrimary(width - 210, width - 16, top + @as(f64, if (self.w >= 800) 24 else 60), 36, 92, 92, 10, @import("ui").widgets.dialog_footer.preferred);
        return if (index == 1) pair.primary else pair.cancel;
    }
    if (self.w >= 800) return switch (index) {
        0 => .{ .x = 96, .y = top + 24, .w = width - 508, .h = 36 },
        1 => .{ .x = width - 108, .y = top + 24, .w = 92, .h = 36 },
        2 => .{ .x = width - 210, .y = top + 24, .w = 92, .h = 36 },
        3 => .{ .x = width - 400, .y = top + 24, .w = 178, .h = 36 },
        else => .{ .x = 16, .y = top + 82 + @as(f64, @floatFromInt(index - 4)) * 36, .w = width - 32, .h = 32 },
    };
    return switch (index) {
        0 => .{ .x = 96, .y = top + 12, .w = width - 112, .h = 34 },
        1 => .{ .x = width - 108, .y = top + 60, .w = 92, .h = 36 },
        2 => .{ .x = width - 210, .y = top + 60, .w = 92, .h = 36 },
        3 => .{ .x = 16, .y = top + 60, .w = width - 242, .h = 36 },
        else => .{ .x = 16, .y = top + 108 + @as(f64, @floatFromInt(index - 4)) * 36, .w = width - 32, .h = 32 },
    };
}

pub fn cycleChooserFilter(self: *App, reverse: bool) void {
    const opts = &self.chooser.?;
    if (opts.filters.len == 0) return;
    invalidateChooserSubmission(self);
    opts.filter_index = (opts.filter_index + opts.filters.len + (if (reverse) @as(usize, 0) else 2) - 1) % opts.filters.len;
    self.rebuildView();
    self.invalidate();
}

pub fn chooserClick(self: *App, x: f64, y: f64, button: u32) bool {
    if (y < @as(f64, @floatFromInt(self.h - self.footerHeight()))) {
        if (hasReplace(self)) invalidateChooserSubmission(self);
        return false;
    }
    if (button != 0x110) return true;
    if (self.chooserRect(1).contains(x, y)) self.acceptChooser(.accept) else if (self.chooserRect(2).contains(x, y)) {
        cancelChooser(self, true);
    } else if (self.chooserRect(0).contains(x, y) and self.chooser.?.mode != .folder) {
        if (hasReplace(self)) invalidateChooserSubmission(self);
        if (self.focus != .filename) {
            self.filename.interruptClicks();
            self.filename.scroll = 0;
        }
        self.focus = .filename;
        @import("app_paint.zig").pressNameEditor(self, &self.filename, x, y, .filename);
    } else if (self.chooserRect(3).contains(x, y)) {
        self.focus = .chooser_filter;
        if (self.chooser.?.filters.len > 0) {
            const area = self.chooserRect(3);
            self.openMenu(.chooser_filter, area.x, area.y - @as(f64, @floatFromInt(self.chooser.?.filters.len * 30 + 12)));
        }
    } else for (self.chooser.?.choices, 0..) |choice, i| {
        if (!self.chooserRect(i + 4).contains(x, y)) continue;
        if (choice.values.len == 0) {
            self.chooser_choices.items[i] = if (std.mem.eql(u8, self.chooser_choices.items[i], "true")) "false" else "true";
        } else {
            var next: usize = 0;
            for (choice.values, 0..) |value, j| if (std.mem.eql(u8, value.id, self.chooser_choices.items[i])) {
                next = (j + 1) % choice.values.len;
            };
            self.chooser_choices.items[i] = choice.values[next].id;
        }
        break;
    }
    self.invalidate();
    return true;
}

pub fn chooserKey(self: *App, sym: u32, utf8: []const u8) bool {
    if (completion.key(self, sym)) return true;
    if (sym == c.XKB_KEY_Escape and self.focus != .location_bar and self.focus != .search) {
        cancelChooser(self, true);
        self.invalidate();
        return true;
    }
    if (sym == c.XKB_KEY_Tab or sym == c.XKB_KEY_ISO_Left_Tab) {
        var order_buf: [14]Focus = undefined;
        const base = [_]Focus{ .location_bar, .file_view, .filename, .chooser_filter };
        @memcpy(order_buf[0..base.len], &base);
        const choices = self.chooser.?.choices.len;
        @memset(order_buf[4 .. 4 + choices], .chooser_choice);
        // The two buttons in the order they are shown.
        const cancel_first = @import("ui").widgets.dialog_footer.preferred == .trailing;
        order_buf[4 + choices] = if (cancel_first) .chooser_cancel else .chooser_accept;
        order_buf[5 + choices] = if (cancel_first) .chooser_accept else .chooser_cancel;
        const order = order_buf[0 .. 6 + choices];
        var index: usize = 0;
        for (order, 0..) |focus, i| if (focus == self.focus) {
            index = i;
        };
        if (self.focus == .chooser_choice) index = 4 + self.chooser_choice_index;
        index = (index + (if (self.shift) order.len - 1 else 1)) % order.len;
        self.focus = order[index];
        if (self.focus == .chooser_choice) self.chooser_choice_index = index - 4;
        if (self.focus == .filename and !multiple.enabled(self)) self.filename.selectStem();
        if (self.focus == .location_bar and self.search_visible) {
            self.search_visible = false;
            self.search.text.clearRetainingCapacity();
            self.search.cursor = 0;
            self.rebuildView();
        }
        self.invalidate();
        return true;
    }
    if (self.ctrl and (sym == c.XKB_KEY_l or sym == c.XKB_KEY_L or sym == c.XKB_KEY_f or sym == c.XKB_KEY_F)) return false;
    if (self.focus == .filename) {
        if (sym == c.XKB_KEY_Return or sym == c.XKB_KEY_KP_Enter) self.acceptChooser(.accept) else self.editKey(&self.filename, sym, utf8);
        completion.noteCaret(self);
        return true;
    }
    if (self.focus == .chooser_choice) {
        if (sym == c.XKB_KEY_Return or sym == c.XKB_KEY_space or sym == c.XKB_KEY_Right) {
            const area = self.chooserRect(self.chooser_choice_index + 4);
            _ = self.chooserClick(area.x + 1, area.y + 1, 0x110);
        }
        return true;
    }
    if (self.focus == .chooser_filter) {
        if (sym == c.XKB_KEY_space or sym == c.XKB_KEY_Return or sym == c.XKB_KEY_Right or sym == c.XKB_KEY_Left) self.cycleChooserFilter(sym == c.XKB_KEY_Left);
        return true;
    }
    if (self.focus == .chooser_accept or self.focus == .chooser_cancel) {
        if (sym == c.XKB_KEY_Return or sym == c.XKB_KEY_space) {
            if (self.focus == .chooser_accept) self.acceptChooser(.accept) else cancelChooser(self, false);
        }
        return true;
    }
    if (self.focus == .file_view) {
        if (sym == c.XKB_KEY_F2 or sym == c.XKB_KEY_Delete or sym == c.XKB_KEY_Menu or sym == c.XKB_KEY_F10) return true;
        if (self.ctrl) switch (sym) {
            c.XKB_KEY_n, c.XKB_KEY_N => {
                if (self.shift) self.openNewFolderDialog();
                return true;
            },
            c.XKB_KEY_x, c.XKB_KEY_X, c.XKB_KEY_c, c.XKB_KEY_C, c.XKB_KEY_v, c.XKB_KEY_V => return true,
            c.XKB_KEY_a, c.XKB_KEY_A => if (!self.chooser.?.multiple) {
                return true;
            },
            else => {},
        };
        if (sym == c.XKB_KEY_Return or sym == c.XKB_KEY_KP_Enter) {
            if (self.focused_index) |idx| {
                if (idx < self.items.items.len and self.items.items[idx].is_dir) {
                    self.activateItem(idx);
                    return true;
                }
            }
            self.acceptChooser(.accept);
            return true;
        }
    }
    return false;
}

pub fn acceptChooser(self: *App, intent: SubmitIntent) void {
    completion.dismiss(self);
    self.collectChooser(intent) catch {
        self.setStatusNotice(tr("Choose an accessible file or folder and a valid filename."), true);
    };
    self.invalidate();
}

/// Checks the choice on the I/O service; `finishChooser` acts on the
/// verdict. What needs no filesystem (names, the selection) is checked here.
pub fn collectChooser(self: *App, intent: SubmitIntent) !void {
    const opts = self.chooser orelse return;
    if (self.closed or self.chooser_done or waitingForSubmission(self)) return;
    for (opts.files) |name| if (!chooser_mod.validName(name)) return error.InvalidName;
    var check: io_requests.ChooserCheck = .{
        .mode = if (intent == .navigate) .navigate else switch (opts.mode) {
            .open => .open,
            .save => .save,
            .folder => .folder,
        },
        .parent = self.history.current,
        .files = opts.files,
    };
    var submission: Submission = .{ .epoch = self.chooser_epoch, .revision = self.filename.text_revision };
    var selected: std.ArrayList([]const u8) = .empty;
    defer selected.deinit(self.allocator);
    if (multiple.enabled(self)) {
        try multiple.prepareSubmission(self);
        submission.source = .multiple;
        check.atomic_open = true;
        check.selected = self.chooser_selection.paths.items;
    } else if (opts.mode == .save or (opts.mode == .open and !opts.multiple and self.filename.text.items.len > 0)) {
        const name = self.filename.text.items;
        const absolute = std.fs.path.isAbsolute(name);
        const explicit = @import("chooser_completion.zig").splitPath(name).prefix.len != 0 or
            std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..");
        const recent_name = self.isRecent() and !absolute;
        if (name.len == 0 or std.mem.indexOfScalar(u8, name, 0) != null or
            ((!explicit or recent_name) and !chooser_mod.validName(name))) return error.InvalidName;
        check.resolve_path = explicit;
        submission.source = if (recent_name) .recent else .named;
        submission.target = if (recent_name)
            try self.allocator.dupe(u8, selectedPath(self, name) orelse return error.NoSelection)
        else if (absolute)
            try self.allocator.dupe(u8, name)
        else
            try std.fs.path.join(self.allocator, &.{ self.history.current, name });
        check.named = submission.target;
        if (hasReplace(self) and std.mem.eql(u8, self.chooser_replace.?.path, check.named.?)) {
            check.overwrite_confirmed = true;
            check.overwrite_destination = self.chooser_replace.?.destination;
        }
    } else {
        for (self.items.items) |item| {
            if (!item.selected or item.is_broken or item.is_dir != (opts.mode == .folder)) continue;
            try selected.append(self.allocator, item.path);
            if (!opts.multiple) break;
        }
        check.selected = selected.items;
        if (opts.mode == .folder and !self.loading and self.error_message == null) check.fallback = self.history.current;
        if (opts.mode == .open and !opts.multiple) {
            submission.source = .selected;
            if (selected.items.len != 0) submission.target = try self.allocator.dupe(u8, selected.items[0]);
        }
    }
    // The pending entry owns the target from here, sent or not.
    if (!app_requests.send(self, .{ .chooser = check }, .{ .chooser = submission })) return error.Unavailable;
}

pub fn navigateMultipleSuggestion(self: *App, path: []const u8) void {
    if (!multiple.enabled(self) or waitingForSubmission(self)) return;
    const target = self.allocator.dupe(u8, path) catch return;
    _ = app_requests.send(self, .{ .chooser = .{
        .mode = .navigate,
        .named = target,
        .resolve_path = true,
    } }, .{ .chooser = .{
        .source = .named,
        .target = target,
        .epoch = self.chooser_epoch,
        .revision = self.filename.text_revision,
    } });
}

fn selectedPath(self: *const App, recent_name: ?[]const u8) ?[]const u8 {
    for (self.items.items) |item| {
        if (!item.selected) continue;
        if (recent_name) |name| {
            if (std.mem.eql(u8, name, item.name)) return item.path;
        } else if (!item.is_broken and !item.is_dir) return item.path;
    }
    return null;
}

fn submissionCurrent(self: *const App, submission: Submission) bool {
    if (self.closed or self.chooser_done) return false;
    if (submission.source == .other) return true;
    if (submission.epoch != self.chooser_epoch or submission.revision != self.filename.text_revision) return false;
    const path = switch (submission.source) {
        .recent => selectedPath(self, self.filename.text.items),
        .selected => selectedPath(self, null),
        else => return true,
    };
    return if (path) |current| std.mem.eql(u8, current, submission.target orelse return false) else submission.target == null;
}

pub fn waitingForSubmission(self: *const App) bool {
    for (self.service.requests[0..self.service.request_count]) |entry| {
        if (entry.pending == .chooser and submissionCurrent(self, entry.pending.chooser)) return true;
    }
    return false;
}

/// The service checked the choice (`collectChooser`).
pub fn finishChooser(self: *App, submission: *Submission, result: *io_requests.ChooserResult) void {
    if (!submissionCurrent(self, submission.*)) return;
    switch (result.verdict) {
        .navigate => if (submission.source == .named or submission.source == .recent) {
            if (submission.target) |path| self.navigate(result.destination orelse path);
        },
        .confirm_overwrite => if (submission.target) |path| {
            invalidateChooserSubmission(self);
            self.chooser_replace = .{ .path = path, .destination = result.destination, .revision = submission.revision };
            submission.target = null;
            result.destination = null;
        },
        .inaccessible, .no_selection => {
            if (hasReplace(self)) invalidateChooserSubmission(self);
            self.setStatusNotice(tr("Choose an accessible file or folder and a valid filename."), true);
        },
        .accept => {
            self.chooser_paths.ensureTotalCapacity(self.allocator, result.paths.len) catch {
                self.setStatusNotice(tr("Choose an accessible file or folder and a valid filename."), true);
                self.invalidate();
                return;
            };
            for (self.chooser_paths.items) |path| self.allocator.free(path);
            self.chooser_paths.clearRetainingCapacity();
            for (result.paths) |path| self.chooser_paths.appendAssumeCapacity(path);
            // The paths now belong to the chooser.
            self.allocator.free(result.paths);
            result.paths = &.{};
            self.chooser_done = true;
            self.chooser_accepted = true;
        },
    }
    self.invalidate();
}

pub fn renderChooser(self: *App, cr: *c.cairo_t) void {
    const opts = self.chooser.?;
    const replace = hasReplace(self);
    const top: f64 = @floatFromInt(self.h - self.footerHeight());
    setSource(cr, ui_theme.global.app_bar);
    c.cairo_rectangle(cr, 0, top, @floatFromInt(self.w), @floatFromInt(self.footerHeight()));
    c.cairo_fill(cr);
    setSource(cr, ui_theme.global.app_divider);
    c.cairo_rectangle(cr, 0, top, @floatFromInt(self.w), 1);
    c.cairo_fill(cr);
    setSource(cr, ui_theme.global.window_fg);
    drawText(cr, if (opts.mode == .folder) tr("Folder:") else tr("File name:"), 16, self.chooserRect(0).y + 23, shell_ui.textSize(), false);
    if (opts.mode == .folder) {
        drawEllipsis(cr, self.history.current, 96, self.chooserRect(0).y + 23, self.chooserRect(0).w, shell_ui.textSize(), false);
    } else self.renderEditor(cr, &self.filename, self.chooserRect(0), self.focus == .filename, false);
    for (1..4) |i| {
        const area = self.chooserRect(i);
        const text = switch (i) {
            1 => if (replace) tr("Replace") else if (opts.accept_label.len > 0) opts.accept_label else switch (opts.mode) {
                .open => tr("Open"),
                .save => tr("Save"),
                .folder => tr("Select"),
            },
            2 => tr("Cancel"),
            else => if (opts.filters.len == 0) tr("All files") else opts.filters[opts.filter_index].name,
        };
        var layer = shell_ui.Layer.begin(cr, .{ .x = @floatCast(area.x), .y = @floatCast(area.y), .w = @floatCast(area.w), .h = @floatCast(area.h) }) orelse continue;
        ui_button.paint(&layer.renderer, layer.local(), .{ .label = text, .variant = if (i == 1) .primary else .secondary, .alignment = if (i == 3) .left else .center, .trailing_icon = if (i == 3 and opts.filters.len > 0) .chevron_down else null }, .{ .pointer = if (i == 3 and opts.filters.len == 0) .disabled else if (area.contains(self.mouse_x, self.mouse_y)) .hover else .idle, .selected = self.focus == (switch (i) {
            1 => Focus.chooser_accept,
            2 => Focus.chooser_cancel,
            else => Focus.chooser_filter,
        }) });
        layer.finish();
    }
    for (opts.choices, 0..) |choice, i| {
        var buf: [512]u8 = undefined;
        var value_label = self.chooser_choices.items[i];
        for (choice.values) |value| if (std.mem.eql(u8, value.id, value_label)) {
            value_label = value.label;
            break;
        };
        const label = std.fmt.bufPrint(&buf, "{s}: {s}", .{ choice.label, value_label }) catch choice.label;
        const area = self.chooserRect(i + 4);
        var layer = shell_ui.Layer.begin(cr, .{ .x = @floatCast(area.x), .y = @floatCast(area.y), .w = @floatCast(area.w), .h = @floatCast(area.h) }) orelse continue;
        ui_button.paint(&layer.renderer, layer.local(), .{ .label = label }, .{ .selected = self.focus == .chooser_choice and self.chooser_choice_index == i, .pointer = if (area.contains(self.mouse_x, self.mouse_y)) .hover else .idle });
        layer.finish();
    }
    if (replace or self.status_notice != null) {
        setSource(cr, ui_theme.global.window_fg);
        drawEllipsis(cr, if (replace) tr("A file with this name exists. Replace it?") else self.status_notice.?, 16, top + (if (self.w >= 800) @as(f64, 78) else 56), @floatFromInt(self.w - 32), shell_ui.textSize(), false);
    }
}
