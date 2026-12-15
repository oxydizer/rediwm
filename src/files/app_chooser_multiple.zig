//! Translate file-view and filename input into one owned multiple-Open
//! selection. Rebuilds only project it; they never import stale row flags.
const std = @import("std");
const App = @import("app.zig").App;
const Selection = @import("chooser_selection.zig").Selection;
const engine = @import("chooser_completion.zig");
const completion = @import("app_chooser_completion.zig");

pub fn enabled(app: *const App) bool {
    const options = app.chooser orelse return false;
    return options.mode == .open and options.multiple;
}

pub fn projectRows(app: *App) void {
    if (!enabled(app)) return;
    for (app.items.items) |*row| {
        if (row.is_dir) continue;
        row.selected = !row.is_broken and !row.missing and app.chooser_selection.contains(row.path);
    }
}

fn writeEditor(app: *App, chosen: *const Selection) !void {
    const text = try chosen.format(app.allocator, app.history.current, app.filename.limit);
    defer app.allocator.free(text);
    try app.filename.set(app.allocator, text);
    app.chooser_selection_revision = app.filename.text_revision;
    app.text_dragging = false;
    app.invalidateChooserSubmission();
    completion.dismiss(app);
}

pub fn showAfterNavigation(app: *App) void {
    if (!enabled(app)) return;
    writeEditor(app, &app.chooser_selection) catch {
        // The old editor uses the old directory. Do not leave that text
        // available to submit under a different directory.
        app.filename.set(app.allocator, "") catch unreachable;
        app.chooser_selection_editor_stale = true;
        app.chooser_selection_revision = app.filename.text_revision;
        completion.dismiss(app);
        return;
    };
    app.chooser_selection_editor_stale = false;
}

fn addVisible(app: *const App, selection: *Selection, bytes: *usize, path: []const u8) !void {
    if (selection.contains(path)) return;
    // Count at least the raw name and separator. The editor projection
    // enforces the exact size after quoting. This bounds Select All even
    // when an enormous listing happens to admit every row.
    bytes.* += @import("chooser_selection.zig").projection(path, app.history.current).len + @intFromBool(bytes.* != 0);
    if (bytes.* > app.filename.limit) return error.TextTooLong;
    try selection.add(app.allocator, path);
}

fn applyRows(app: *App) !void {
    var next: Selection = .{};
    defer next.deinit(app.allocator);
    var bytes: usize = 0;
    var remaining: std.StringHashMapUnmanaged(void) = .empty;
    defer remaining.deinit(app.allocator);
    for (app.chooser_selection.paths.items) |path| try remaining.put(app.allocator, path, {});
    // Index the queued set, not the whole directory. A simple click must
    // not allocate one hash slot for every file in a large listing.
    for (app.items.items) |row| {
        if (!row.is_dir and !row.is_broken and !row.missing and !row.selected) _ = remaining.remove(row.path);
    }
    for (app.chooser_selection.paths.items) |path| {
        if (remaining.contains(path)) try addVisible(app, &next, &bytes, path);
    }
    for (app.items.items) |row| {
        if (!row.is_dir and !row.is_broken and !row.missing and row.selected) try addVisible(app, &next, &bytes, row.path);
    }
    try writeEditor(app, &next);
    std.mem.swap(Selection, &next, &app.chooser_selection);
    app.chooser_selection_editor_stale = false;
}

pub fn rowsChanged(app: *App) bool {
    if (!enabled(app)) return true;
    applyRows(app) catch {
        projectRows(app);
        app.setStatusNotice(@import("i18n").tr("Choose an accessible file or folder and a valid filename."), true);
        return false;
    };
    return true;
}

fn resolveToken(app: *const App, text: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(text)) return app.allocator.dupe(u8, text);
    if (!app.isRecent()) return std.fs.path.join(app.allocator, &.{ app.history.current, text });
    // Recent has no parent for a bare filename. Only an unambiguous row
    // can name a file there; projected selections use absolute paths.
    var result: ?[]const u8 = null;
    for (app.items.items) |row| {
        if (row.is_dir or row.is_broken or row.missing or !std.mem.eql(u8, row.name, text)) continue;
        if (result) |path| if (!std.mem.eql(u8, path, row.path)) return error.AmbiguousName;
        result = row.path;
    }
    return app.allocator.dupe(u8, result orelse return error.NoSelection);
}

