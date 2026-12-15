//! The chooser's in-window completion overlay and current snapshot ranking.
const std = @import("std");
const c = @import("c_gfx");
const ui = @import("ui");
const cairo = ui.cairo;
const clock = @import("platform").clock;
const tr = @import("i18n").tr;
const App = @import("app.zig").App;
const Rect = @import("header.zig").Rect;
const Snapshot = @import("worker.zig").Snapshot;
const engine = @import("chooser_completion.zig");
const confirmation = @import("app_chooser.zig");

const padding = 6;
const gap = 4;
const hint_height = 24;
const ranking_budget_ns = 2 * std.time.ns_per_ms;
const ranking_batch = 32;

pub const State = struct {
    /// Every candidate borrows from App.snapshot. Drop these before replacing it.
    results: engine.Results = .{},
    revision: usize = 0,
    filter_index: usize = 0,
    next_item: usize = 0,
    complete: bool = false,
    ranking: bool = false,
    requested: bool = false,
    window_focused: bool = false,
    prefer_last: bool = false,
    highlight: usize = 0,
    first_row: usize = 0,
    wheel_remainder: f64 = 0,
    captured_buttons: u8 = 0,
};

pub const Layout = struct {
    box: Rect,
    row_height: f64,
    first: usize,
    count: usize,
    max_first: usize,

    pub fn row(self: Layout, index: usize) Rect {
        return .{
            .x = self.box.x + padding,
            .y = self.box.y + padding + @as(f64, @floatFromInt(index)) * self.row_height,
            .w = self.box.w - 2 * padding,
            .h = self.row_height,
        };
    }

    fn rowAt(self: Layout, x: f64, y: f64) ?usize {
        for (0..self.count) |index| if (self.row(index).contains(x, y)) return self.first + index;
        return null;
    }
};

/// One logical-coordinate layout serves paint, pointer hit tests and scrolling.
pub fn arrange(field: Rect, width: f64, top: f64, row_height: f64, total: usize, first: usize) ?Layout {
    const bottom = field.y - gap;
    const available = bottom - top - 2 * padding - hint_height;
    const popup_width = @min(@max(field.w, 210), width - 2 * gap);
    if (row_height <= 0 or available < row_height or popup_width <= 2 * padding or total == 0) return null;
    const count: usize = @intFromFloat(@min(@as(f64, @floatFromInt(total)), @floor(available / row_height)));
    const height = @as(f64, @floatFromInt(count)) * row_height + 2 * padding + hint_height;
    return .{
        .box = .{ .x = std.math.clamp(field.x, gap, width - popup_width - gap), .y = bottom - height, .w = popup_width, .h = height },
        .row_height = row_height,
        .first = @min(first, total - count),
        .count = count,
        .max_first = total - count,
    };
}

fn eligible(app: *const App) bool {
    const options = app.chooser orelse return false;
    return (options.mode == .save or (options.mode == .open and !options.multiple)) and
        app.chooser_completion.window_focused and app.focus == .filename and
        !app.chooser_done and !app.closed and app.dialog == null and app.menu == null and
        app.preedit_editor != &app.filename and !confirmation.hasReplace(app) and
        !confirmation.waitingForSubmission(app) and
        app.history.archive_len == 0 and app.transfer_browse_root == null and !app.isRecent() and
        std.mem.indexOfScalar(u8, app.filename.text.items, '/') == null;
}

fn currentSnapshot(app: *const App) ?*const Snapshot {
    const snapshot = app.snapshot orelse return null;
    if (snapshot.request_id < app.active_request_id or snapshot.err_msg != null or
        !std.mem.eql(u8, snapshot.dir, app.history.current)) return null;
    return snapshot;
}

pub fn invalidateSnapshot(app: *App) void {
    const state = &app.chooser_completion;
    if (state.complete and state.results.len != 0) app.invalidate();
    state.results = .{};
    state.next_item = 0;
    state.complete = false;
    state.ranking = false;
    state.first_row = 0;
    state.highlight = 0;
    state.wheel_remainder = 0;
}

pub fn dismiss(app: *App) void {
    const state = &app.chooser_completion;
    state.requested = false;
    state.prefer_last = false;
    state.revision = app.filename.text_revision;
    invalidateSnapshot(app);
}

pub fn setWindowFocus(app: *App, focused: bool) void {
    app.chooser_completion.window_focused = focused;
    if (!focused) dismiss(app);
}

pub fn repeatVertical(app: *const App) bool {
    return !app.shift and eligible(app);
}

fn observe(app: *App) bool {
    if (!eligible(app)) {
        dismiss(app);
        return false;
    }
    const state = &app.chooser_completion;
    if (state.revision != app.filename.text_revision) {
        dismiss(app);
        state.requested = app.filename.text.items.len != 0;
    }
    const filter_index = app.chooser.?.filter_index;
    if (state.filter_index != filter_index) {
        invalidateSnapshot(app);
        state.filter_index = filter_index;
    }
    return true;
}

