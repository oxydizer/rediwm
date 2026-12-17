//! Find/replace controls, field focus, navigation and undoable replacements.
const std = @import("std");
const i18n = @import("i18n");
const tr = i18n.tr;
const c = @import("c_gfx");
const ui = @import("ui").cairo;
const anim = @import("ui").anim;
const theme = @import("ui").theme;
const field = @import("ui").widgets.field;
const button = @import("ui").widgets.button;
const tooltip = @import("ui").widgets.tooltip;
const layout = @import("layout.zig");
const ui_text = @import("ui").text;
const Rect = @import("ui").context_menu.Rect;
const Editor = @import("../files/editor.zig").Editor;
const App = @import("app.zig").App;
const fill = @import("app.zig").fill;
const a = std.heap.c_allocator;

pub const Control = enum { drawer, query, previous, next, toggle, replacement, replace, replace_all };
const order = [_]Control{ .query, .replacement, .previous, .next, .replace, .replace_all, .toggle, .drawer };

pub fn openSearch(self: *App, replace: bool) void {
    @import("app_paste.zig").invalidate(self);
    self.cancelDrag();
    interruptSearchClicks(self);
    self.find_open = true;
    self.replace_open = replace;
    self.search_focus = .query;
    self.query.select_all = true;
    self.caret_snap = true;
    self.dirty = true;
}

pub fn toggleDrawer(self: *App) void {
    if (!self.find_open) return openSearch(self, self.replace_open);
    self.find_open = false;
    self.caret_snap = true;
    self.dirty = true;
}

pub fn stepDrawer(self: *App, now: i64) bool {
    // Opening directly into Replace (Ctrl+H or reopening the drawer) should
    // move both rows together rather than run a second slide inside it.
    const replace_changed = if (self.drawer_motion.fraction(false) <= 0) blk: {
        self.replace_motion.snap(self.replace_open);
        break :blk false;
    } else self.replace_motion.step(now, self.replace_open);
    const drawer_changed = self.drawer_motion.step(now, self.find_open);
    return replace_changed or drawer_changed;
}

pub fn searchEditor(self: *App) ?*Editor {
    if (!self.find_open) return null;
    return switch (self.search_focus) {
        .query => &self.query,
        .replacement => &self.replacement,
        else => null,
    };
}

fn traceControl(self: *const App) ?Control {
    if (!self.focused or !self.find_open or self.menu_open or self.close_tab != null) return null;
    return switch (self.search_focus) {
        .query => .query,
        .replacement => if (self.replace_open) .replacement else null,
        else => null,
    };
}

pub fn searchTraceActive(self: *const App) bool {
    return traceControl(self) != null and @import("app_kit").settings.textFieldFocusTrace() and
        anim.enabled() and !anim.reducedMotion();
}

pub fn stepSearchTrace(self: *App, now: i64) void {
    const phase: ?f32 = if (searchTraceActive(self)) anim.outlinePhase(now) else null;
    if (self.search_trace_phase != phase) {
        self.search_trace_phase = phase;
        self.search_trace_dirty = true;
    }
}

pub fn visible(self: *App, control: Control) bool {
    return switch (control) {
        .drawer => true,
        .replacement, .replace, .replace_all => self.find_open and self.replace_open,
        else => self.find_open,
    };
}

