//! The window's side of Git operations: sending them to the I/O service
//! (`git_ops.zig` runs them on a worker), finishing them when the reply
//! arrives, Git View's context menu, the branch-switch confirmation and the
//! "Commit changes" dialog (`git_commit_dialog.zig` for its model and
//! geometry). The window never waits for Git.

const std = @import("std");
const i18n = @import("i18n");
const tr = i18n.tr;
const App = @import("app.zig").App;
const c = @import("c.zig").api;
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
            .switch_branch => |p| allocator.free(p.name),
            .old_version => |p| allocator.free(p.path),
            else => {},
        }
    }
};

fn send(self: *App, op: @FieldType(io_requests.Git, "op"), pending: Pending) bool {
    return app_requests.send(self, .{ .git = .{ .environ = self.environ, .op = op } }, .{ .git = pending });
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
        .switch_branch => |p| {
            if (outcome.needs_confirmation > 0) return askToSwitch(self, p.name, outcome.needs_confirmation);
            if (!outcome.ok) return self.setStatusNotice(outcome.message(), true);
            var buf: [200]u8 = undefined;
            self.setStatusNotice(i18n.fmt(&buf, tr("Switched to {branch}"), .{ .branch = p.name }) catch tr("Switched branches"), false);
            self.refresh();
        },
        .commit => finishCommit(self, outcome),
        .old_version => |p| {
            if (!outcome.ok) return self.setStatusNotice(outcome.message(), true);
            openCompare(self, p.path, outcome);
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
    if (count == 1 and view_changes_ready) {
        if (deeper) return &.{ .commit_selected, .view_changes, .open_containing_folder, .open, .properties };
        return &.{ .commit_selected, .view_changes, .open, .properties };
    }
    if (count == 1 and deeper) return &.{ .commit_selected, .open_containing_folder, .open, .properties };
    return &.{ .commit_selected, .open, .properties };
}

/// "View changes" shows once the editor can draw a compare (V2 of the plan).
pub const view_changes_ready = false;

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
        const z = self.allocator.dupeSentinel(u8, file, 0) catch return;
        defer self.allocator.free(z);
        _ = c.unlink(z);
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
        for (files.items) |f| a.free(f.path);
        files.deinit(a);
        for (paths.items) |p| a.free(p);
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
        for (owned_files) |f| a.free(f.path);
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
    if (self.dialog) |*dlg| if (dlg.git_commit) |*s| return s;
    return null;
}

/// Commit: sends the commit; the dialog waits for the reply.
pub fn commit(self: *App) void {
    const s = state(self) orelse return;
    if (!s.canCommit()) return;
    const paths: []const []const u8 = @ptrCast(s.paths);
    s.error_len = 0;
    s.busy = true;
    if (!send(self, .{ .commit = .{ .root = s.root, .branch = s.branch, .paths = paths, .message = s.message.text.items } }, .commit)) {
        // Sending can finish inline (tests) and close the dialog.
        if (state(self)) |still| {
            still.busy = false;
            still.setError(tr("Busy, try again"));
        }
    }
    self.invalidate();
}

