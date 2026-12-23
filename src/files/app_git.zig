//! The window's side of Git operations: sending them to the I/O service
//! (`git_ops.zig` runs them on a worker), finishing them when the reply
//! arrives, Git View's context menu, the branch-switch confirmation and the
//! "Commit changes" dialog (`git_commit_dialog.zig` for its model and
//! geometry). The window never waits for Git.

const std = @import("std");
const i18n = @import("i18n");
const tr = i18n.tr;
const App = @import("app.zig").App;
const c = @import("c_gfx");
const git = @import("git.zig");
const git_ops = @import("git_ops.zig");
const app_requests = @import("app_requests.zig");
const io_requests = @import("io_requests.zig");
const commit_dialog = @import("git_commit_dialog.zig");
const FileAction = @import("app_model.zig").FileAction;
const header = @import("header.zig");
const ui = @import("ui");
const shell_ui = ui.cairo;
const ui_theme = ui.theme;
const ui_field = ui.widgets.field;
const ui_dialog = ui.widgets.dialog;
const text_area = ui.text_area;
const text_area_paint = ui.text_area_paint;
const app_draw = @import("app_draw.zig");

/// What a Git reply finishes (`app_requests.Pending.git`).
pub const Pending = union(enum) {
    init,
    create_branch,
    /// Owned: the branch asked for, to ask again with `confirmed`.
    switch_branch: struct { name: []u8 },
    commit,
    /// Owned: the file on disk the editor compares with what Git returns.
    old_version: struct { path: [:0]u8 },

    pub fn deinit(self: *Pending, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .switch_branch => |branch| allocator.free(branch.name),
            .old_version => |version| allocator.free(version.path),
            else => {},
        }
    }
};

fn send(self: *App, operation: @FieldType(io_requests.Git, "op"), pending: Pending) bool {
    return app_requests.send(self, .{ .git = .{ .environ = self.environ, .op = operation } }, .{ .git = pending });
}

/// "Initialize Git repository" in the View menu.
pub fn initRepository(self: *App) void {
    if (self.gitState() != .ordinary or app_requests.waiting(self, .git)) return;
    if (send(self, .{ .init = .{ .dir = self.history.current } }, .init))
        self.setStatusNotice(tr("Creating a Git repository…"), false);
}

/// New Branch: create `name` from HEAD and switch to it.
pub fn createBranch(self: *App, name: []const u8) void {
    const repo = self.foundRepository() orelse return;
    if (app_requests.waiting(self, .git)) return self.setStatusNotice(tr("A Git operation is still running"), true);
    _ = send(self, .{ .create_branch = .{ .root = repo.root, .name = name } }, .create_branch);
}

/// A branch row was clicked. Unless `confirmed`, the service checks for
/// changed files first and the reply may ask.
pub fn switchBranch(self: *App, name: []const u8, confirmed: bool) void {
    const repo = self.foundRepository() orelse return;
    if (app_requests.waiting(self, .git)) return;
    const owned = self.allocator.dupe(u8, name) catch return;
    if (send(self, .{ .switch_branch = .{ .root = repo.root, .name = name, .confirmed = confirmed } }, .{ .switch_branch = .{ .name = owned } }))
        self.setStatusNotice(tr("Switching branches…"), false);
}

pub fn finish(self: *App, pending: *Pending, outcome: git_ops.Outcome) void {
    switch (pending.*) {
        .init => {
            if (!outcome.ok) return self.setStatusNotice(outcome.message(), true);
            self.setStatusNotice(tr("Git repository created"), false);
            self.refresh();
        },
        .create_branch => {
            if (!outcome.ok) return self.setStatusNotice(outcome.message(), true);
            self.setStatusNotice(tr("Switched to the new branch"), false);
            self.refresh();
        },
        .switch_branch => |branch| {
            if (outcome.needs_confirmation > 0) return askToSwitch(self, branch.name, outcome.needs_confirmation);
            if (!outcome.ok) return self.setStatusNotice(outcome.message(), true);
            var buf: [200]u8 = undefined;
            self.setStatusNotice(i18n.fmt(&buf, tr("Switched to {branch}"), .{ .branch = branch.name }) catch tr("Switched branches"), false);
            self.refresh();
        },
        .commit => finishCommit(self, outcome),
        .old_version => |version| {
            if (!outcome.ok) return self.setStatusNotice(outcome.message(), true);
            openCompare(self, version.path, outcome);
        },
    }
}