/// Resolve the editor's complete client geometry from shared widget metrics.
pub fn editorLayout(self: *App) layout.Layout {
    const scale: f32 = @floatFromInt(@max(self.scale, 1));
    var gutter_width: f64 = 0;
    if (self.line_numbers and self.tabs.items.len > 0) {
        const doc = self.document();
        if (self.line_count_revision != doc.revision) {
            self.line_count = doc.linesBefore(doc.text.items.len) + 1;
            self.line_count_revision = doc.revision;
        }
        var digits_buf: [32]u8 = undefined;
        const digits = std.fmt.bufPrint(&digits_buf, "{d}", .{self.line_count}) catch "9999";
        const reserved_digits = @max(4, digits.len);
        var sample: [32]u8 = @splat('9');
        const measured = ui_text.measureWidthF(
            sample[0..reserved_digits],
            .mono,
            ui.textSize(),
            scale,
        ) catch 0;
        gutter_width = @as(f64, @floatCast(measured)) + 8;
    }
    const reveal = self.drawer_motion.fraction(self.find_open);
    const replace_reveal = self.replace_motion.fraction(self.replace_open);
    const input: layout.Input = .{
        .width = @floatFromInt(self.w),
        .height = @floatFromInt(self.h),
        .editor_owned_tabs = !self.strip_in_titlebar,
        .search = if (!self.find_open and reveal <= 0) .closed else if (replace_reveal > 0) .replace else .find,
        .search_reveal = reveal,
        .replace_reveal = replace_reveal,
        .compare = self.tabs.items.len > 0 and self.current().compare != null,
    };
    const field_height = @as(f64, @floatCast(field.metrics(.md, theme.global).height));

    // All actions are icon-only, so their size is independent of translated labels.
    const icon = button.naturalSize(searchButton(.next), theme.shellPalette(), 0);
    const action: layout.Size = .{ .w = icon.w, .h = icon.h };
    return layout.Layout.resolve(input, .{
        .tab_strip_height = self.topInset(),
        .field = .{ .w = 0, .h = field_height },
        .previous = action,
        .next = action,
        .toggle = action,
        .replace = action,
        .replace_all = action,
        .gutter_width = gutter_width,
    });
}

pub fn searchBoxInLayout(resolved: layout.Layout, control: Control) Rect {
    const box = switch (control) {
        .drawer => resolved.search_handle,
        .query => resolved.query,
        .previous => resolved.previous,
        .next => resolved.next,
        .toggle => resolved.toggle,
        .replacement => resolved.replacement,
        .replace => resolved.replace,
        .replace_all => resolved.replace_all,
    };
    return .{ .x = box.x, .y = box.y, .w = box.w, .h = box.h };
}

pub fn searchBox(self: *App, control: Control) Rect {
    return searchBoxInLayout(self.editorLayout(), control);
}

pub fn searchHit(self: *App, x: f64, y: f64) ?Control {
    return searchHitInLayout(self, self.editorLayout(), x, y);
}

fn searchHitInLayout(self: *App, resolved: layout.Layout, x: f64, y: f64) ?Control {
    if (resolved.search_handle.contains(x, y)) return .drawer;
    if (!self.find_open or !resolved.search_panel.contains(x, y)) return null;
    // The pencil sits inside the field, so give it priority over text.
    if (resolved.toggle.contains(x, y)) return .toggle;
    for (order) |control| {
        if (control != .drawer and visible(self, control) and
            (!isReplaceControl(control) or resolved.replace_panel.contains(x, y)) and
            searchBoxInLayout(resolved, control).contains(x, y)) return control;
    }
    return null;
}

pub fn findNext(self: *App, backwards: bool) void {
    const needle = self.query.text.items;
    if (needle.len == 0) return;
    const doc = self.document();
    const sel = doc.selection();
    const found = if (backwards) std.mem.lastIndexOf(u8, doc.text.items[0..sel[0]], needle) orelse std.mem.lastIndexOf(u8, doc.text.items, needle) else std.mem.indexOfPos(u8, doc.text.items, sel[1], needle) orelse std.mem.indexOf(u8, doc.text.items, needle);
    if (found) |pos| {
        doc.anchor = pos;
        doc.cursor = pos + needle.len;
        self.notice_len = 0;
        self.reveal();
    } else self.message(tr("Text not found"));
}

fn replaceOne(self: *App) void {
    const needle = self.query.text.items;
    if (needle.len == 0) return;
    const doc = self.document();
    var sel = doc.selection();
    if (!std.mem.eql(u8, doc.text.items[sel[0]..sel[1]], needle)) {
        self.findNext(false);
        sel = doc.selection();
        if (!std.mem.eql(u8, doc.text.items[sel[0]..sel[1]], needle)) return;
    }
    doc.insert(self.replacement.text.items) catch |err| {
        self.failure(err);
        return;
    };
    self.reveal();
    self.findNext(false);
}

