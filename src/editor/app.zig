const std = @import("std");
const i18n = @import("i18n");
const tr = i18n.tr;
const c = @import("c_gfx");
const ui = @import("ui").cairo;
const theme = @import("ui").theme;
const scrollbar = @import("ui").widgets.scrollbar;
const button = @import("ui").widgets.button;
const field = @import("ui").widgets.field;
const dialog = @import("ui").widgets.dialog;
const menu = @import("ui").context_menu;
const caret_mod = @import("caret.zig");
const reflow_mod = @import("reflow.zig");
const input = @import("ui").input;
const Document = @import("document.zig").Document;
const view = @import("view.zig");
const lines = @import("lines.zig");
const op = @import("operation.zig");
const app_files = @import("app_files.zig");
const app_view = @import("app_view.zig");
const app_input = @import("app_input.zig");
const app_paint = @import("app_paint.zig");
const app_search = @import("app_search.zig");
const app_edit = @import("app_edit.zig");
const app_controls = @import("app_controls.zig");
const app_drafts = @import("app_drafts.zig");
const app_move = @import("app_move.zig");
const app_recent = @import("app_recent.zig");
const drafts = @import("drafts.zig");
const editor_preferences = @import("preferences.zig");
const a = std.heap.c_allocator;
pub const status_h: f64 = 26;
const Status = struct {
    revision: usize = std.math.maxInt(usize),
    cursor: usize = 0,
    line: usize = 0,
    column: usize = 0,
};
/// Stand-in for the position of a cursor too far from the view to measure.
pub const far: c_int = 1_000_000 * 1024;
pub const Action = enum { new, new_window, open, open_recent, save, save_as, find, replace, wrap, line_numbers, always_on_top };
/// One menu row. `menu_rows` is the only description of the menu: painting,
/// hit testing, its height and dispatch all read it.
pub const MenuRow = struct {
    action: Action,
    label: i18n.Message,
    /// Faint shortcut text on the right.
    hint: ?[]const u8 = null,
    /// `check` rows show a checkmark while their setting is on (`menuChecked`).
    icon: union(enum) { none, fixed: @import("ui").layout.IconId, check } = .none,
    /// A separator above the row.
    separator: bool = false,
    /// Shown only while the compositor reports the window's state.
    needs_window_state: bool = false,
};
pub const menu_rows = [_]MenuRow{
    .{ .action = .new, .label = i18n.msg("New"), .hint = "CTRL+N", .icon = .{ .fixed = .plus } },
    .{ .action = .new_window, .label = i18n.msg("New Window"), .hint = "CTRL+SHIFT+N", .icon = .{ .fixed = .plus } },
    .{ .action = .open, .label = i18n.msg("Open"), .hint = "CTRL+O", .icon = .{ .fixed = .open } },
    .{ .action = .open_recent, .label = i18n.msg("Open Recent"), .icon = .{ .fixed = .clock } },
    .{ .action = .save, .label = i18n.msg("Save"), .hint = "CTRL+S", .icon = .{ .fixed = .save }, .separator = true },
    .{ .action = .save_as, .label = i18n.msg("Save As"), .hint = "CTRL+SHIFT+S", .icon = .{ .fixed = .save } },
    .{ .action = .find, .label = i18n.msg("Find"), .hint = "CTRL+F", .icon = .{ .fixed = .search }, .separator = true },
    .{ .action = .replace, .label = i18n.msg("Replace"), .hint = "CTRL+H", .icon = .{ .fixed = .search } },
    .{ .action = .wrap, .label = i18n.msg("Word Wrap"), .icon = .check },
    .{ .action = .line_numbers, .label = i18n.msg("Line Numbers"), .icon = .check },
    .{ .action = .always_on_top, .label = i18n.msg("Always on Top"), .icon = .check, .separator = true, .needs_window_state = true },
};
comptime {
    // Rows that can be hidden come last, so a shown row's index is its index
    // here; every action has exactly one row.
    var hiding = false;
    var seen: [std.enums.values(Action).len]bool = @splat(false);
    for (menu_rows) |row| {
        if (row.needs_window_state) hiding = true else if (hiding) @compileError("a menu row that can hide must be last");
        const index = @intFromEnum(row.action);
        if (seen[index]) @compileError("menu action listed twice");
        seen[index] = true;
    }
    for (seen) |present| {
        if (!present) @compileError("menu action without a row");
    }
}
/// The menu row whose submenu lists the recent files.
pub const recent_row = blk: {
    for (menu_rows, 0..) |row, i| if (row.action == .open_recent) break :blk i;
    unreachable;
};
pub const Tab = struct {
    id: usize,
    doc: Document = .{},
    path: ?[:0]u8 = null,
    stamp: ?op.Stamp = null,
    /// Pixels of the first visible line (`doc.top`) scrolled out of view.
    dy: f64 = 0,
    scroll_x: f64 = 0,
    measure: view.Measure = .{},
    /// The status bar's line and column, recomputed only when the cursor or text moves.
    status: Status = .{},
    /// The draft file this tab's unsaved text lives in, and the revision of the
    /// text it holds; null while the tab has none (see `drafts.zig`).
    draft_name: ?u64 = null,
    draft_rev: ?usize = null,
    /// Shown side by side with another version of its text (`compare.zig`).
    compare: ?*@import("compare.zig").Compare = null,
    pub fn deinit(tab: *Tab) void {
        if (tab.compare) |cmp| cmp.deinit();
        tab.doc.deinit();
        if (tab.path) |path| a.free(path);
        a.destroy(tab);
    }
    pub fn name(tab: *Tab) []const u8 {
        return if (tab.path) |path| std.fs.path.basename(path) else tr("Untitled");
    }
};
pub const App = struct {
    tabs: std.ArrayList(*Tab) = .empty,
    selected: usize = 0,
    next_id: usize = 1,
    /// How far the tab strip is scrolled, in pixels.
    /// The window's own tab strip, when the compositor cannot show the tabs.
    strip: @import("ui").tab_strip = .{},
    w: i32 = 900,
    h: i32 = 620,
    scale: i32 = 1,
    dirty: bool = true,
    title_changed: bool = true,
    closed: bool = false,
    /// Set by the New Window action; the event loop opens the window.
    new_window: bool = false,
    /// The window's Always on Top state as the compositor reports it through
    /// the titlebar strip; null: the menu has no such row.
    window_on_top: ?bool = null,
    /// The menu asked to change it; `client_tabs.sync` sends the request.
    window_on_top_request: ?bool = null,
    /// A tab the strip asked to tear off into a window of its own; the event
    /// loop opens it.
    tear_tab: ?usize = null,
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,
    focused: bool = false,
    caret: caret_mod.Caret = .{},
    caret_painted: caret_mod.Rect = .{},
    caret_snap: bool = true,
    caret_dirty: bool = false,
    /// Only proximity glow changed: a full repaint, but paced by the frame
    /// callback instead of following every pointer motion.
    glow_dirty: bool = false,
    search_trace_phase: ?f32 = null,
    search_trace_dirty: bool = false,
    drawer_dirty: bool = false,
    caret_activity: usize = 0,
    /// Lines an edit moved, gliding to their new places (see `reflow.zig`).
    reflow: reflow_mod.Reflow = .{},
    /// The animation has a frame to paint; follows the display like `glow_dirty`.
    reflow_dirty: bool = false,
    /// The loop time of the frame being prepared, shared by the caret and the rows.
    frame_ms: i64 = 0,
    menu_open: bool = false,
    menu_selected: ?usize = null,
    menu_anchor: f64 = 0,
    menu_anchor_left: bool = false,
    menu_preferred_width: f64 = menu.width,
    menu_glide: @import("ui").menu_glide.Glide = .{},
    /// The Open Recent submenu is showing; `sub_selected` is its highlighted row.
    sub_open: bool = false,
    sub_selected: ?usize = null,
    sub_glide: @import("ui").menu_glide.Glide = .{},
    /// Paths for that submenu, newest first, reread each time the menu opens.
    recent: std.ArrayList([:0]u8) = .empty,
    environ: std.process.Environ = .empty,
    has_titlebar: bool = true,
    /// The compositor draws the tabs in its titlebar (`client_tabs.zig`), so the
    /// window has no strip of its own and its content starts at the top.
    strip_in_titlebar: bool = false,
    dragging: bool = false,
    drag_word: ?[2]usize = null,
    /// A compare's old pane: a drag selecting in it, and the segments it
    /// last drew (for clicks: `compare_view.oldIndexAt`).
    old_dragging: bool = false,
    old_rows: std.ArrayList(@import("compare_view.zig").OldRow) = .empty,
    last_text_click: ?struct { time: i64, x: f64, y: f64, tab: usize } = null,
    scroll_drag: scrollbar.Drag = .{},
    bar_appearance: scrollbar.Appearance = .{},
    /// The scroll position and tab the scrollbar last saw: only a scroll within
    /// the same tab shows feedback, not switching to a tab scrolled elsewhere.
    bar_observed: f64 = 0,
    bar_tab: ?*Tab = null,
    px: f64 = -1,
    py: f64 = -1,
    wrap: bool = true,
    line_numbers: bool = false,
    line_count_revision: usize = std.math.maxInt(usize),
    line_count: usize = 1,
    io: std.Io,
    operation: ?*op.Operation = null,
    queue: std.ArrayList([:0]u8) = .empty,
    /// What the current tab's compare pads rows with (`App.port`).
    pad_context: @import("compare_view.zig").PadContext = undefined,
    /// Compares waiting for their file's tab to load (`openComparing`).
    pending_compares: std.ArrayList(@import("app_files.zig").PendingCompare) = .empty,
    close_tab: ?usize = null,
    close_all: bool = false,
    close_choice: usize = 2,
    notice: [512]u8 = @splat(0),
    notice_len: usize = 0,
    title: [1024:0]u8 = @splat(0),
    find_open: bool = false,
    drawer_motion: @import("drawer_motion.zig").Motion = .{},
    replace_open: bool = false,
    replace_motion: @import("drawer_motion.zig").Motion = .{},
    search_focus: app_search.Control = .query,
    search_dragging: bool = false,
    query: @import("../files/editor.zig").Editor = .{},
    replacement: @import("../files/editor.zig").Editor = .{},
    clipboard: std.ArrayList(u8) = .empty,
    clipboard_revision: usize = 0,
    paste_requested: bool = false,
    paste_owner: ?@import("app_paste.zig").Owner = null,
    preedit: std.ArrayList(u8) = .empty,
    layouts: view.Layouts = .{},
    rows: std.ArrayList(view.Row) = .empty,
    /// Where unsaved text is kept between sessions; null when it cannot be.
    keeper: ?*drafts.Keeper = null,

    pub fn init(io: std.Io) !App {
        var self: App = .{ .io = io };
        try self.newTab();
        return self;
    }
    pub fn loadPreferences(self: *App) void {
        const file = editor_preferences.Preferences.path(a, self.environ) catch return;
        defer a.free(file);
        self.line_numbers = editor_preferences.Preferences.load(a, self.io, file).line_numbers;
    }
    pub fn savePreferences(self: *App) void {
        const file = editor_preferences.Preferences.path(a, self.environ) catch return;
        defer a.free(file);
        const preferences: editor_preferences.Preferences = .{
            .line_numbers = self.line_numbers,
        };
        preferences.save(a, self.io, file) catch {};
    }
    pub fn deinit(self: *App) void {
        self.deinitDrafts();
        self.deinitRecent();
        if (self.operation) |job| job.deinit();
        for (self.tabs.items) |tab| tab.deinit();
        self.tabs.deinit(a);
        for (self.queue.items) |path| a.free(path);
        self.queue.deinit(a);
        for (self.pending_compares.items) |*pending| pending.deinit();
        self.pending_compares.deinit(a);
        self.old_rows.deinit(a);
        self.query.deinit(a);
        self.replacement.deinit(a);
        self.clipboard.deinit(a);
        self.preedit.deinit(a);
        self.rows.deinit(a);
        self.reflow.deinit();
        self.layouts.deinit();
    }
    pub fn current(self: *App) *Tab {
        return self.tabs.items[self.selected];
    }
    pub fn tabId(self: *App) usize {
        return self.current().id;
    }
    pub fn editRevision(self: *App) usize {
        return self.current().doc.revision;
    }
    pub fn document(self: *App) *Document {
        return &self.current().doc;
    }
    pub fn findTab(self: *App, id: usize) ?usize {
        for (self.tabs.items, 0..) |tab, i| if (tab.id == id) return i;
        return null;
    }
    pub fn newTab(self: *App) !void {
        if (self.close_tab != null) return;
        const tab = try a.create(Tab);
        errdefer a.destroy(tab);
        tab.* = .{ .id = self.next_id };
        self.next_id += 1;
        try self.tabs.append(a, tab);
        self.selected = self.tabs.items.len - 1;
        self.changed();
    }
    pub fn changed(self: *App) void {
        @import("app_paste.zig").validate(self);
        self.dirty = true;
        if (self.tabs.items.len == 0) return;
        const tab = self.current();
        const name = if (std.unicode.utf8ValidateSlice(tab.name())) tab.name() else tr("Text file");
        var title: [1024:0]u8 = undefined;
        const value = i18n.fmtZ(&title, tr("{modified}{name} — Text Editor ({tab}/{tabs})"), .{ .modified = if (tab.doc.modified()) "* " else "", .name = name, .tab = self.selected + 1, .tabs = self.tabs.items.len }) catch "";
        // Resizing and moving the caret do not change the window title. Avoid
        // sending a redundant set_title alongside every resize buffer commit.
        if (!std.mem.eql(u8, std.mem.span(self.getTitle()), value)) {
            @memcpy(self.title[0..value.len], value);
            self.title[value.len] = 0;
            self.title_changed = true;
        }
    }

    pub const CaretState = app_paint.CaretState;
    pub const caretState = app_paint.caretState;
    pub const stepCaret = app_paint.stepCaret;
    pub const stepReflow = app_paint.stepReflow;
    pub const caretDamage = app_paint.caretDamage;
    pub const paintCaret = app_paint.paintCaret;
    pub const dismissMenu = app_paint.dismissMenu;
    pub const toggleMenu = app_paint.toggleMenu;
    pub const menuBox = app_paint.menuBox;
    pub const menuRow = app_paint.menuRow;
    pub const menuHit = app_paint.menuHit;
    pub const menuCount = app_paint.menuCount;
    pub const paintMenu = app_paint.paintMenu;
    pub const paintButton = app_paint.paintButton;
    pub const paintIcon = app_controls.paintIcon;
    pub const hoverTarget = app_controls.hoverTarget;
    pub const closeFooter = app_controls.closeFooter;
    pub const stripTabs = app_controls.stripTabs;
    pub const stripMotion = app_controls.stripMotion;
    pub const stripAction = app_controls.stripAction;
    pub const buttonProximity = app_controls.buttonProximity;
    pub const proximityChanged = app_controls.proximityChanged;
    pub const render = app_paint.render;
    pub const paintLine = app_paint.paintLine;
    pub const paintLineNumber = app_paint.paintLineNumber;
    pub const paintClose = app_paint.paintClose;
    pub fn getTitle(self: *App) [*:0]const u8 {
        return &self.title;
    }

    pub const message = app_files.message;
    pub const failure = app_files.failure;
    pub const open = app_files.open;
    pub const openComparing = app_files.openComparing;
    pub const sync = app_files.sync;
    pub const choose = app_files.choose;
    pub const startSave = app_files.startSave;
    pub const save = app_files.save;
    pub const requestClose = app_files.requestClose;
    pub const closeSelected = app_files.closeSelected;
    pub const finishClose = app_files.finishClose;
    pub const act = app_files.act;

    pub const refreshRecent = app_recent.refreshRecent;
    pub const recordRecent = app_recent.recordRecent;
    pub const clearRecent = app_recent.clearRecent;
    pub const recentEnabled = app_recent.enabled;
    pub const deinitRecent = app_recent.deinitRecent;

    pub const movable = app_move.movable;
    pub const replaceBlank = app_move.replaceBlank;
    pub const takeTab = app_move.take;
    pub const adoptTab = app_move.adopt;
    pub const join = app_drafts.join;
    pub const openDrafts = app_drafts.openDrafts;
    pub const stepDrafts = app_drafts.stepDrafts;
    pub const draftTimeout = app_drafts.draftTimeout;
    pub const draftWake = app_drafts.draftWake;
    pub const drainDrafts = app_drafts.drainDrafts;
    pub const signaled = app_drafts.signaled;
    pub const deinitDrafts = app_drafts.deinitDrafts;

    pub const resize = app_view.resize;
    pub const viewTop = app_view.viewTop;
    pub const topInset = app_view.topInset;
    pub const editorLayout = app_search.editorLayout;
    pub const openMenuAt = app_paint.openMenuAt;
    pub const stepMenus = app_paint.stepMenus;
    pub const menusAnimating = app_paint.menusAnimating;
    pub const viewHeight = app_view.viewHeight;
    pub const cancelDrag = app_view.cancelDrag;
    pub const pointerLeave = app_search.interruptSearchClicks;
    pub fn keyboardLeave(self: *App) void {
        app_search.interruptSearchClicks(self);
        @import("app_paste.zig").invalidate(self);
    }
    pub const cursorName = app_view.cursorName;
    pub const textOriginX = app_view.textOriginX;
    pub const scrollbarGeometry = app_view.scrollbarGeometry;
    pub const scrollOffset = app_view.scrollOffset;
    pub const seekScroll = app_view.seekScroll;
    pub const port = app_view.port;
    pub const stepBar = app_view.stepBar;
    pub const barTimeout = app_view.barTimeout;
    pub const handleScroll = app_view.handleScroll;
    pub const caretRect = app_view.caretRect;
    pub const caretRectNear = app_view.caretRectNear;
    pub const inputRectangle = app_view.inputRectangle;
    pub const reveal = app_view.reveal;

    pub const indexAt = app_input.indexAt;
    pub const handleMotion = app_input.handleMotion;
    pub const handleButton = app_input.handleButton;
    pub const pasteText = app_input.pasteText;
    pub const findNext = app_search.findNext;
    pub const openSearch = app_search.openSearch;
    pub const searchEditor = app_search.searchEditor;
    pub const searchTraceActive = app_search.searchTraceActive;
    pub const stepSearchTrace = app_search.stepSearchTrace;
    pub const searchBox = app_search.searchBox;
    pub const searchHit = app_search.searchHit;
    pub const searchKey = app_search.searchKey;
    pub const searchActivate = app_search.searchActivate;
    pub const paintSearch = app_search.paintSearch;
    pub const searchCaret = app_search.searchCaret;
    pub const keyRepeats = app_input.keyRepeats;
    pub const handleKey = app_input.handleKey;
    pub const editKey = app_edit.editKey;
};
pub fn fill(cr: *c.cairo_t, x: f64, y: f64, w: f64, h: f64, color: [4]f32) void {
    ui.setSource(cr, color);
    c.cairo_rectangle(cr, x, y, w, h);
    c.cairo_fill(cr);
}