fn askToSwitch(self: *App, name: []const u8, changed: usize) void {
    if (self.dialog != null) return;
    const owned = self.allocator.dupe(u8, name) catch return;
    self.dialog = .{ .kind = .git_switch, .title = tr("Switch branches?"), .target_path = owned, .git_changed = changed };
    self.invalidate();
}

/// The confirmation's message.
pub fn switchMessage(self: *const App, buf: []u8) []const u8 {
    const dlg = self.dialog orelse return "";
    const name = dlg.target_path orelse "";
    return if (dlg.git_changed == 1)
        i18n.fmt(buf, tr("1 changed file will move with you to {branch}."), .{ .branch = name }) catch ""
    else
        i18n.fmt(buf, tr("{count} changed files will move with you to {branch}."), .{ .count = dlg.git_changed, .branch = name }) catch "";
}

/// "Switch" in the confirmation.
pub fn confirmSwitch(self: *App) void {
    const dlg = self.dialog orelse return;
    const name = self.allocator.dupe(u8, dlg.target_path orelse return) catch return;
    defer self.allocator.free(name);
    self.closeDialog();
    switchBranch(self, name, true);
}

// Git View's context menu ----------------------------------------------------

pub fn fileActions(self: *App) []const FileAction {
    var count: usize = 0;
    var missing = false;
    var deeper = false;
    for (self.items.items) |item| {
        if (!item.selected or item.transfer_ghost or item.transfer_stub) continue;
        count += 1;
        missing = missing or item.missing;
        deeper = std.mem.indexOfScalar(u8, item.label, '/') != null;
    }
    if (count == 0) return &.{};
    // A deleted file has nothing to open.
    if (missing) return &.{.commit_selected};
    // One file: it can be compared with its committed version.
    if (count == 1 and deeper) return &.{ .commit_selected, .view_changes, .open_containing_folder, .open, .properties };
    if (count == 1) return &.{ .commit_selected, .view_changes, .open, .properties };
    return &.{ .commit_selected, .open, .properties };
}

/// The selected file beside its committed version, in the editor: Git
/// gives the old text on a worker (`git_ops.oldVersion`), then the editor
/// opens the file with it (`openCompare`).
pub fn viewChanges(self: *App) void {
    const repo = self.repository() orelse return;
    for (self.items.items) |item| {
        if (!item.selected or item.missing) continue;
        const rel = relativeTo(repo.root, item.path) orelse return;
        var orig: ?[]const u8 = null;
        for (repo.changes) |change| if (std.mem.eql(u8, change.path, rel)) {
            orig = change.orig;
        };
        const owned = self.allocator.dupeSentinel(u8, item.path, 0) catch return;
        if (!send(self, .{ .old_version = .{ .root = repo.root, .path = rel, .orig = orig } }, .{ .old_version = .{ .path = owned } })) {
            self.allocator.free(owned);
        }
        return;
    }
}

fn openCompare(self: *App, path: []const u8, outcome: git_ops.Outcome) void {
    const file = outcome.file();
    const branch = if (self.foundRepository()) |repo| repo.branch else "HEAD";
    var buf: [160]u8 = undefined;
    const label = if (outcome.oid().len > 0)
        std.fmt.bufPrint(&buf, "{s} ({s})", .{ branch, outcome.oid() }) catch branch
    else
        branch;
    if (!@import("app_opening.zig").openInEditorComparing(self, path, file, label)) {
        // The editor never gets it: nothing else will remove the file.
        const file_z = self.allocator.dupeSentinel(u8, file, 0) catch return;
        defer self.allocator.free(file_z);
        _ = c.unlink(file_z);
    }
}

pub fn openContainingFolder(self: *App) void {
    for (self.items.items) |item| {
        if (!item.selected) continue;
        const parent = std.fs.path.dirname(item.path) orelse return;
        const owned = self.allocator.dupe(u8, parent) catch return;
        defer self.allocator.free(owned);
        self.navigate(owned);
        return;
    }
}

// The commit dialog ------------------------------------------------------------