fn replaceAll(self: *App) void {
    if (self.query.text.items.len == 0) return;
    const count = self.document().replaceAll(self.query.text.items, self.replacement.text.items) catch |err| {
        self.failure(err);
        return;
    };
    if (count == 0) {
        self.message(tr("Text not found"));
        return;
    }
    self.reveal();
    var buf: [128]u8 = undefined;
    self.message(i18n.fmt(&buf, tr("Matches replaced: {count}"), .{ .count = count }) catch "");
}

pub fn interruptSearchClicks(self: *App) void {
    self.query.interruptClicks();
    self.replacement.interruptClicks();
    self.search_dragging = false;
}

pub fn pressSearch(self: *App, control: Control) void {
    if (control != .query and control != .replacement) {
        interruptSearchClicks(self);
        searchActivate(self, control);
        return;
    }
    if (self.search_focus != control) interruptSearchClicks(self);
    searchActivate(self, control);
    const edit = self.searchEditor() orelse return;
    const box = textBox(self.editorLayout(), control);
    const adapter = @import("../files/editor_field.zig");
    const area: @import("../files/header.zig").Rect = .{ .x = box.x, .y = box.y, .w = box.w, .h = box.h };
    const count = edit.clickCount(@import("ui").key_repeat.nowMs(), self.px, self.py, self.shift);
    self.search_dragging = adapter.press(edit, area, ui.textSize(), @floatFromInt(@max(self.scale, 1)), self.px, .standard, count, self.shift);
}

pub fn dragSearch(self: *App) void {
    const edit = self.searchEditor() orelse {
        self.search_dragging = false;
        return;
    };
    const box = textBox(self.editorLayout(), self.search_focus);
    edit.dragMotion(self.px, self.py);
    @import("../files/editor_field.zig").placeCaret(edit, .{ .x = box.x, .y = box.y, .w = box.w, .h = box.h }, ui.textSize(), @floatFromInt(@max(self.scale, 1)), self.px, true, true);
    self.caret_snap = true;
    self.dirty = true;
}

pub fn searchActivate(self: *App, control: Control) void {
    @import("app_paste.zig").invalidate(self);
    if ((control == .replace or control == .replace_all) and (self.query.text.items.len == 0 or self.document().locked)) return;
    switch (control) {
        .drawer => toggleDrawer(self),
        .query, .replacement => self.search_focus = control,
        .previous => self.findNext(true),
        .next => self.findNext(false),
        .toggle => {
            self.replace_open = !self.replace_open;
            self.search_focus = if (self.replace_open) .replacement else .query;
        },
        .replace => replaceOne(self),
        .replace_all => replaceAll(self),
    }
    self.caret_snap = true;
    self.dirty = true;
}

