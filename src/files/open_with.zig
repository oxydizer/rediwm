//! Shared modal application picker for Open With and desktop shortcuts. Geometry is shared by painting and input.
const std = @import("std");
const i18n = @import("i18n");
const tr = i18n.tr;
const associations = @import("associations.zig");
const c = @import("c_gfx");
const ui = @import("ui").cairo;
const theme = @import("ui").theme;
const scrollbar = @import("ui").widgets.scrollbar;
const chrome = @import("ui").window_chrome;
const frame = @import("ui").widgets.dialog;
const interaction = @import("ui").button_interaction;
const button = @import("ui").widgets.button;
const checkbox = @import("ui").widgets.checkbox;
const fold = @import("ui").fold;
const Editor = @import("editor.zig").Editor;
const editor_field = @import("editor_field.zig");
const HeaderRect = @import("header.zig").Rect;
const icons = @import("../icon_cache.zig");
const icon_theme = @import("../icon_theme.zig");
const Rect = ui.Rect;
const AppEntry = @import("../start_menu/applications.zig").AppEntry;

pub const Action = enum { none, cancel, open };
/// The control under the pointer. `row` indexes the filtered list.
pub const Target = union(enum) { none, close, cancel, open, more, remember, row: usize };
const Focus = enum { search, list, more, remember, cancel, open };
const row_height: f32 = 34;
const vertical_margin: f32 = 16;
const compact_list_top: f32 = 36;
const compact_divider_inset: f32 = 95;

/// Files requests at least its usual 240 px of content. Tall titlebar
/// themes may also need room for the compact search, one row and footer.
pub fn minimumContentHeight() i32 {
    return @max(240, (chrome.Metrics{}).titlebarHeight() +
        @as(i32, @intFromFloat(vertical_margin + compact_list_top + row_height + compact_divider_inset)));
}

const dialog_footer = @import("ui").widgets.dialog_footer;
const OpenFooter = dialog_footer.Footer(enum { cancel, open });

fn footerActions(shortcut: bool) [2]OpenFooter.Action {
    return .{
        .{ .id = .open, .role = .primary, .width = if (shortcut) 124 else 84 },
        .{ .id = .cancel, .role = .cancel, .width = 80 },
    };
}

/// Cancel and Open (or Add Shortcut), right-aligned in the user's order.
fn footer(width: f32, y: f32, h: f32, shortcut: bool) OpenFooter.Layout {
    return OpenFooter.layout(&footerActions(shortcut), dialog_footer.preferred, .{ .x = 16, .y = y, .w = width, .h = h }, .{ .height = h, .min_width = 0 });
}