/// Opens "Commit changes" for the selected rows of Git View.
pub fn openCommitDialog(self: *App) void {
    const repo = self.repository() orelse return;
    if (self.dialog != null) return;
    const a = self.allocator;
    var files: std.ArrayList(commit_dialog.File) = .empty;
    var paths: std.ArrayList([]u8) = .empty;
    var ok = false;
    defer if (!ok) {
        for (files.items) |file| a.free(file.path);
        files.deinit(a);
        for (paths.items) |path| a.free(path);
        paths.deinit(a);
    };
    for (self.items.items) |item| {
        if (!item.selected or item.transfer_ghost or item.transfer_stub) continue;
        const relative = relativeTo(repo.root, item.path) orelse continue;
        files.append(a, .{ .path = a.dupe(u8, relative) catch return, .status = item.git_status, .lines = item.git_lines }) catch return;
        paths.append(a, a.dupe(u8, relative) catch return) catch return;
        // A rename commits its old path too, or the old file stays.
        for (repo.changes) |change| {
            if (change.status != .renamed or !std.mem.eql(u8, change.path, relative)) continue;
            if (change.orig) |orig| paths.append(a, a.dupe(u8, orig) catch return) catch return;
        }
    }
    if (files.items.len == 0) return self.setStatusNotice(tr("Select the files to commit"), true);
    const root = a.dupe(u8, repo.root) catch return;
    const branch = a.dupe(u8, repo.branch) catch {
        a.free(root);
        return;
    };
    const owned_files = files.toOwnedSlice(a) catch {
        a.free(root);
        a.free(branch);
        return;
    };
    const owned_paths = paths.toOwnedSlice(a) catch {
        for (owned_files) |owned_file| a.free(owned_file.path);
        a.free(owned_files);
        a.free(root);
        a.free(branch);
        return;
    };
    ok = true;
    self.dialog = .{ .kind = .git_commit, .title = tr("Commit changes"), .git_commit = .{
        .allocator = a,
        .root = root,
        .branch = branch,
        .files = owned_files,
        .paths = owned_paths,
    } };
    self.invalidate();
}

fn relativeTo(root: []const u8, path: []const u8) ?[]const u8 {
    if (path.len <= root.len + 1 or !std.mem.startsWith(u8, path, root) or path[root.len] != '/') return null;
    return path[root.len + 1 ..];
}

fn state(self: *App) ?*commit_dialog.State {
    if (self.dialog) |*dlg| if (dlg.git_commit) |*dialog_state| return dialog_state;
    return null;
}

/// Commit: sends the commit; the dialog waits for the reply.
pub fn commit(self: *App) void {
    const dialog_state = state(self) orelse return;
    if (!dialog_state.canCommit()) return;
    const paths: []const []const u8 = @ptrCast(dialog_state.paths);
    dialog_state.error_len = 0;
    dialog_state.busy = true;
    if (!send(self, .{ .commit = .{ .root = dialog_state.root, .branch = dialog_state.branch, .paths = paths, .message = dialog_state.message.text.items } }, .commit)) {
        // Sending can finish inline (tests) and close the dialog.
        if (state(self)) |still| {
            still.busy = false;
            still.setError(tr("Busy, try again"));
        }
    }
    self.invalidate();
}

fn finishCommit(self: *App, outcome: git_ops.Outcome) void {
    if (state(self)) |dialog_state| {
        dialog_state.busy = false;
        if (!outcome.ok) {
            // The dialog stays, with the message the user wrote.
            dialog_state.setError(outcome.message());
            self.invalidate();
            return;
        }
        self.closeDialog();
    } else if (!outcome.ok) return self.setStatusNotice(outcome.message(), true);
    var buf: [240]u8 = undefined;
    const text = if (outcome.message().len > 0)
        outcome.message()
    else
        i18n.fmt(&buf, tr("Committed {id}"), .{ .id = outcome.oid() }) catch tr("Committed");
    self.setStatusNotice(text, outcome.message().len > 0);
    self.refresh();
}

/// Text measured the way the dialog paints it, without a Cairo context:
/// at the window's scale from the last paint.
const Measure = struct {
    size: f64,
    scale: f32,

    fn get(self: *const Measure) text_area.Measure {
        return .{ .context = self, .width = width };
    }
    fn width(context: *const anyopaque, bytes: []const u8) f64 {
        const self: *const Measure = @ptrCast(@alignCast(context));
        return ui.text.measureWidthF(bytes, .manrope, @floatCast(self.size), self.scale) catch 0;
    }
};