pub fn searchKey(self: *App, sym: u32, utf8: []const u8) void {
    if (self.ctrl and (sym == c.XKB_KEY_z or sym == c.XKB_KEY_Z or sym == c.XKB_KEY_y or sym == c.XKB_KEY_Y)) {
        self.document().undo(self.shift or sym == c.XKB_KEY_y or sym == c.XKB_KEY_Y) catch |err| self.failure(err);
        self.notice_len = 0;
        self.reveal();
    } else if (sym == c.XKB_KEY_Tab or sym == c.XKB_KEY_ISO_Left_Tab) {
        var index = std.mem.indexOfScalar(Control, &order, self.search_focus) orelse 0;
        const backwards = self.shift or sym == c.XKB_KEY_ISO_Left_Tab;
        while (true) {
            index = (index + if (backwards) order.len - 1 else @as(usize, 1)) % order.len;
            if (visible(self, order[index])) break;
        }
        self.search_focus = order[index];
        if (self.searchEditor()) |editor| editor.select_all = true;
        self.caret_snap = true;
    } else if (sym == c.XKB_KEY_F3) {
        self.findNext(self.shift);
    } else if (sym == c.XKB_KEY_Return or sym == c.XKB_KEY_KP_Enter) {
        self.searchActivate(switch (self.search_focus) {
            .query => if (self.shift) .previous else .next,
            .replacement => if (self.ctrl) .replace_all else .replace,
            else => self.search_focus,
        });
    } else if (self.searchEditor()) |editor| {
        if (self.ctrl and (sym == c.XKB_KEY_v or sym == c.XKB_KEY_V)) {
            @import("app_paste.zig").request(self);
        } else if (self.ctrl and (sym == c.XKB_KEY_c or sym == c.XKB_KEY_C or sym == c.XKB_KEY_x or sym == c.XKB_KEY_X)) {
            const sel = editor.selection();
            if (sel[0] == sel[1]) return;
            self.clipboard.clearRetainingCapacity();
            self.clipboard.appendSlice(a, editor.text.items[sel[0]..sel[1]]) catch return;
            self.clipboard_revision += 1;
            if (sym == c.XKB_KEY_x or sym == c.XKB_KEY_X) editor.insert(a, "") catch |err| self.failure(err);
        } else editor.key(a, sym, utf8, self.ctrl, self.shift, self.alt);
    } else if (sym == c.XKB_KEY_space) self.searchActivate(self.search_focus);
    self.dirty = true;
}

fn textBox(resolved: layout.Layout, control: Control) field.Rect {
    const box = searchBoxInLayout(resolved, control);
    var text = field.arrange(.{ .x = @floatCast(box.x), .y = @floatCast(box.y), .w = @floatCast(box.w), .h = @floatCast(box.h) }, .{}, theme.global).text;
    if (control == .query and resolved.toggle.w > 0) {
        const pencil_gap = 4;
        text.w = @max(0, @min(text.w, @as(f32, @floatCast(resolved.toggle.x)) - text.x - pencil_gap));
    }
    return text;
}

fn scrollField(cr: *c.cairo_t, editor: *Editor, width: f64) f64 {
    editor.normalize();
    const x = ui.measureText(cr, editor.text.items[0..editor.cursor], ui.textSize(), false);
    editor.scroll = @max(0, @max(x - width + 2, @min(editor.scroll, x)));
    return x - editor.scroll;
}

pub fn searchCaret(self: *App, cr: *c.cairo_t) @import("caret.zig").Rect {
    const editor = self.searchEditor() orelse return .{};
    const resolved = self.editorLayout();
    const box = textBox(resolved, self.search_focus);
    const metrics = ui.fontMetrics(cr, ui.textSize());
    const line_height = metrics.ascent + metrics.descent;
    const baseline = @as(f64, @floatCast(box.y)) +
        (@as(f64, @floatCast(box.h)) - line_height) / 2 +
        metrics.ascent;
    return .{
        .x = @floatCast(@as(f64, @floatCast(box.x)) + scrollField(cr, editor, box.w)),
        .y = @floatCast(baseline - metrics.ascent),
        .w = 1,
        .h = @floatCast(line_height),
    };
}