/// Rank in short slices on the UI loop. The next edit abandons the entire
/// partial result before it can publish. Ordinary small listings finish in one pass.
pub fn sync(app: *App) void {
    if (!observe(app)) return;
    const state = &app.chooser_completion;
    if (!state.requested) return;
    const snapshot = currentSnapshot(app) orelse {
        invalidateSnapshot(app);
        return;
    };
    if (state.complete) {
        reveal(app);
        return;
    }
    state.ranking = true;
    const options = app.chooser.?;
    const filter = if (options.filters.len != 0) options.filters[options.filter_index] else null;
    const query = app.filename.text.items;
    const folding: ui.fold.Options = .{ .turkish = @import("i18n").isTurkish() };
    const started = clock.monotonicNs();
    while (state.next_item < snapshot.items.len) {
        const item = snapshot.items[state.next_item];
        state.next_item += 1;
        if (!item.is_broken and !item.missing and
            (item.is_dir or filter == null or @import("chooser.zig").matches(filter.?, item.name, .cached)))
            state.results.consider(.{ .name = item.name, .key = item.name_key orelse item.name, .path = item.path, .is_dir = item.is_dir }, query, folding, app.filename.limit);
        if (state.next_item % ranking_batch == 0 and clock.monotonicNs() -| started >= ranking_budget_ns) return;
    }
    state.ranking = false;
    state.complete = true;
    if (state.results.len == 0) {
        state.requested = false;
        return;
    }
    if (state.prefer_last and state.results.len != 0) state.highlight = state.results.len - 1;
    reveal(app);
    app.cancelWheel();
    app.filename_tip_rect = null;
    app.invalidate();
}

pub fn layout(app: *App) ?Layout {
    const state = &app.chooser_completion;
    if (!state.complete or state.results.len == 0 or state.revision != app.filename.text_revision or
        !eligible(app) or state.filter_index != app.chooser.?.filter_index or currentSnapshot(app) == null) return null;
    return arrange(app.chooserRect(0), @floatFromInt(app.w), @floatFromInt(app.contentTop()), @max(ui.context_menu.row_height, @ceil(cairo.textSize()) + 12), state.results.len, state.first_row);
}

fn reveal(app: *App) void {
    const geometry = layout(app) orelse return;
    const state = &app.chooser_completion;
    state.first_row = std.math.clamp(geometry.first, state.highlight + 1 -| geometry.count, @min(state.highlight, geometry.max_first));
}

pub fn covers(app: *App, x: f64, y: f64) bool {
    const geometry = layout(app) orelse return false;
    return geometry.box.contains(x, y);
}

pub fn motion(app: *App, old_x: f64, old_y: f64) void {
    const geometry = layout(app) orelse return;
    if (geometry.rowAt(old_x, old_y) != geometry.rowAt(app.mouse_x, app.mouse_y)) app.addDamage(geometry.box);
}

pub const Ghost = struct { suffix: []const u8 = "", slash: bool = false };

pub fn ghost(app: *App) Ghost {
    _ = layout(app) orelse return .{};
    const edit = &app.filename;
    const text = edit.text.items;
    if (text.len == 0 or edit.cursor != text.len or edit.selection()[0] != edit.selection()[1]) return .{};
    const active = app.chooser_completion.results.items[app.chooser_completion.highlight].candidate;
    if (active.is_dir and std.mem.eql(u8, active.name, text)) return .{ .slash = true };
    return .{
        .suffix = engine.ghostSuffix(text, active.name, edit.cursor, edit.anchor, edit.limit) orelse return .{},
        .slash = active.is_dir,
    };
}

fn accept(app: *App, index: usize, submit: bool) void {
    const candidate = app.chooser_completion.results.items[index].candidate;
    const name = if (candidate.is_dir and !submit)
        std.fmt.allocPrint(app.allocator, "{s}/", .{candidate.name}) catch return
    else
        null;
    defer if (name) |owned| app.allocator.free(owned);
    app.filename.set(app.allocator, name orelse candidate.name) catch return;
    app.filename.interruptClicks();
    app.text_dragging = false;
    app.edit_revision +%= 1;
    app.invalidateChooserSubmission();
    dismiss(app);
    app.invalidate();
    if (submit) app.acceptChooser(if (candidate.is_dir) .navigate else .accept);
}

pub fn key(app: *App, sym: u32) bool {
    if (!observe(app)) return false;
    const state = &app.chooser_completion;
    if (sym == c.XKB_KEY_Escape and (layout(app) != null or (state.requested and !state.complete))) {
        dismiss(app);
        return true;
    }
    if (sym == c.XKB_KEY_ISO_Left_Tab or (sym == c.XKB_KEY_Tab and app.shift)) {
        dismiss(app);
        return false;
    }
    if (app.ctrl or app.alt or app.shift) return false;
    if (sym == c.XKB_KEY_Up or sym == c.XKB_KEY_Down) {
        if (layout(app) != null) {
            const len = state.results.len;
            state.highlight = (state.highlight + (if (sym == c.XKB_KEY_Up) len - 1 else 1)) % len;
            reveal(app);
            app.invalidate();
            return true;
        }
        state.requested = true;
        state.prefer_last = sym == c.XKB_KEY_Up;
        sync(app);
        return layout(app) != null or state.ranking or currentSnapshot(app) == null;
    }
    _ = layout(app) orelse return false;
    switch (sym) {
        c.XKB_KEY_Tab => accept(app, state.highlight, false),
        c.XKB_KEY_Right => {
            const preview = ghost(app);
            if (preview.suffix.len == 0 and !preview.slash) return false;
            accept(app, state.highlight, false);
        },
        c.XKB_KEY_Return, c.XKB_KEY_KP_Enter => accept(app, state.highlight, true),
        else => return false,
    }
    return true;
}