fn fieldText(self: *App, geometry: commit_dialog.Geometry) header.Rect {
    _ = self;
    const area = ui_field.arrange(.{ .x = @floatCast(geometry.field.x), .y = @floatCast(geometry.field.y), .w = @floatCast(geometry.field.w), .h = @floatCast(geometry.field.h) }, .{}, ui_theme.shellPalette()).text;
    // The single-line arrangement centers one line; a multi-line field starts
    // at the top with the same inset.
    const inset = @max(6, area.x - @as(f32, @floatCast(geometry.field.x)));
    return .{ .x = area.x, .y = geometry.field.y + inset, .w = area.w, .h = geometry.field.h - 2 * inset };
}

fn relayout(self: *App, dialog_state: *commit_dialog.State, area: header.Rect, measure: text_area.Measure) void {
    dialog_state.layout.update(self.allocator, dialog_state.message.text.items, dialog_state.message.text_revision, area.w, measure) catch {};
}

/// What the message field shows: the message, or that with a composition in
/// place of its selection. `layout` holds its lines.
const Shown = struct {
    text: []const u8,
    layout: *text_area.Layout,
    composed: ?ui.composition.Composed = null,

    fn init(self: *App, dialog_state: *commit_dialog.State, area: header.Rect, measure: text_area.Measure) Shown {
        relayout(self, dialog_state, area, measure);
        dialog_state.message.normalize();
        const text = dialog_state.message.text.items;
        const plain: Shown = .{ .text = text, .layout = &dialog_state.layout };
        if (self.preedit_editor != &dialog_state.message or self.preedit.items.len == 0) return plain;
        const buffer = &dialog_state.composed_text;
        buffer.resize(self.allocator, text.len + self.preedit.items.len) catch return plain;
        const selected = dialog_state.message.selection();
        const composed = ui.composition.Composed.init(text, .{ .start = selected[0], .end = selected[1] }, self.preedit.items, self.preedit.items.len, buffer.items) orelse return plain;
        const layout = &dialog_state.composed_layout;
        layout.width = -1;
        layout.update(self.allocator, composed.text, 0, area.w, measure) catch return plain;
        return .{ .text = composed.text, .layout = layout, .composed = composed };
    }
};