fn paintField(self: *App, cr: *c.cairo_t, resolved: layout.Layout, control: Control, editor: *Editor, placeholder: []const u8) void {
    const box = searchBoxInLayout(resolved, control);
    const focused = self.find_open and self.search_focus == control;

    // Paint the shared proximity glow beneath the field frame, preserving
    // the focused border and all existing text/caret rendering.
    if (self.find_open and self.close_tab == null and !self.menu_open) {
        ui.drawProximityGlow(
            @ptrCast(cr),
            .{ .x = @floatCast(box.x), .y = @floatCast(box.y), .w = @floatCast(box.w), .h = @floatCast(box.h) },
            field.metrics(.md, theme.global).radius,
            .{ .x = self.px, .y = self.py },
            null,
        );
    }

    if (ui.Layer.begin(cr, .{ .x = @floatCast(box.x), .y = @floatCast(box.y), .w = @floatCast(box.w), .h = @floatCast(box.h) })) |layer_value| {
        var layer = layer_value;
        _ = field.paintFrame(&layer.renderer, layer.local(), .{}, .{
            .focused = focused,
            .trace_phase = if (traceControl(self) == control) self.search_trace_phase else null,
        });
        layer.finish();
    }
    const text = textBox(resolved, control);
    _ = scrollField(cr, editor, text.w);
    const metrics = ui.fontMetrics(cr, ui.textSize());
    const line_height = metrics.ascent + metrics.descent;
    const baseline = @as(f64, @floatCast(text.y)) +
        (@as(f64, @floatCast(text.h)) - line_height) / 2 +
        metrics.ascent;
    const line_top = baseline - metrics.ascent;
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    c.cairo_rectangle(cr, text.x, text.y, text.w, text.h);
    c.cairo_clip(cr);
    const bytes = editor.text.items;
    const selected = editor.selection();
    const origin = text.x - editor.scroll;
    if (selected[0] != selected[1]) {
        const x = origin + ui.measureText(cr, bytes[0..selected[0]], ui.textSize(), false);
        const width = ui.measureText(cr, bytes[selected[0]..selected[1]], ui.textSize(), false);
        fill(cr, x, line_top, width, line_height, theme.global.app_item_selected);
    }
    var ink = theme.global.window_fg;
    if (bytes.len == 0) ink[3] *= 0.5;
    ui.setSource(cr, ink);
    ui.drawText(cr, if (bytes.len == 0) placeholder else bytes, origin, baseline, ui.textSize(), false);
    if (focused) self.paintCaret(cr);
}

fn searchButton(control: Control) button.Options {
    return .{
        .label = switch (control) {
            .previous => tr("Previous"),
            .next => tr("Next"),
            .toggle, .replace => tr("Replace"),
            .replace_all => tr("Replace All"),
            else => unreachable,
        },
        .icon = switch (control) {
            .previous => .chevron_up,
            .next => .chevron_down,
            .toggle => .edit,
            .replace => .repeat_one,
            .replace_all => .repeat,
            else => unreachable,
        },
        .variant = .ghost,
        .size = .sm,
    };
}

fn tooltipControl(self: *App, resolved: layout.Layout) ?Control {
    if (!self.find_open or self.menu_open or self.close_tab != null) return null;
    const control = searchHitInLayout(self, resolved, self.px, self.py) orelse return null;
    return switch (control) {
        .previous, .next, .replace, .replace_all => control,
        else => null,
    };
}

pub fn paintTooltip(self: *App, cr: *c.cairo_t, resolved: layout.Layout) void {
    const control = tooltipControl(self, resolved) orelse return;
    const label = searchButton(control).label;
    const anchor = searchBoxInLayout(resolved, control);
    const inset = 6;
    const height = tooltip.height(1);
    const window_width: f32 = @floatFromInt(self.w);
    const window_height: f32 = @floatFromInt(self.h);
    if (window_width <= 2 * inset or window_height < height + 2 * inset) return;
    const width = @min(window_width - 2 * inset, tooltip.width(@floatCast(ui.measureText(cr, label, ui.textSize(), false))));
    const x = std.math.clamp(@as(f32, @floatCast(anchor.x + anchor.w / 2)) - width / 2, inset, window_width - width - inset);
    // Keep the card off the search controls. Prefer the document below the grip.
    const below: f32 = @floatCast(resolved.search_handle.y + resolved.search_handle.h + inset);
    const above: f32 = @as(f32, @floatCast(resolved.search_panel.y)) - height - inset;
    const y = if (below + height <= window_height - inset) below else if (above >= inset) above else return;
    const look = tooltip.look(theme.global.app_toolbar, theme.global.window_fg, theme.shellPalette().accent, false);
    ui.drawTooltip(cr, .{ .x = x, .y = y, .w = width, .h = height }, &.{label}, look);
}