pub fn readEditor(app: *const App, text: []const u8, strict: bool, completed: ?engine.Span) !Selection {
    var next: Selection = .{};
    errdefer next.deinit(app.allocator);
    var offset: usize = 0;
    while (try engine.nextToken(text, &offset, !strict)) |token| {
        if (token.incomplete) continue;
        const decoded = try engine.decodeToken(app.allocator, text, token);
        defer app.allocator.free(decoded);
        if (decoded.len == 0) {
            if (strict) return error.EmptyToken;
            continue;
        }
        if (std.mem.endsWith(u8, decoded, "/") and !strict) continue;
        const path = resolveToken(app, decoded) catch |err| switch (err) {
            error.NoSelection, error.AmbiguousName => if (strict) return err else continue,
            else => return err,
        };
        defer app.allocator.free(path);
        const accepted = if (completed) |span| std.meta.eql(span, token.span) else false;
        const ended = token.span.end < text.len or token.quoted;
        // A suffix still being typed is not a committed selection. Keep
        // it if it already represents a selected file or was accepted by
        // the popup; submission separately checks every token.
        if (strict or accepted or ended or app.chooser_selection.contains(path)) {
            try next.add(app.allocator, path);
        }
    }
    return next;
}

pub fn prepareSubmission(app: *App) !void {
    if (app.chooser_selection_editor_stale and app.filename.text.items.len == 0) return error.InvalidName;
    var next = try readEditor(app, app.filename.text.items, true, null);
    defer next.deinit(app.allocator);
    std.mem.swap(Selection, &next, &app.chooser_selection);
    app.chooser_selection_revision = app.filename.text_revision;
    app.chooser_selection_editor_stale = false;
    projectRows(app);
}

pub fn editorChanged(app: *App) void {
    if (!enabled(app) or app.chooser_selection_revision == app.filename.text_revision) return;
    app.chooser_selection_revision = app.filename.text_revision;
    app.invalidateChooserSubmission();
    var next = readEditor(app, app.filename.text.items, false, null) catch {
        // Hold the last complete selection on malformed text or allocation
        // failure. Never submit that old selection in place of failed text.
        app.chooser_selection_editor_stale = true;
        return;
    };
    defer next.deinit(app.allocator);
    std.mem.swap(Selection, &next, &app.chooser_selection);
    app.chooser_selection_editor_stale = false;
    projectRows(app);
    app.invalidate();
}

pub fn acceptToken(app: *App, path: []const u8, is_dir: bool) !void {
    const old = app.filename.text.items;
    const start = (try engine.activeToken(old, app.filename.cursor, .multiple)).span.start;
    const edit = try engine.replaceActive(app.allocator, old, app.filename.cursor, .multiple, path, app.filename.limit);
    defer app.allocator.free(edit.text);
    var next = try readEditor(app, edit.text, false, if (is_dir) null else .{ .start = start, .end = edit.caret });
    defer next.deinit(app.allocator);

    // Add a separator after a completed file at the end so the next name
    // starts in a new token. Do not replace or rewrite any other token.
    const add_space = !is_dir and edit.caret == edit.text.len and edit.text.len < app.filename.limit;
    const rendered = if (add_space) try std.fmt.allocPrint(app.allocator, "{s} ", .{edit.text}) else edit.text;
    defer if (add_space) app.allocator.free(rendered);
    try app.filename.set(app.allocator, rendered);
    app.filename.move(edit.caret + @intFromBool(add_space), false);
    app.chooser_selection_revision = app.filename.text_revision;
    app.chooser_selection_editor_stale = false;
    std.mem.swap(Selection, &next, &app.chooser_selection);
    app.edit_revision +%= 1;
    app.invalidateChooserSubmission();
    app.text_dragging = false;
    projectRows(app);
    app.invalidate();
}