pub fn renderCommitDialog(self: *App, cr: *c.cairo_t) void {
    const dialog_state = state(self) orelse return;
    const geometry = commit_dialog.geometry(self.w, self.h, dialog_state.files.len, dialog_state.placement);
    const colors = ui_theme.shellPalette();
    dialog_state.scale = shell_ui.scaleOf(cr);
    const size: f64 = shell_ui.textSize();

    shell_ui.setSource(cr, ui_dialog.backdropColor());
    c.cairo_rectangle(cr, 0, 0, @floatFromInt(self.w), @floatFromInt(self.h));
    c.cairo_fill(cr);
    // A window like Properties: title bar with the app's chrome and Close.
    if (shell_ui.Layer.begin(cr, .{ .x = @floatCast(geometry.panel.x), .y = @floatCast(geometry.panel.y), .w = @floatCast(geometry.panel.w), .h = @floatCast(geometry.panel.h) })) |begun| {
        var layer = begun;
        const renderer = &layer.renderer;
        var palette = ui_theme.shellPalette();
        palette.fg = ui_theme.global.window_fg;
        palette.font_size = shell_ui.textSize();
        palette.button_font_size = shell_ui.textSize();
        renderer.palette = palette;
        ui_dialog.paintWindowFrame(renderer, layer.local(), ui_theme.global.app_toolbar);
        ui_dialog.paintWindowTitle(renderer, layer.local(), tr("Commit changes"), .git_branch, null);
        ui.widgets.button.paint(renderer, ui_dialog.closeBox(@floatCast(geometry.panel.w)), .{ .icon = .close, .variant = .chrome, .label = tr("Close") }, self.dialog.?.buttons.close.state);
        layer.finish();
    }
    const x = geometry.list.x;
    const right = geometry.list.x + geometry.list.w;
    // The branch, accented like the prototype.
    if (shell_ui.Layer.begin(cr, .{ .x = @floatCast(x), .y = @floatCast(geometry.branch_y - 13), .w = 16, .h = 16 })) |begun| {
        var layer = begun;
        layer.renderer.drawIcon(0, 0, 16, 16, .{ .id = .git_branch, .color = colors.accent });
        layer.finish();
    }
    app_draw.setSource(cr, colors.fg);
    app_draw.drawEllipsis(cr, dialog_state.branch, x + 24, geometry.branch_y, geometry.list.w - 24, size, false);
    rule(cr, x, right, geometry.first_rule_y, colors.fg);

    var buf: [120]u8 = undefined;
    app_draw.setSource(cr, colors.fg);
    const count = if (dialog_state.files.len == 1) tr("1 selected file") else i18n.fmt(&buf, tr("{count} selected files"), .{ .count = dialog_state.files.len }) catch "";
    app_draw.drawText(cr, count, x, geometry.count_y, size, true);

    // Files, scrolled when they don't fit.
    dialog_state.list_scroll = @min(dialog_state.list_scroll, dialog_state.files.len -| geometry.rows);
    for (dialog_state.files[dialog_state.list_scroll..][0..@min(geometry.rows, dialog_state.files.len - dialog_state.list_scroll)], 0..) |file, i| {
        const baseline = geometry.list.y + @as(f64, @floatFromInt(i)) * commit_dialog.row_height + 18;
        var counts_w: f64 = 0;
        if (file.lines) |lines| {
            var added_buf: [32]u8 = undefined;
            var removed_buf: [32]u8 = undefined;
            const added = std.fmt.bufPrint(&added_buf, "+{d}", .{lines.added}) catch "";
            const removed = std.fmt.bufPrint(&removed_buf, "−{d}", .{lines.removed}) catch "";
            const removed_w = app_draw.measureText(cr, removed, size, false);
            const added_w = app_draw.measureText(cr, added, size, false);
            app_draw.setSource(cr, ui_theme.global.danger);
            app_draw.drawText(cr, removed, right - removed_w, baseline, size, false);
            app_draw.setSource(cr, ui_theme.global.app_git_added);
            app_draw.drawText(cr, added, right - removed_w - 10 - added_w, baseline, size, false);
            counts_w = removed_w + added_w + 24;
        }
        app_draw.setSource(cr, colors.fg);
        const mark = file.status.label();
        app_draw.drawText(cr, mark, x, baseline, size, true);
        app_draw.drawEllipsis(cr, file.path, x + 22, baseline, @max(0, geometry.list.w - 22 - counts_w), size, false);
    }
    if (dialog_state.files.len > geometry.rows) {
        const more = i18n.fmt(&buf, tr("Scroll for {count} more"), .{ .count = dialog_state.files.len - geometry.rows - dialog_state.list_scroll }) catch "";
        if (dialog_state.list_scroll + geometry.rows < dialog_state.files.len) {
            app_draw.setSource(cr, app_draw.withAlpha(colors.fg, 0.6));
            const w = app_draw.measureText(cr, more, shell_ui.statusSize(), false);
            app_draw.drawText(cr, more, right - w, geometry.count_y, shell_ui.statusSize(), false);
        }
    }
    rule(cr, x, right, geometry.second_rule_y, colors.fg);

    app_draw.setSource(cr, colors.fg);
    app_draw.drawText(cr, tr("Commit message"), x, geometry.label_y, size, false);
    if (shell_ui.Layer.begin(cr, .{ .x = @floatCast(geometry.field.x), .y = @floatCast(geometry.field.y), .w = @floatCast(geometry.field.w), .h = @floatCast(geometry.field.h) })) |begun| {
        var layer = begun;
        _ = ui_field.paintFrame(&layer.renderer, layer.local(), .{}, .{ .focused = !dialog_state.busy, .trace_phase = self.field_trace_phase });
        layer.finish();
    }
    const area = fieldText(self, geometry);
    var measurer: Measure = .{ .size = size, .scale = dialog_state.scale };
    const shown = Shown.init(self, dialog_state, area, measurer.get());
    if (shown.composed) |view|
        dialog_state.message_scroll = text_area.scrollToLine(dialog_state.message_scroll, shown.layout.lineOf(view.cursor), lineHeight(dialog_state), area.h, shown.layout.lines.items.len);
    text_area_paint.paint(cr, .{ .x = area.x, .y = area.y, .w = area.w, .h = area.h }, shown.text, shown.layout, .{
        .size = size,
        .focused = !dialog_state.busy,
        .selection = if (shown.composed == null) dialog_state.message.selection() else .{ 0, 0 },
        .cursor = if (shown.composed) |view| view.cursor else dialog_state.message.cursor,
        .composition = if (shown.composed) |view| .{ view.range.start, view.range.end } else .{ 0, 0 },
        .placeholder = tr("Describe your changes…"),
        .scroll = dialog_state.message_scroll,
        .fg = colors.fg,
        .selection_color = colors.selectionColor(),
        .caret_color = colors.caretColor(),
        .caret_width = colors.caret_width,
        .accent = colors.accent,
    });

    // The rules the commit follows, or what went wrong.
    if (dialog_state.errorText()) |message| {
        app_draw.setSource(cr, ui_theme.global.danger);
        app_draw.drawEllipsis(cr, message, x, geometry.note_y, geometry.cancel.x - x - 12, shell_ui.statusSize(), false);
    } else {
        app_draw.setSource(cr, app_draw.withAlpha(colors.fg, 0.6));
        const note = if (dialog_state.busy) tr("Committing…") else tr("Files are committed as they are on disk. Hooks are not run.");
        app_draw.drawEllipsis(cr, note, x, geometry.note_y, geometry.cancel.x - x - 12, shell_ui.statusSize(), false);
    }
    self.renderButton(cr, geometry.cancel, tr("Cancel"), 2);
    self.renderButton(cr, geometry.commit, tr("Commit"), 1);
}