fn isReplaceControl(control: Control) bool {
    return control == .replacement or control == .replace or control == .replace_all;
}

fn clip(cr: *c.cairo_t, box: layout.Rect) void {
    c.cairo_rectangle(cr, box.x, box.y, box.w, box.h);
    c.cairo_clip(cr);
}

pub fn paintSearch(self: *App, cr: *c.cairo_t, resolved: layout.Layout) void {
    const panel = resolved.search_panel;
    if (panel.h <= 0 or panel.w <= 0) return;
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    clip(cr, panel);
    paintField(self, cr, resolved, .query, &self.query, tr("Find…"));
    paintSearchButtons(self, cr, resolved, &.{ .previous, .next, .toggle });
    if (resolved.replace_panel.h > 0) {
        clip(cr, resolved.replace_panel);
        paintField(self, cr, resolved, .replacement, &self.replacement, tr("Replace with…"));
        paintSearchButtons(self, cr, resolved, &.{ .replace, .replace_all });
    }
}

fn paintSearchButtons(self: *App, cr: *c.cairo_t, resolved: layout.Layout, controls: []const Control) void {
    for (controls) |control| {
        const box = searchBoxInLayout(resolved, control);
        c.cairo_save(cr);
        defer c.cairo_restore(cr);
        if (control == .toggle) {
            const query = resolved.query;
            const radius = @min(@as(f64, field.metrics(.md, theme.global).radius), query.w / 2, query.h / 2);
            ui.roundedPath(cr, query.x, query.y, query.w, query.h, radius);
            c.cairo_clip(cr);
        }
        var layer = ui.Layer.begin(cr, .{ .x = @floatCast(box.x), .y = @floatCast(box.y), .w = @floatCast(box.w), .h = @floatCast(box.h) }) orelse continue;
        const disabled = switch (control) {
            .previous, .next => self.query.text.items.len == 0,
            .replace, .replace_all => self.query.text.items.len == 0 or self.document().locked,
            else => false,
        };
        layer.renderer.palette = theme.shellPalette();
        const proximity: button.ProximitySample = if (self.close_tab == null and !self.menu_open) self.buttonProximity(box) else .{ .distance = std.math.inf(f32), .x = 0, .y = 0 };
        button.paint(&layer.renderer, layer.local(), searchButton(control), .{
            .focused = self.find_open and self.search_focus == control,
            .pointer = if (disabled) .disabled else if (self.find_open and self.close_tab == null and !self.menu_open and box.contains(self.px, self.py) and
                (!isReplaceControl(control) or resolved.replace_panel.contains(self.px, self.py))) .hover else .idle,
            .proximity_distance = proximity.distance,
            .proximity_x = proximity.x,
            .proximity_y = proximity.y,
        });
        layer.finish();
    }
}

test "focus trace applies only to the visible editing field in the focused window" {
    var app: App = .{ .io = std.testing.io };
    try std.testing.expectEqual(@as(?Control, null), traceControl(&app));
    app.focused = true;
    app.find_open = true;
    try std.testing.expectEqual(@as(?Control, .query), traceControl(&app));
    app.search_focus = .replacement;
    try std.testing.expectEqual(@as(?Control, null), traceControl(&app));
    app.replace_open = true;
    try std.testing.expectEqual(@as(?Control, .replacement), traceControl(&app));
    app.menu_open = true;
    try std.testing.expectEqual(@as(?Control, null), traceControl(&app));
    app.menu_open = false;
    app.focused = false;
    try std.testing.expectEqual(@as(?Control, null), traceControl(&app));
}