pub const Geometry = struct {
    box: Rect,
    search: Rect,
    list: Rect,
    more: Rect,
    remember: Rect,
    cancel: Rect,
    open: Rect,
    close: Rect,
    /// Y of the rule above the "more apps" button.
    divider: f32,
    rows: usize,

    pub fn init(w: i32, h: i32, count: usize) Geometry {
        return initMode(w, h, count, false);
    }

    fn initMode(w: i32, h: i32, count: usize, shortcut: bool) Geometry {
        const width: f32 = @min(480, @as(f32, @floatFromInt(w)) - 24);
        const header: f32 = @floatFromInt((chrome.Metrics{}).titlebarHeight());
        const height: f32 = @min(@min(500, header + @as(f32, if (shortcut) 140 else 236) + @as(f32, @floatFromInt(@max(1, count))) * row_height), @as(f32, @floatFromInt(h)) - vertical_margin);
        const box: Rect = .{ .x = (@as(f32, @floatFromInt(w)) - width) / 2, .y = (@as(f32, @floatFromInt(h)) - height) / 2, .w = @max(0, width), .h = @max(0, height) };
        if (!shortcut and h < minimumContentHeight()) return tooShort(box);

        const compact = height < header + 290;
        // First drop the heading, then reclaim footer gaps if a full row still
        // cannot fit below the search field. Keep all compact hit heights.
        const tight = !shortcut and compact and height - 104 < header + 6 + 34 + row_height;
        const more_y = height - @as(f32, if (tight) compact_divider_inset - 3 else if (compact) 100 else 140);
        const divider = more_y - @as(f32, if (tight) 3 else if (compact) (if (shortcut) 8 else 4) else 18);
        const search_y = header + @as(f32, if (tight) 4 else if (compact) 6 else 32);
        const list_y = if (shortcut)
            header + @as(f32, if (compact) 34 else 64)
        else if (tight)
            header + compact_list_top
        else
            search_y + @as(f32, if (compact and search_y + 60 + row_height > divider) 34 else 60);
        const list_bottom = if (shortcut) height - 70 else divider;
        const list_height = @max(0, list_bottom - list_y);
        const rows: usize = @intFromFloat(@max(if (shortcut) @as(f32, 1) else 0, @floor(list_height / row_height)));
        const small: f32 = if (compact) 26 else 30;
        const button_y = height - @as(f32, if (tight) 36 else if (compact) 42 else 58);
        const button_h: f32 = if (compact) 32 else 34;
        const buttons = footer(@max(0, width - 32), button_y, button_h, shortcut);
        return .{
            .box = box,
            .search = if (shortcut) .{ .x = 0, .y = 0, .w = 0, .h = 0 } else .{ .x = 16, .y = search_y, .w = width - 32, .h = 28 },
            .list = .{ .x = 16, .y = list_y, .w = width - 32, .h = @as(f32, @floatFromInt(rows)) * row_height },
            .more = .{ .x = 16, .y = more_y, .w = width - 32, .h = small },
            .remember = .{ .x = 16, .y = height - @as(f32, if (tight) 64 else if (compact) 72 else 102), .w = width - 32, .h = small },
            .cancel = buttons.rect(.cancel) orelse .{ .x = 0, .y = 0, .w = 0, .h = 0 },
            .open = buttons.rect(.open) orelse .{ .x = 0, .y = 0, .w = 0, .h = 0 },
            .close = frame.closeBox(width),
            .divider = divider,
            .rows = rows,
        };
    }

    fn searchRect(self: Geometry) HeaderRect {
        return .{ .x = self.box.x + self.search.x, .y = self.box.y + self.search.y, .w = self.search.w, .h = self.search.h };
    }

    fn tooShort(available: Rect) Geometry {
        var box = available;
        box.h = @min(box.h, 84);
        box.y += (available.h - box.h) / 2;
        const hidden: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
        const cancel: Rect = if (box.h >= 40 and box.w >= 96)
            .{ .x = box.w - 88, .y = box.h - 36, .w = 80, .h = 32 }
        else
            hidden;
        return .{ .box = box, .search = hidden, .list = hidden, .more = hidden, .remember = hidden, .cancel = cancel, .open = hidden, .close = hidden, .divider = 0, .rows = 0 };
    }
};