pub fn traceRect(self: *App) ?header.Rect {
    const dialog_state = state(self) orelse return null;
    if (dialog_state.busy) return null;
    const rect = commit_dialog.geometry(self.w, self.h, dialog_state.files.len, dialog_state.placement).field;
    return if (rect.w > 0 and rect.h > 0) rect else null;
}

/// Where a composition starts, in window coordinates, for the input method.
pub fn caretRect(self: *App) ?header.Rect {
    const dialog_state = state(self) orelse return null;
    const geometry = commit_dialog.geometry(self.w, self.h, dialog_state.files.len, dialog_state.placement);
    const area = fieldText(self, geometry);
    var measurer: Measure = .{ .size = shell_ui.textSize(), .scale = dialog_state.scale };
    const measure = measurer.get();
    relayout(self, dialog_state, area, measure);
    const caret = dialog_state.layout.caret(dialog_state.message.text.items, dialog_state.message.selection()[0], measure);
    const line_h = lineHeight(dialog_state);
    return .{ .x = area.x + caret.x, .y = area.y + @as(f64, @floatFromInt(caret.line)) * line_h - dialog_state.message_scroll, .w = 2, .h = line_h };
}

fn rule(cr: *c.cairo_t, x0: f64, x1: f64, y: f64, foreground: [4]f32) void {
    app_draw.setSource(cr, app_draw.withAlpha(foreground, 0.12));
    c.cairo_rectangle(cr, x0, y, x1 - x0, 1);
    c.cairo_fill(cr);
}

pub fn commitDialogClick(self: *App, x: f64, y: f64) void {
    const dialog_state = state(self) orelse return;
    if (dialog_state.busy) return;
    const geometry = commit_dialog.geometry(self.w, self.h, dialog_state.files.len, dialog_state.placement);
    if (geometry.commit.contains(x, y)) return commit(self);
    if (geometry.cancel.contains(x, y) or geometry.close.contains(x, y)) return self.closeDialog();
    if (geometry.field.contains(x, y)) {
        const area = fieldText(self, geometry);
        var measurer: Measure = .{ .size = shell_ui.textSize(), .scale = dialog_state.scale };
        const measure = measurer.get();
        const shown = Shown.init(self, dialog_state, area, measure);
        const line_h = lineHeight(dialog_state);
        var pos = shown.layout.positionAt(shown.text, x - area.x, y - area.y + dialog_state.message_scroll, line_h, measure);
        if (shown.composed) |view| {
            // The press lands on the text shown, and ends the composition.
            pos = view.valueOffset(pos);
            self.preedit.clearRetainingCapacity();
            self.preedit_editor = null;
            self.ime_reset_requested = true;
            self.edit_revision +%= 1;
        }
        dialog_state.message.move(pos, self.shift);
        dialog_state.goal_x = null;
        self.invalidate();
        return;
    }
    // A click outside does not throw the message away.
}