test "Find and Replace controls hit their painted regions" {
    var app = try App.init(std.testing.io);
    defer app.deinit();
    app.w = 520;
    app.h = 360;
    openSearch(&app, true);
    const resolved = editorLayout(&app);
    const size = resolved.previous.w;
    for ([_]Control{ .previous, .next, .toggle, .replace, .replace_all }) |control| {
        const box = searchBoxInLayout(resolved, control);
        try std.testing.expectEqual(size, box.w);
        try std.testing.expectEqual(resolved.previous.h, box.h);
    }
    try std.testing.expectEqual(@as(?@import("ui").layout.IconId, .repeat_one), searchButton(.replace).icon);
    try std.testing.expectEqual(@as(?@import("ui").layout.IconId, .repeat), searchButton(.replace_all).icon);
    for ([_]Control{ .replace, .replace_all }) |control| {
        const box = searchBoxInLayout(resolved, control);
        app.handleMotion(box.x + box.w / 2, box.y + box.h / 2);
        try std.testing.expectEqual(@as(?Control, control), tooltipControl(&app, resolved));
    }
    app.handleMotion(-1, -1);
    try std.testing.expectEqual(@as(?Control, null), tooltipControl(&app, resolved));
    for (order) |control| {
        const box = searchBoxInLayout(resolved, control);
        try std.testing.expect(box.w > 0 and box.h > 0);
        try std.testing.expectEqual(@as(?Control, control), searchHit(&app, box.x + box.w / 2, box.y + box.h / 2));
    }
    searchActivate(&app, .toggle);
    try std.testing.expect(!app.replace_open);
    try std.testing.expectEqual(resolved.query, editorLayout(&app).query);
    const hidden = resolved.replacement;
    const pencil = resolved.toggle;
    const text = textBox(resolved, .query);
    try std.testing.expect(text.x + text.w <= pencil.x);
    try std.testing.expectEqual(@as(?Control, null), searchHit(&app, hidden.x + hidden.w / 2, hidden.y + hidden.h / 2));
}

test "Previous and Next navigate in opposite directions and wrap" {
    var app = try App.init(std.testing.io);
    defer app.deinit();
    try app.document().insert("cat dog cat");
    app.document().move(0, false);
    openSearch(&app, false);
    try app.query.insert(a, "cat");

    searchActivate(&app, .previous);
    try std.testing.expectEqual(@as(usize, 8), app.document().selection()[0]);
    searchActivate(&app, .next);
    try std.testing.expectEqual(@as(usize, 0), app.document().selection()[0]);

    app.shift = true;
    searchKey(&app, c.XKB_KEY_Return, "");
    try std.testing.expectEqual(@as(usize, 8), app.document().selection()[0]);
}

test "Find drawer toggles from the strip and Ctrl+grave without claiming tilde" {
    var app = try App.init(std.testing.io);
    defer app.deinit();
    app.w = 520;
    app.h = 360;
    const closed = editorLayout(&app);
    const stripe = closed.search_handle;
    try std.testing.expectEqual(app.topInset(), stripe.y);
    app.strip_in_titlebar = true;
    try std.testing.expectEqual(@as(f64, 0), editorLayout(&app).search_handle.y);
    app.strip_in_titlebar = false;
    // A point on the rail, deliberately outside its central droplet.
    const rail_x = (stripe.x + closed.search_drop.x) / 2;
    const rail_y = stripe.y + stripe.h / 2;
    try std.testing.expectEqual(@as(?Control, .drawer), searchHit(&app, rail_x, rail_y));
    app.handleMotion(rail_x, rail_y);
    app.handleButton(0x110, true);
    try std.testing.expect(app.find_open and !app.replace_open);
    const expanded_grip = editorLayout(&app).search_handle;
    try std.testing.expect(expanded_grip.y > stripe.y);
    try std.testing.expect(searchHit(&app, rail_x, rail_y) != .drawer);
    app.handleMotion(rail_x, expanded_grip.y + expanded_grip.h / 2);
    app.handleButton(0x110, true);
    try std.testing.expect(!app.find_open);

    app.ctrl = true;
    try std.testing.expect(!app.keyRepeats(c.XKB_KEY_grave, "`"));
    app.handleKey(c.XKB_KEY_grave, "`");
    try std.testing.expect(app.find_open);
    app.ctrl = false;
    app.handleKey(c.XKB_KEY_asciitilde, "~");
    try std.testing.expectEqualStrings("~", app.query.text.items);

    app.ctrl = true;
    app.handleKey(c.XKB_KEY_h, "");
    try std.testing.expect(app.replace_open);
    app.handleKey(c.XKB_KEY_grave, "`");
    try std.testing.expect(!app.find_open);
    app.handleKey(c.XKB_KEY_grave, "`");
    try std.testing.expect(app.find_open and app.replace_open);
    app.ctrl = false;
    app.handleKey(c.XKB_KEY_Escape, "");
    app.handleKey(c.XKB_KEY_asciitilde, "~");
    try std.testing.expect(!app.find_open);
    try std.testing.expectEqualStrings("~", app.document().text.items);
}