pub const State = struct {
    cancel_button: interaction.Control = .{},
    open_button: interaction.Control = .{},
    more_button: interaction.Control = .{},
    close_button: interaction.Control = .{},
    placement: frame.Placement = .{},
    apps: associations.Applications,
    /// Borrowed from the desktop worker, whose catalog outlives the picker.
    shortcut_catalog: ?[]const AppEntry = null,
    query: []const u8 = "",
    search_edit: Editor = .{},
    search_dragging: bool = false,
    search_trace_phase: ?f32 = null,
    selected: usize = 0,
    offset: usize = 0,
    all: bool = false,
    remember: bool = false,
    focus: Focus = .list,
    message: []const u8 = "",

    fn baseGeometry(self: *const State, w: i32, h: i32) Geometry {
        // Filtering keeps the card still while the user types.
        // Reserve five normal-layout list rows in both hosts when space permits.
        const layout_count = if (self.shortcut_catalog) |catalog| catalog.len else @max(self.available(), 6);
        return Geometry.initMode(w, h, layout_count, self.shortcut_catalog != null);
    }

    pub fn initShortcuts(allocator: std.mem.Allocator, catalog: []const AppEntry) State {
        return .{ .apps = .{ .arena = std.heap.ArenaAllocator.init(allocator) }, .shortcut_catalog = catalog, .all = true };
    }

    pub fn shortcut(self: *const State) ?AppEntry {
        return self.shortcutAt(self.selected);
    }

    fn shortcutAt(self: *const State, index: usize) ?AppEntry {
        const catalog = self.shortcut_catalog orelse return null;
        var seen: usize = 0;
        for (catalog) |entry| {
            if (!fold.contains(entry.name, self.query, .{ .turkish = i18n.isTurkish() })) continue;
            if (seen == index) return entry;
            seen += 1;
        }
        return null;
    }

    /// The query borrows the desktop editor's storage until the next update.
    pub fn search(self: *State, query: []const u8) void {
        self.query = query;
        self.selected = 0;
        self.offset = 0;
        self.focus = .list;
    }

    /// Read-only action state shared by the picker and client inspection.
    pub fn hasSelection(self: *const State) bool {
        return if (self.shortcut_catalog != null) self.shortcutAt(0) != null else self.appIndex(0) != null;
    }

    pub fn canRemember(self: *const State) bool {
        return self.shortcut_catalog == null and self.apps.same_type and self.count() > 0;
    }

    pub fn geometry(self: *const State, w: i32, h: i32) Geometry {
        var geo = self.baseGeometry(w, h);
        geo.box = self.placement.box(geo.box, w, h);
        return geo;
    }

    pub fn stepButtons(self: *State, now: i64, w: i32, h: i32, x: f64, y: f64) interaction.Frame {
        const geo = self.geometry(w, h);
        var feedback = interaction.Frame.init(now, geo.box, x, y);
        const normal = geo.rows != 0;
        feedback.update(&self.cancel_button, geo.cancel, .secondary, .{ .focused = !normal or self.focus == .cancel });
        feedback.update(&self.close_button, if (normal) geo.close else null, .chrome, .{});
        feedback.update(&self.more_button, if (normal and self.shortcut_catalog == null) geo.more else null, .secondary, .{ .focused = self.focus == .more });
        const empty = if (self.shortcut_catalog != null) self.shortcutAt(0) == null else self.appIndex(0) == null;
        feedback.update(&self.open_button, if (normal) geo.open else null, .primary, .{
            .focused = self.focus == .open,
            .pointer = if (empty) .disabled else .idle,
        });
        return feedback;
    }

    pub fn searchRect(self: *const State, w: i32, h: i32) HeaderRect {
        return self.geometry(w, h).searchRect();
    }

    /// A visible search input that owns this picker's keyboard focus.
    /// Add Application uses the list's type-to-filter subtitle instead.
    pub fn hasSearchFocus(self: *const State, w: i32, h: i32) bool {
        if (self.focus != .search) return false;
        const rect = self.searchRect(w, h);
        return rect.w > 0 and rect.h > 0;
    }

    pub fn placeSearchCaret(self: *State, w: i32, h: i32, scale: f32, x: f64, extend: bool, preedit: []const u8) void {
        const rect = self.searchRect(w, h);
        if (rect.w <= 0 or rect.h <= 0) return;
        const area = editor_field.textArea(rect, true, false);
        const place = editor_field.hitAtWithPreedit(&self.search_edit, area, ui.textSize(), scale, x, self.search_dragging, preedit) orelse return;
        self.search_edit.move(place.caret, extend);
    }

    pub fn pointerButton(self: *State, w: i32, h: i32, x: f64, y: f64, pressed: bool) bool {
        if (self.shortcut_catalog == null and h < minimumContentHeight()) {
            self.placement.grab = null;
            return false;
        }
        return self.placement.button(self.baseGeometry(w, h).box, w, h, x, y, pressed);
    }

    pub fn motion(self: *State, w: i32, h: i32, x: f64, y: f64) bool {
        if (self.shortcut_catalog == null and h < minimumContentHeight()) {
            self.placement.grab = null;
            return false;
        }
        return self.placement.motion(self.baseGeometry(w, h).box, w, h, x, y);
    }

    pub fn init(a: std.mem.Allocator, paths: []const []const u8, locale_name: []const u8) !State {
        return fromApplications(try associations.Applications.init(a, paths, locale_name));
    }

    /// Takes ownership of a prepared application list. Hosts may discover
    /// associations on a worker before transferring them to the UI thread.
    pub fn fromApplications(apps: associations.Applications) State {
        return .{ .apps = apps, .all = apps.recommended == 0, .focus = .search };
    }

    pub fn deinit(self: *State) void {
        self.search_edit.deinit(self.apps.arena.child_allocator);
        self.apps.deinit();
    }

    pub fn queryChanged(self: *State, previous_revision: usize) void {
        if (previous_revision == self.search_edit.text_revision) return;
        self.selected = 0;
        self.offset = 0;
        self.message = "";
    }

    fn available(self: *const State) usize {
        return if (self.all) self.apps.entries.items.len else self.apps.recommended;
    }

    fn appMatches(entry: associations.Applications.Entry, query: []const u8, options: fold.Options) bool {
        return fold.contains(entry.name, query, options) or fold.contains(entry.id, query, options);
    }

    fn appIndex(self: *const State, index: usize) ?usize {
        const entries = self.apps.entries.items[0..self.available()];
        const query = self.search_edit.text.items;
        if (query.len == 0) return if (index < entries.len) index else null;
        const options: fold.Options = .{ .turkish = i18n.isTurkish() };
        var remaining = index;
        for (entries, 0..) |entry, i| {
            if (!appMatches(entry, query, options)) continue;
            if (remaining == 0) return i;
            remaining -= 1;
        }
        return null;
    }

    fn count(self: *const State) usize {
        const options: fold.Options = .{ .turkish = i18n.isTurkish() };
        if (self.shortcut_catalog) |catalog| {
            var total: usize = 0;
            for (catalog) |entry| {
                if (fold.contains(entry.name, self.query, options)) total += 1;
            }
            return total;
        }
        const query = self.search_edit.text.items;
        if (query.len == 0) return self.available();
        var total: usize = 0;
        for (self.apps.entries.items[0..self.available()]) |entry| {
            if (appMatches(entry, query, options)) total += 1;
        }
        return total;
    }

    fn reveal(self: *State, rows: usize) void {
        if (self.selected < self.offset) self.offset = self.selected;
        if (self.selected >= self.offset + rows) self.offset = self.selected + 1 - rows;
        self.offset = @min(self.offset, self.count() -| rows);
    }

    fn more(self: *State, rows: usize) void {
        self.message = "";
        self.all = !self.all;
        self.selected = if (self.search_edit.text.items.len == 0 and self.all and self.apps.recommended < self.apps.entries.items.len) self.apps.recommended else 0;
        self.offset = 0;
        self.focus = .list;
        self.reveal(rows);
    }

    /// Null lets Files send the key through its regular text editor.
    pub fn searchKey(self: *State, sym: u32, shift: bool, w: i32, h: i32) ?Action {
        if (h < minimumContentHeight()) return self.key(sym, shift, w, h);
        if (sym == c.XKB_KEY_Escape and self.search_edit.text.items.len > 0) {
            const revision = self.search_edit.text_revision;
            self.search_edit.set(self.apps.arena.child_allocator, "") catch unreachable;
            self.queryChanged(revision);
            self.focus = .search;
            return .none;
        }
        if (self.focus != .search) return self.key(sym, shift, w, h);
        return switch (sym) {
            c.XKB_KEY_Up, c.XKB_KEY_Down => blk: {
                self.focus = .list;
                self.reveal(self.geometry(w, h).rows);
                break :blk .none;
            },
            c.XKB_KEY_Escape, c.XKB_KEY_Tab, c.XKB_KEY_ISO_Left_Tab, c.XKB_KEY_Page_Up, c.XKB_KEY_Page_Down, c.XKB_KEY_Return, c.XKB_KEY_KP_Enter => self.key(sym, shift, w, h),
            else => null,
        };
    }

    pub fn key(self: *State, sym: u32, shift: bool, w: i32, h: i32) Action {
        const rows = self.geometry(w, h).rows;
        if (sym == c.XKB_KEY_Escape) return .cancel;
        if (rows == 0) return switch (sym) {
            c.XKB_KEY_Return, c.XKB_KEY_KP_Enter, c.XKB_KEY_space => .cancel,
            else => .none,
        };
        if (sym == c.XKB_KEY_Tab or sym == c.XKB_KEY_ISO_Left_Tab) {
            // The buttons come last, as they are shown.
            const cancel_first = OpenFooter.sequence(&footerActions(self.shortcut_catalog != null), dialog_footer.preferred).slice()[0] == 1;
            const buttons: [2]Focus = if (cancel_first) .{ .cancel, .open } else .{ .open, .cancel };
            const focuses: []const Focus = if (self.shortcut_catalog != null) &.{ .list, buttons[0], buttons[1] } else &.{ .search, .list, .more, .remember, buttons[0], buttons[1] };
            const index = std.mem.indexOfScalar(Focus, focuses, self.focus) orelse 0;
            self.focus = focuses[(index + (if (shift or sym == c.XKB_KEY_ISO_Left_Tab) focuses.len - 1 else @as(usize, 1))) % focuses.len];
        } else if (sym == c.XKB_KEY_Up or sym == c.XKB_KEY_Down or sym == c.XKB_KEY_Home or sym == c.XKB_KEY_End or sym == c.XKB_KEY_Page_Up or sym == c.XKB_KEY_Page_Down) {
            self.focus = .list;
            if (sym == c.XKB_KEY_Up) self.selected -|= 1;
            if (sym == c.XKB_KEY_Down) self.selected = @min(self.selected + 1, self.count() -| 1);
            if (sym == c.XKB_KEY_Home) self.selected = 0;
            if (sym == c.XKB_KEY_End) self.selected = self.count() -| 1;
            if (sym == c.XKB_KEY_Page_Up) self.selected -|= rows;
            if (sym == c.XKB_KEY_Page_Down) self.selected = @min(self.selected + rows, self.count() -| 1);
            self.reveal(rows);
        } else if (sym == c.XKB_KEY_Return or sym == c.XKB_KEY_KP_Enter or sym == c.XKB_KEY_space) {
            switch (self.focus) {
                .search, .list, .open => if (self.count() > 0) return .open,
                .cancel => return .cancel,
                .more => self.more(rows),
                .remember => if (self.apps.same_type and self.count() > 0) {
                    self.remember = !self.remember;
                },
            }
        }
        return .none;
    }

    pub fn hit(self: *const State, w: i32, h: i32, x: f64, y: f64) Target {
        const geo = self.geometry(w, h);
        const px: f32 = @floatCast(x - geo.box.x);
        const py: f32 = @floatCast(y - geo.box.y);
        if (contains(geo.close, px, py)) return .close;
        if (contains(geo.cancel, px, py)) return .cancel;
        if (contains(geo.open, px, py)) return .open;
        if (self.shortcut_catalog == null and contains(geo.more, px, py)) return .more;
        if (self.shortcut_catalog == null and contains(geo.remember, px, py)) return .remember;
        if (contains(geo.list, px, py)) {
            const result_count = self.count();
            const offset = if (self.shortcut_catalog == null) @min(self.offset, result_count -| geo.rows) else self.offset;
            const row = @as(usize, @intFromFloat((py - geo.list.y) / row_height)) + offset;
            if (row < result_count) return .{ .row = row };
        }
        return .none;
    }

    pub fn click(self: *State, w: i32, h: i32, x: f64, y: f64) Action {
        switch (self.hit(w, h, x, y)) {
            .none => {},
            .close, .cancel => return .cancel,
            .open => if (self.count() > 0) return .open,
            .more => self.more(self.geometry(w, h).rows),
            .remember => {
                self.focus = .remember;
                if (self.apps.same_type and self.count() > 0) self.remember = !self.remember;
            },
            .row => |row| {
                self.selected = row;
                self.focus = .list;
            },
        }
        return .none;
    }

    pub fn wheel(self: *State, delta: f64, w: i32, h: i32) void {
        const rows = self.geometry(w, h).rows;
        if (rows == 0) return;
        if (delta > 0) self.offset = @min(self.offset + 1, self.count() -| rows) else if (delta < 0) self.offset -|= 1;
    }

    /// Returns an owned request for the current selection. Hosts may submit
    /// it to a worker; it remains valid if this picker is dismissed immediately.
    pub fn prepareLaunch(self: *const State) !?associations.LaunchIntent {
        if (self.shortcut_catalog != null) return null;
        const index = self.appIndex(self.selected) orelse return null;
        return try self.apps.launchIntent(index, self.remember);
    }

    /// Files' existing host path. Desktop uses prepareLaunch and executes the
    /// same request on its worker instead of launching on the compositor thread.
    pub fn open(self: *State) bool {
        var intent = self.prepareLaunch() catch {
            self.message = tr("Could not prepare this application launch.");
            return false;
        } orelse return false;
        defer intent.deinit();
        var why: associations.Why = .{};
        intent.execute(&why) catch |err| {
            self.message = if (err == error.DefaultFailed) tr("Opened, but could not save the default app") else tr("Could not open with this app. Choose another.");
            return err == error.DefaultFailed;
        };
        return true;
    }

    pub fn draw(self: *State, cr: *c.cairo_t, w: i32, h: i32, mx: f64, my: f64, cfg: icon_theme.Config, io: std.Io, preedit: []const u8) void {
        self.drawImpl(cr, w, h, mx, my, cfg, io, true, preedit);
    }

    pub fn drawWindow(self: *State, cr: *c.cairo_t, w: i32, h: i32, mx: f64, my: f64, cfg: icon_theme.Config, io: std.Io, preedit: []const u8) void {
        self.drawImpl(cr, w, h, mx, my, cfg, io, false, preedit);
    }

    fn subtitle(self: *const State, buffer: []u8) []const u8 {
        if (self.message.len > 0) return self.message;
        if (self.shortcut_catalog != null) {
            if (self.query.len == 0) return tr("Choose an application to add to the desktop");
            return i18n.fmt(buffer, tr("Search: {query}"), .{ .query = self.query }) catch self.query;
        }

        const file_count = self.apps.paths.len;
        if (file_count == 1) return std.fs.path.basename(self.apps.paths[0]);
        const format = i18n.trn("{count} selected file", "{count} selected files", file_count);
        return i18n.fmt(buffer, format, .{ .count = file_count }) catch tr("Selected files");
    }

    fn drawImpl(self: *State, cr: *c.cairo_t, w: i32, h: i32, mx: f64, my: f64, cfg: icon_theme.Config, io: std.Io, backdrop: bool, preedit: []const u8) void {
        const geo = self.geometry(w, h);
        if (backdrop) {
            ui.setSource(cr, frame.backdropColor());
            c.cairo_paint(cr);
        }
        var layer = ui.Layer.begin(cr, geo.box) orelse return;
        defer {
            layer.finish();
            if (geo.search.w > 0 and geo.search.h > 0) {
                editor_field.draw(cr, &self.search_edit, geo.searchRect(), .{
                    .font_size = ui.textSize(),
                    .focused = self.focus == .search,
                    .trace_phase = if (self.focus == .search) self.search_trace_phase else null,
                    .search = true,
                    .hint = tr("Search applications…"),
                    .preedit = preedit,
                });
            }
        }
        const renderer = &layer.renderer;
        var palette = theme.shellPalette();
        palette.fg = theme.global.window_fg;
        palette.dim = palette.fg;
        palette.font_size = ui.textSize();
        palette.button_font_size = ui.textSize();
        renderer.palette = palette;
        if (geo.rows == 0) {
            frame.paintFrameWithBackground(renderer, layer.local(), theme.global.app_toolbar);
            if (geo.box.h >= 64)
                renderer.drawText(16, 4, geo.box.w - 32, 24, .{ .content = tr("Enlarge the window to choose an app"), .font_size = ui.textSize(), .color = palette.fg });
            if (geo.cancel.h > 0)
                button.paint(renderer, geo.cancel, .{ .size = .sm, .label = tr("Cancel") }, self.cancel_button.state);
            return;
        }
        const result_count = self.count();
        self.offset = @min(self.offset, result_count -| geo.rows);
        frame.paintWindowFrame(renderer, layer.local(), theme.global.app_toolbar);
        frame.paintWindowTitle(renderer, layer.local(), if (self.shortcut_catalog != null) tr("Add Application Shortcut") else tr("Open With"), .grid, null);
        var buffer: [256]u8 = undefined;
        const subtitle_text = self.subtitle(&buffer);
        const header: f32 = @floatFromInt((chrome.Metrics{}).titlebarHeight());
        const shortcut_mode = self.shortcut_catalog != null;
        if (shortcut_mode and geo.list.y - header > 50 or !shortcut_mode and geo.search.y - header > 24) {
            const y = if (shortcut_mode) geo.list.y - 50 else header + 8;
            renderer.drawText(16, y, geo.box.w - 32, 20, .{ .content = subtitle_text, .font_size = ui.textSize(), .color = palette.fg });
        }
        if (shortcut_mode or geo.list.y - geo.search.y >= 60)
            renderer.drawText(16, geo.list.y - 26, geo.box.w - 32, 20, .{ .content = if (self.all) tr("All Applications") else tr("Recommended Apps"), .font_size = ui.headingSize(), .weight = 600, .color = palette.fg });
        const hovered = self.hit(w, h, mx, my);
        if (result_count == 0) renderer.drawText(24, geo.list.y, geo.list.w - 16, row_height, .{ .content = if (self.search_edit.text.items.len > 0) tr("No matching applications") else tr("No applications available"), .font_size = ui.textSize(), .color = palette.fg });
        const end = @min(result_count, self.offset + geo.rows);
        for (self.offset..end) |i| {
            var shortcut_icons: [1][]const u8 = undefined;
            const entry: struct { name: []const u8, icons: []const []const u8, is_default: bool } = if (self.shortcut_catalog != null) blk: {
                const app = self.shortcutAt(i) orelse continue;
                if (app.icon) |name| shortcut_icons[0] = name;
                break :blk .{ .name = app.name, .icons = if (app.icon != null) &shortcut_icons else &.{}, .is_default = false };
            } else blk: {
                const app = self.apps.entries.items[self.appIndex(i) orelse continue];
                break :blk .{ .name = app.name, .icons = app.icons, .is_default = app.is_default };
            };
            const y = geo.list.y + @as(f32, @floatFromInt(i - self.offset)) * row_height;
            if (i == self.selected or std.meta.eql(hovered, .{ .row = i })) renderer.fillRect(geo.list.x, y, geo.list.w, row_height - 2, .{
                .color = if (i == self.selected) theme.global.app_nav_selected else theme.global.app_item_hover,
                .radius = palette.radius,
                .border_width = if (i == self.selected) 1 else 0,
                .border_color = palette.border_hover,
            });
            var icon: ?icons.Entry = null;
            for (entry.icons) |name| {
                icon = icons.get(cfg, io, name, @intFromFloat(18 * ui.scaleOf(cr)));
                if (icon != null) break;
            }
            if (icon) |image| renderer.drawImageCover(24, y + 7, 18, 18, 0, .{ .pixels = image.pixels, .width = @intCast(image.size), .height = @intCast(image.size) }) else renderer.drawIcon(24, y + 7, 18, 18, .{ .id = .grid, .color = palette.fg });
            const label = if (entry.is_default) i18n.fmt(&buffer, tr("{name} (default)"), .{ .name = entry.name }) catch entry.name else entry.name;
            renderer.drawText(52, y, geo.list.w - 44, row_height - 2, .{ .content = label, .font_size = ui.textSize(), .color = palette.fg });
        }
        const strip = scrollbar.gutter(theme.global.scrollbar_width);
        if (scrollbar.Geometry.compute(.vertical, .{ .x = geo.box.w - strip, .y = geo.list.y, .w = strip, .h = geo.list.h }, @floatFromInt(geo.rows), @floatFromInt(result_count), @floatFromInt(self.offset))) |bar|
            scrollbar.paint(renderer, scrollbar.look(bar, .{}, theme.global.scrollbar_width, palette));
        if (self.shortcut_catalog == null) {
            renderer.fillRect(16, geo.divider, geo.box.w - 32, 1, .{ .color = theme.global.app_divider });
            button.paint(renderer, geo.more, .{ .size = .sm, .variant = .secondary, .alignment = .left, .leading_icon = .plus, .label = if (self.all) tr("Back to recommended apps") else tr("Choose another app…") }, self.more_button.state);
            const extension = std.fs.path.extension(self.apps.paths[0]);
            const remember_label = if (extension.len > 0 and self.apps.paths.len == 1)
                i18n.fmt(&buffer, tr("Always use this app for {value} files"), .{ .value = extension }) catch tr("Always use this app for this file type")
            else
                tr("Always use this app for this file type");
            checkbox.paint(renderer, geo.remember, remember_label, .{ .checked = self.remember, .focused = self.focus == .remember, .disabled = !self.apps.same_type or result_count == 0 });
        }
        button.paint(renderer, geo.cancel, .{ .size = .sm, .label = tr("Cancel") }, self.cancel_button.state);
        button.paint(renderer, geo.open, .{ .size = .sm, .label = if (self.shortcut_catalog != null) tr("Add Shortcut") else tr("Open"), .variant = .primary }, self.open_button.state);
        button.paint(renderer, geo.close, .{ .icon = .close, .variant = .chrome, .label = tr("Close") }, self.close_button.state);
    }
};