pub fn commitDialogScroll(self: *App, x: f64, y: f64, dy: f64) bool {
    const dialog_state = state(self) orelse return false;
    const geometry = commit_dialog.geometry(self.w, self.h, dialog_state.files.len, dialog_state.placement);
    if (geometry.list.contains(x, y) and dialog_state.files.len > geometry.rows) {
        if (dy > 0) dialog_state.list_scroll = @min(dialog_state.list_scroll + 1, dialog_state.files.len - geometry.rows) else dialog_state.list_scroll -|= 1;
        self.invalidate();
        return true;
    }
    if (geometry.field.contains(x, y)) {
        const area = fieldText(self, geometry);
        const content = @as(f64, @floatFromInt(dialog_state.layout.lines.items.len)) * lineHeight(dialog_state);
        dialog_state.message_scroll = std.math.clamp(dialog_state.message_scroll + dy * 20, 0, @max(0, content - area.h));
        self.invalidate();
        return true;
    }
    return false;
}

fn lineHeight(dialog_state: *const commit_dialog.State) f64 {
    const vertical = ui.text.verticalMetrics(.manrope, shell_ui.textSize(), dialog_state.scale) catch return 20;
    return @ceil((vertical.ascent + vertical.descent) * 1.3);
}

/// Keys while the commit dialog is open. Enter is a new line; Ctrl+Enter
/// commits; Escape cancels.
pub fn commitDialogKey(self: *App, sym: u32, utf8: []const u8) void {
    const dialog_state = state(self) orelse return;
    if (sym == c.XKB_KEY_Escape) {
        if (!dialog_state.busy) self.closeDialog();
        return;
    }
    if (dialog_state.busy) return;
    if ((sym == c.XKB_KEY_Return or sym == c.XKB_KEY_KP_Enter) and self.ctrl) return commit(self);
    const geometry = commit_dialog.geometry(self.w, self.h, dialog_state.files.len, dialog_state.placement);
    const area = fieldText(self, geometry);
    var measurer: Measure = .{ .size = shell_ui.textSize(), .scale = dialog_state.scale };
    const measure = measurer.get();
    relayout(self, dialog_state, area, measure);
    const text = dialog_state.message.text.items;
    dialog_state.message.normalize();
    switch (sym) {
        c.XKB_KEY_Return, c.XKB_KEY_KP_Enter => {
            dialog_state.message.insert(self.allocator, "\n") catch {};
            dialog_state.goal_x = null;
        },
        c.XKB_KEY_Up, c.XKB_KEY_Down => {
            const moved = dialog_state.layout.vertical(text, dialog_state.message.cursor, if (sym == c.XKB_KEY_Up) -1 else 1, dialog_state.goal_x, measure);
            dialog_state.message.move(moved.pos, self.shift);
            dialog_state.goal_x = moved.goal_x;
        },
        c.XKB_KEY_Home, c.XKB_KEY_End => {
            dialog_state.goal_x = null;
            if (self.ctrl) {
                dialog_state.message.move(if (sym == c.XKB_KEY_Home) 0 else text.len, self.shift);
            } else {
                const bounds = dialog_state.layout.lineBounds(text, dialog_state.message.cursor);
                dialog_state.message.move(if (sym == c.XKB_KEY_Home) bounds.start else bounds.end, self.shift);
            }
        },
        c.XKB_KEY_Tab => {},
        else => {
            dialog_state.goal_x = null;
            self.editKey(&dialog_state.message, sym, utf8);
        },
    }
    // Keep the caret in view.
    relayout(self, dialog_state, area, measure);
    const caret = dialog_state.layout.caret(dialog_state.message.text.items, dialog_state.message.cursor, measure);
    dialog_state.message_scroll = text_area.scrollToLine(dialog_state.message_scroll, caret.line, lineHeight(dialog_state), area.h, dialog_state.layout.lines.items.len);
    self.invalidate();
}

test {
    _ = commit_dialog;
}