test "a sliding drawer only accepts input in its revealed panel" {
    var app = try App.init(std.testing.io);
    defer app.deinit();
    app.w = 520;
    app.h = 360;
    _ = app.drawer_motion.step(0, false);
    openSearch(&app, true);
    _ = app.drawer_motion.step(10, true);
    _ = app.drawer_motion.step(30, true);
    const midway = editorLayout(&app);
    const grip = midway.search_handle;
    try std.testing.expectEqual(@as(?Control, .drawer), searchHit(&app, grip.x + grip.w / 2, grip.y + grip.h / 2));
    const query = midway.query;
    try std.testing.expect(query.y < midway.search_panel.y);
    try std.testing.expectEqual(@as(?Control, null), searchHit(&app, query.x + 4, midway.search_panel.y - 1));

    toggleDrawer(&app);
    _ = app.drawer_motion.step(30, false);
    try std.testing.expectEqual(grip, editorLayout(&app).search_handle);
    const replacement = midway.replacement;
    try std.testing.expectEqual(@as(?Control, null), searchHit(&app, replacement.x + 4, replacement.y + replacement.h / 2));
}

test "the pencil slides Replace below a stationary Find row and reverses without jumping" {
    var app = try App.init(std.testing.io);
    defer app.deinit();
    app.w = 520;
    app.h = 360;
    _ = stepDrawer(&app, 0);
    openSearch(&app, false);
    _ = stepDrawer(&app, 10);
    _ = stepDrawer(&app, 250);

    const find = editorLayout(&app);
    const pencil = find.toggle;
    app.handleMotion(pencil.x + pencil.w / 2, pencil.y + pencil.h / 2);
    app.handleButton(0x110, true);
    app.handleButton(0x110, false);
    try std.testing.expect(app.replace_open);
    _ = stepDrawer(&app, 260);
    try std.testing.expectEqual(find.search_handle, editorLayout(&app).search_handle);

    try std.testing.expect(stepDrawer(&app, 310));
    const midway = editorLayout(&app);
    try std.testing.expectEqual(find.query, midway.query);
    try std.testing.expectEqual(find.toggle, midway.toggle);
    try std.testing.expect(midway.search_handle.y > find.search_handle.y);
    const replace = midway.replacement;
    const px = replace.x + replace.w / 2;
    try std.testing.expect(replace.y < midway.replace_panel.y);
    try std.testing.expect(searchHit(&app, px, (replace.y + midway.replace_panel.y) / 2) != .replacement);
    try std.testing.expectEqual(@as(?Control, .replacement), searchHit(&app, px, (midway.replace_panel.y + replace.y + replace.h) / 2));

    app.handleButton(0x110, true);
    app.handleButton(0x110, false);
    try std.testing.expect(!app.replace_open);
    _ = stepDrawer(&app, 310);
    try std.testing.expectEqual(midway.search_handle, editorLayout(&app).search_handle);
    try std.testing.expect(stepDrawer(&app, 380));
    try std.testing.expect(editorLayout(&app).search_handle.y < midway.search_handle.y);
    try std.testing.expect(stepDrawer(&app, 560));
    try std.testing.expectEqual(find.search_handle, editorLayout(&app).search_handle);
    try std.testing.expect(!stepDrawer(&app, 580));
}