fn contains(rect: Rect, x: f32, y: f32) bool {
    return x >= rect.x and y >= rect.y and x < rect.x + rect.w and y < rect.y + rect.h;
}

test {
    _ = @import("open_with_geometry_tests.zig");
}

test "Open With search filters the current mode and resets the selected row and scroll" {
    const a = std.testing.allocator;
    const dummy: *anyopaque = @ptrFromInt(1);
    var entries = [_]associations.Applications.Entry{
        .{ .app = dummy, .name = "Default", .icons = &.{}, .is_default = true },
        .{ .app = dummy, .name = "Text Éditor", .icons = &.{}, .is_default = false },
        .{ .app = dummy, .name = "Viewer", .icons = &.{}, .is_default = false },
        .{ .app = dummy, .name = "Alternate Éditor", .id = "org.example.alt.desktop", .icons = &.{}, .is_default = false },
    };
    var picker: State = .{ .apps = .{ .arena = std.heap.ArenaAllocator.init(a), .recommended = 3 }, .focus = .search };
    defer picker.deinit();
    picker.apps.entries = .fromOwnedSlice(&entries);
    defer picker.apps.entries = .empty;

    const compact = picker.geometry(360, 240);
    try std.testing.expect(compact.search.y + compact.search.h < compact.list.y);
    try std.testing.expect(compact.list.y + compact.list.h <= compact.divider);
    try std.testing.expectEqual(@as(?Action, .none), picker.searchKey(c.XKB_KEY_Down, false, 360, 240));
    try std.testing.expectEqual(@as(usize, 0), picker.selected);
    _ = picker.searchKey(c.XKB_KEY_End, false, 360, 240);
    try std.testing.expectEqual(@as(usize, 2), picker.selected);
    try std.testing.expect(picker.offset > 0);

    const revision = picker.search_edit.text_revision;
    try picker.search_edit.insert(a, "éDIT");
    picker.queryChanged(revision);
    try std.testing.expectEqual(@as(usize, 0), picker.selected);
    try std.testing.expectEqual(@as(usize, 0), picker.offset);
    try std.testing.expectEqual(compact.box, picker.geometry(360, 240).box);
    try std.testing.expectEqual(@as(usize, 1), picker.count());
    try std.testing.expectEqual(@as(?usize, 1), picker.appIndex(0));
    picker.more(compact.rows);
    try std.testing.expectEqual(@as(usize, 2), picker.count());
    try std.testing.expectEqual(@as(?usize, 3), picker.appIndex(1));
    try picker.search_edit.set(a, "EXAMPLE.ALT");
    try std.testing.expectEqual(@as(?usize, 3), picker.appIndex(0));
    picker.more(compact.rows);
    try std.testing.expectEqual(@as(usize, 0), picker.count());
    try std.testing.expectEqual(@as(?Action, .none), picker.searchKey(c.XKB_KEY_Return, false, 360, 240));
    try std.testing.expectEqual(@as(?Action, .none), picker.searchKey(c.XKB_KEY_Escape, false, 360, 240));
    try std.testing.expectEqual(@as(usize, 3), picker.count());
    try std.testing.expectEqual(@as(?Action, .cancel), picker.searchKey(c.XKB_KEY_Escape, false, 360, 240));
}