pub fn button(app: *App, code: u32, pressed: bool) bool {
    const state = &app.chooser_completion;
    const mask: u8 = if (code >= 0x110 and code <= 0x117) @as(u8, 1) << @intCast(code - 0x110) else 0;
    if (!pressed) {
        if (state.captured_buttons & mask == 0) return false;
        state.captured_buttons &= ~mask;
        return true;
    }
    if (layout(app)) |geometry| {
        if (geometry.box.contains(app.mouse_x, app.mouse_y)) {
            state.captured_buttons |= mask;
            if (code == 0x110) if (geometry.rowAt(app.mouse_x, app.mouse_y)) |index| accept(app, index, false);
            return true;
        }
    }
    dismiss(app);
    return false;
}

pub fn scroll(app: *App, pixels: f64) bool {
    const geometry = layout(app) orelse return false;
    if (!geometry.box.contains(app.mouse_x, app.mouse_y)) return false;
    app.cancelWheel();
    const state = &app.chooser_completion;
    const offset = std.math.clamp(state.wheel_remainder + pixels, -geometry.box.h, geometry.box.h);
    const rows: i32 = @intFromFloat(offset / geometry.row_height);
    state.wheel_remainder = offset - @as(f64, @floatFromInt(rows)) * geometry.row_height;
    const first: i32 = @intCast(geometry.first);
    state.first_row = @intCast(std.math.clamp(first + rows, 0, @as(i32, @intCast(geometry.max_first))));
    if (geometry.first != state.first_row) {
        state.highlight = std.math.clamp(state.highlight, state.first_row, state.first_row + geometry.count - 1);
        app.invalidate();
    }
    return true;
}

pub fn render(app: *App, cr: *c.cairo_t) void {
    const geometry = layout(app) orelse return;
    const box = geometry.box;
    const state = &app.chooser_completion;
    const menu = ui.context_menu;
    const palette = ui.theme.shellPalette();
    menu.frame(cr, .{ .x = box.x, .y = box.y, .w = box.w, .h = box.h }, true);
    const size = cairo.textSize();
    const metrics = cairo.fontMetrics(cr, size);
    const hovered = geometry.rowAt(app.mouse_x, app.mouse_y);
    const folding: ui.fold.Options = .{ .turkish = @import("i18n").isTurkish() };
    for (0..geometry.count) |row_index| {
        const index = geometry.first + row_index;
        const entry = state.results.items[index];
        const row = geometry.row(row_index);
        const label = entry.candidate.name;
        const selected = state.highlight == index;
        ui.widgets.row.drawItem(cr, .{ .x = row.x, .y = row.y, .w = row.w, .h = row.h }, selected, if (selected or hovered == index) 1 else 0, if (selected) 1 else 0);
        const icon_size = 24;
        @import("app_items.zig").drawFallbackItemIcon(cr, row.x + 6, row.y + (row.h - icon_size) / 2, icon_size, if (entry.candidate.is_dir) .folder else .document);
        menu.row(cr, .{ .x = row.x, .y = row.y, .w = row.w, .h = row.h }, .{ .label = label }, true);
        var buffer: [std.fs.max_path_bytes]engine.Span = undefined;
        const spans = engine.highlights(label, app.filename.text.items, folding, entry.score, &buffer) catch continue;
        if (spans.len == 0 or row.w <= 48) continue;
        const x = row.x + 36;
        const y = row.y + (row.h + metrics.ascent - metrics.descent) / 2;
        const width = row.w - 40;
        c.cairo_save(cr);
        for (spans) |span| {
            const start = cairo.measureText(cr, label[0..span.start], size, false);
            const end = cairo.measureText(cr, label[0..span.end], size, false);
            c.cairo_rectangle(cr, x + start, row.y, @max(0, end - start), row.h);
        }
        c.cairo_clip(cr);
        cairo.setSource(cr, palette.accent);
        if (cairo.measureText(cr, label, size, false) <= width)
            cairo.drawText(cr, label, x, y, size, false)
        else
            cairo.drawEllipsis(cr, label, x, y, width - 8, size, false);
        c.cairo_restore(cr);
    }
    cairo.setSource(cr, palette.fg);
    cairo.drawEllipsis(cr, tr("Tab to complete"), box.x + 14, box.y + box.h - 9, box.w - 28, cairo.statusSize(), false);
}