fn finishCommit(self: *App, outcome: git_ops.Outcome) void {
    if (state(self)) |s| {
        s.busy = false;
        if (!outcome.ok) {
            // The dialog stays, with the message the user wrote.
            s.setError(outcome.message());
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

fn fieldText(self: *App, g: commit_dialog.Geometry) header.Rect {
    _ = self;
    const area = ui_field.arrange(.{ .x = @floatCast(g.field.x), .y = @floatCast(g.field.y), .w = @floatCast(g.field.w), .h = @floatCast(g.field.h) }, .{}, ui_theme.shellPalette()).text;
    // The single-line arrangement centres one line; a multi-line field starts
    // at the top with the same inset.
    const inset = @max(6, area.x - @as(f32, @floatCast(g.field.x)));
    return .{ .x = area.x, .y = g.field.y + inset, .w = area.w, .h = g.field.h - 2 * inset };
}

fn relayout(self: *App, s: *commit_dialog.State, area: header.Rect, measure: text_area.Measure) void {
    s.layout.update(self.allocator, s.message.text.items, s.message.text_revision, area.w, measure) catch {};
}

pub fn renderCommitDialog(self: *App, cr: *c.cairo_t) void {
    const s = state(self) orelse return;
    const g = commit_dialog.geometry(self.w, self.h, s.files.len, s.placement);
    const t = ui_theme.shellPalette();
    s.scale = shell_ui.scaleOf(cr);
    const size: f64 = shell_ui.textSize();

    shell_ui.setSource(cr, ui_dialog.backdropColor());
    c.cairo_rectangle(cr, 0, 0, @floatFromInt(self.w), @floatFromInt(self.h));
    c.cairo_fill(cr);
    // A window like Properties: title bar with the app's chrome and Close.
    if (shell_ui.Layer.begin(cr, .{ .x = @floatCast(g.panel.x), .y = @floatCast(g.panel.y), .w = @floatCast(g.panel.w), .h = @floatCast(g.panel.h) })) |begun| {
        var layer = begun;
        const r = &layer.renderer;
        var palette = ui_theme.shellPalette();
        palette.fg = ui_theme.global.window_fg;
        palette.font_size = shell_ui.textSize();
        palette.button_font_size = shell_ui.textSize();
        r.palette = palette;
        ui_dialog.paintWindowFrame(r, layer.local(), ui_theme.global.app_toolbar);
        ui_dialog.paintWindowTitle(r, layer.local(), tr("Commit changes"), .git_branch, null);
        const close_hovered = !s.busy and g.close.contains(self.mouse_x, self.mouse_y);
        ui.widgets.button.paint(r, ui_dialog.closeBox(@floatCast(g.panel.w)), .{ .icon = .close, .variant = .chrome, .label = tr("Close") }, .{ .pointer = if (s.busy) .disabled else if (close_hovered) .hover else .idle });
        layer.finish();
    }
    const x = g.list.x;
    const right = g.list.x + g.list.w;
    // The branch, accented like the prototype.
    if (shell_ui.Layer.begin(cr, .{ .x = @floatCast(x), .y = @floatCast(g.branch_y - 13), .w = 16, .h = 16 })) |begun| {
        var layer = begun;
        layer.renderer.drawIcon(0, 0, 16, 16, .{ .id = .git_branch, .color = t.accent });
        layer.finish();
    }
    app_draw.setSource(cr, t.fg);
    app_draw.drawEllipsis(cr, s.branch, x + 24, g.branch_y, g.list.w - 24, size, false);
    rule(cr, x, right, g.first_rule_y, t.fg);

    var buf: [120]u8 = undefined;
    app_draw.setSource(cr, t.fg);
    const count = if (s.files.len == 1) tr("1 selected file") else i18n.fmt(&buf, tr("{count} selected files"), .{ .count = s.files.len }) catch "";
    app_draw.drawText(cr, count, x, g.count_y, size, true);

    // Files, scrolled when they don't fit.
    s.list_scroll = @min(s.list_scroll, s.files.len -| g.rows);
    for (s.files[s.list_scroll..][0..@min(g.rows, s.files.len - s.list_scroll)], 0..) |file, i| {
        const baseline = g.list.y + @as(f64, @floatFromInt(i)) * commit_dialog.row_height + 18;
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
        app_draw.setSource(cr, t.fg);
        const mark = file.status.label();
        app_draw.drawText(cr, mark, x, baseline, size, true);
        app_draw.drawEllipsis(cr, file.path, x + 22, baseline, @max(0, g.list.w - 22 - counts_w), size, false);
    }
    if (s.files.len > g.rows) {
        const more = i18n.fmt(&buf, tr("Scroll for {count} more"), .{ .count = s.files.len - g.rows - s.list_scroll }) catch "";
        if (s.list_scroll + g.rows < s.files.len) {
            app_draw.setSource(cr, app_draw.withAlpha(t.fg, 0.6));
            const w = app_draw.measureText(cr, more, shell_ui.statusSize(), false);
            app_draw.drawText(cr, more, right - w, g.count_y, shell_ui.statusSize(), false);
        }
    }
    rule(cr, x, right, g.second_rule_y, t.fg);

    app_draw.setSource(cr, t.fg);
    app_draw.drawText(cr, tr("Commit message"), x, g.label_y, size, false);
    if (shell_ui.Layer.begin(cr, .{ .x = @floatCast(g.field.x), .y = @floatCast(g.field.y), .w = @floatCast(g.field.w), .h = @floatCast(g.field.h) })) |begun| {
        var layer = begun;
        _ = ui_field.paintFrame(&layer.renderer, layer.local(), .{}, .{ .focused = !s.busy });
        layer.finish();
    }
    const area = fieldText(self, g);
    var measurer: Measure = .{ .size = size, .scale = s.scale };
    relayout(self, s, area, measurer.get());
    const preedit: []const u8 = if (self.preedit_editor == &s.message) self.preedit.items else "";
    s.message.normalize();
    text_area_paint.paint(cr, .{ .x = area.x, .y = area.y, .w = area.w, .h = area.h }, s.message.text.items, &s.layout, .{
        .size = size,
        .focused = !s.busy,
        .selection = s.message.selection(),
        .cursor = s.message.cursor,
        .preedit = preedit,
        .placeholder = tr("Describe your changes…"),
        .scroll = s.message_scroll,
        .fg = t.fg,
        .selection_color = t.selectionColor(),
        .caret_color = t.caretColor(),
        .caret_width = t.caret_width,
        .accent = t.accent,
    });

    // The rules the commit follows, or what went wrong.
    if (s.errorText()) |message| {
        app_draw.setSource(cr, ui_theme.global.danger);
        app_draw.drawEllipsis(cr, message, x, g.note_y, g.cancel.x - x - 12, shell_ui.statusSize(), false);
    } else {
        app_draw.setSource(cr, app_draw.withAlpha(t.fg, 0.6));
        const note = if (s.busy) tr("Committing…") else tr("Files are committed as they are on disk. Hooks are not run.");
        app_draw.drawEllipsis(cr, note, x, g.note_y, g.cancel.x - x - 12, shell_ui.statusSize(), false);
    }
    self.renderButton(cr, g.cancel.x, g.cancel.y, g.cancel.w, g.cancel.h, tr("Cancel"), !s.busy, 2);
    self.renderButton(cr, g.commit.x, g.commit.y, g.commit.w, g.commit.h, tr("Commit"), s.canCommit(), 1);
}

/// The message caret in window coordinates, for the input method.
pub fn caretRect(self: *App) ?header.Rect {
    const s = state(self) orelse return null;
    const g = commit_dialog.geometry(self.w, self.h, s.files.len, s.placement);
    const area = fieldText(self, g);
    var measurer: Measure = .{ .size = shell_ui.textSize(), .scale = s.scale };
    const measure = measurer.get();
    relayout(self, s, area, measure);
    const caret = s.layout.caret(s.message.text.items, s.message.cursor, measure);
    const line_h = lineHeight(s);
    return .{ .x = area.x + caret.x, .y = area.y + @as(f64, @floatFromInt(caret.line)) * line_h - s.message_scroll, .w = 2, .h = line_h };
}

fn rule(cr: *c.cairo_t, x0: f64, x1: f64, y: f64, fg: [4]f32) void {
    app_draw.setSource(cr, app_draw.withAlpha(fg, 0.12));
    c.cairo_rectangle(cr, x0, y, x1 - x0, 1);
    c.cairo_fill(cr);
}

/// The commit dialog's buttons for hover: 1 Commit, 2 Cancel, 3 Close.
pub fn commitButtonAt(self: *App, x: f64, y: f64) ?struct { id: usize, rect: header.Rect } {
    const s = state(self) orelse return null;
    const g = commit_dialog.geometry(self.w, self.h, s.files.len, s.placement);
    if (g.commit.contains(x, y) and s.canCommit()) return .{ .id = 1, .rect = g.commit };
    if (g.cancel.contains(x, y) and !s.busy) return .{ .id = 2, .rect = g.cancel };
    if (g.close.contains(x, y) and !s.busy) return .{ .id = 3, .rect = g.close };
    return null;
}

pub fn commitDialogClick(self: *App, x: f64, y: f64) void {
    const s = state(self) orelse return;
    if (s.busy) return;
    const g = commit_dialog.geometry(self.w, self.h, s.files.len, s.placement);
    if (g.commit.contains(x, y)) return commit(self);
    if (g.cancel.contains(x, y) or g.close.contains(x, y)) return self.closeDialog();
    if (g.field.contains(x, y)) {
        const area = fieldText(self, g);
        var measurer: Measure = .{ .size = shell_ui.textSize(), .scale = s.scale };
        const measure = measurer.get();
        relayout(self, s, area, measure);
        const line_h = lineHeight(s);
        const pos = s.layout.positionAt(s.message.text.items, x - area.x, y - area.y + s.message_scroll, line_h, measure);
        s.message.move(pos, self.shift);
        s.goal_x = null;
        self.invalidate();
        return;
    }
    // A click outside does not throw the message away.
}

pub fn commitDialogScroll(self: *App, x: f64, y: f64, dy: f64) bool {
    const s = state(self) orelse return false;
    const g = commit_dialog.geometry(self.w, self.h, s.files.len, s.placement);
    if (g.list.contains(x, y) and s.files.len > g.rows) {
        if (dy > 0) s.list_scroll = @min(s.list_scroll + 1, s.files.len - g.rows) else s.list_scroll -|= 1;
        self.invalidate();
        return true;
    }
    if (g.field.contains(x, y)) {
        const area = fieldText(self, g);
        const content = @as(f64, @floatFromInt(s.layout.lines.items.len)) * lineHeight(s);
        s.message_scroll = std.math.clamp(s.message_scroll + dy * 20, 0, @max(0, content - area.h));
        self.invalidate();
        return true;
    }
    return false;
}

fn lineHeight(s: *const commit_dialog.State) f64 {
    const m = ui.text.verticalMetrics(.manrope, shell_ui.textSize(), s.scale) catch return 20;
    return @ceil((m.ascent + m.descent) * 1.3);
}

/// Keys while the commit dialog is open. Enter is a new line; Ctrl+Enter
/// commits; Escape cancels.
pub fn commitDialogKey(self: *App, sym: u32, utf8: []const u8) void {
    const s = state(self) orelse return;
    if (sym == c.XKB_KEY_Escape) {
        if (!s.busy) self.closeDialog();
        return;
    }
    if (s.busy) return;
    if ((sym == c.XKB_KEY_Return or sym == c.XKB_KEY_KP_Enter) and self.ctrl) return commit(self);
    const g = commit_dialog.geometry(self.w, self.h, s.files.len, s.placement);
    const area = fieldText(self, g);
    var measurer: Measure = .{ .size = shell_ui.textSize(), .scale = s.scale };
    const measure = measurer.get();
    relayout(self, s, area, measure);
    const text = s.message.text.items;
    s.message.normalize();
    switch (sym) {
        c.XKB_KEY_Return, c.XKB_KEY_KP_Enter => {
            s.message.insert(self.allocator, "\n") catch {};
            s.goal_x = null;
        },
        c.XKB_KEY_Up, c.XKB_KEY_Down => {
            const moved = s.layout.vertical(text, s.message.cursor, if (sym == c.XKB_KEY_Up) -1 else 1, s.goal_x, measure);
            s.message.move(moved.pos, self.shift);
            s.goal_x = moved.goal_x;
        },
        c.XKB_KEY_Home, c.XKB_KEY_End => {
            s.goal_x = null;
            if (self.ctrl) {
                s.message.move(if (sym == c.XKB_KEY_Home) 0 else text.len, self.shift);
            } else {
                const bounds = s.layout.lineBounds(text, s.message.cursor);
                s.message.move(if (sym == c.XKB_KEY_Home) bounds.start else bounds.end, self.shift);
            }
        },
        c.XKB_KEY_Tab => {},
        else => {
            s.goal_x = null;
            self.editKey(&s.message, sym, utf8);
        },
    }
    // Keep the caret in view.
    relayout(self, s, area, measure);
    const caret = s.layout.caret(s.message.text.items, s.message.cursor, measure);
    s.message_scroll = text_area.scrollToLine(s.message_scroll, caret.line, lineHeight(s), area.h, s.layout.lines.items.len);
    self.invalidate();
}

test {
    _ = commit_dialog;
}
