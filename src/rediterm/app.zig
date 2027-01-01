//! RediTerm in the app kit window host. Each tab owns a session on the
//! Files terminal engine (libvterm, the PTY helper, and the cell painter).
const std = @import("std");
const ui = @import("ui");
const shell = ui.cairo;
const c = @import("c_gfx");
const sessions = @import("sessions.zig");
const controls = @import("controls.zig");
const preferences = @import("preferences.zig");
const menus = @import("menus.zig");
const close_prompt = @import("close_prompt.zig");
const kitty_keys = @import("kitty_keys.zig");
const hints = @import("hints.zig");
const busy = @import("busy.zig");
const lantern = @import("../files/terminal/lantern.zig");
const osc52 = @import("osc52.zig");
const model = @import("../files/terminal/model.zig");
const links = @import("../files/terminal/links.zig");
const history_bar = @import("../files/terminal/history_bar.zig");
const scrollbar = ui.widgets.scrollbar;
const platform = @import("platform");
const selection_input = @import("../files/terminal/selection.zig");
const paint = @import("../files/terminal/paint.zig");
const search = @import("../files/terminal/search.zig");
const Editor = @import("../files/editor.zig").Editor;
const tc = model.c;
const nowMs = ui.key_repeat.nowMs;
const gpa = @import("memory").gpa;
const Region = ui.repaint.Region;
const Rect = ui.repaint.Rect;

/// Space between the window edge and the grid.
pub const pad = 6;
/// Scroll units (one wheel notch is 15) per line.
pub const wheel_step = 7.5;

pub const App = struct {
    // Read and written by the window host.
    w: i32 = 760,
    h: i32 = 460,
    scale: i32 = 1,
    density: f64 = 1,
    dirty: bool = true,
    closed: bool = false,
    suspended: bool = false,
    focused: bool = false,
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,
    clipboard_revision: u64 = 0,
    paste_requested: bool = false,
    /// While the caret glides: the host steps it on frame callbacks.
    animating: bool = false,

    /// Where the shell starts, and the command run instead of it (`-e`).
    directory: [:0]const u8,
    /// The initial tab's directory when opened from another window.
    initial_directory: ?[:0]u8 = null,
    io: std.Io,
    environ: std.process.Environ,
    children: platform.child.Set = .{},
    scrollbar_drag: scrollbar.Drag = .{},
    scrollbar_appearance: scrollbar.Appearance = .{},
    scrollbar_offset: i32 = 0,
    scrollbar_history: i32 = 0,
    command: Command = null,
    title: ?[:0]const u8 = null,
    hold: bool = false,
    terminal_opacity: ?f32 = null,
    started: bool = false,
    failure: ?[]const u8 = null,
    tabs: std.ArrayList(sessions.Tab) = .empty,
    next_id: u32 = 1,
    new_window_requested: bool = false,
    tab_transfer: ?@import("app_kit").window.TabTransfer = null,
    selected: usize = 0,
    closing: bool = false,
    close_dialog: close_prompt.Prompt = .{},
    strip_in_titlebar: bool = false,
    strip: ui.tab_strip = .{},
    header_strip: ui.tab_strip = .{},
    header_width: f64 = 0,
    header_dirty: bool = false,
    spinner_phase: u5 = 0,
    menu: menus.Menu = .{},
    auto_copy_preference: *preferences.Toggle,
    paste_preference: *preferences.Toggle,
    busy_preference: *preferences.Toggle,
    lantern_preference: *preferences.Toggle,
    colors_preference: *preferences.Colors,
    applied_scheme: paint.Scheme = .system,
    busy: busy.State = .{},
    lantern: lantern.State = .{},
    rows: i32 = 0,
    cols: i32 = 0,
    metrics: paint.Metrics = .{},
    measured_density: f64 = 0,
    measured_size: f32 = 0,
    /// Points added to the UI text size. Ctrl+0 clears it.
    font_delta: f32 = 0,
    font_path: ?[]const u8 = null,
    /// Scrollback search (Ctrl+Shift+F). The query is kept while the bar is closed.
    find_open: bool = false,
    find_trace_phase: ?f32 = null,
    /// The kitty keyboard protocol's key state (`kitty_keys.zig`).
    kitty: kitty_keys.State = .{},
    /// Keyboard link hints (Ctrl+Shift+O, `hints.zig`).
    hints: hints.State = .{},
    find_query: Editor = .{},
    find_dragging: bool = false,
    /// A primary press consumed by Find owns its release even after interruption.
    find_primary_down: bool = false,
    find_span: ?search.Span = null,
    find_index: u32 = 0,
    find_total: u32 = 0,
    find_stale: bool = false,
    find_choice: search.Choice = .keep,
    find_scratch: search.Scratch = .{},
    find_hover: ?FindTarget = null,
    /// A clipboard paste requested for the query, including one that arrives
    /// after the bar has closed (that one is dropped, not typed into the PTY).
    find_paste: bool = false,
    find_paste_owner: ?@import("find.zig").PasteOwner = null,
    reported_focus: bool = false,
    caret: ui.input.Caret = .{},
    caret_origin: ?CaretOrigin = null,
    /// What changed since the last frame beyond the engine's rows (`frameDamage`).
    damage: Region = .whole,
    /// The caret position for the frame being painted, and the box the
    /// caret covered in the last one.
    frame_caret: ?paint.CursorPosition = null,
    painted_caret: ?Rect = null,
    painted_selection: ?model.Selection = null,
    painted_message: ?[*]const u8 = null,
    /// Input-method composition at the cursor (`ime.zig`), and the cell it
    /// was last painted from.
    preedit: std.ArrayList(u8) = .empty,
    composition_generation: u64 = 0,
    preedit_caret: ?[2]usize = null,
    preedit_changed: bool = false,
    painted_preedit: ?[2]c_int = null,
    clipboard: std.ArrayList(u8) = .empty,
    bell_pending: bool = false,
    osc52_copy: bool = false,
    osc52: osc52.Copy = .{},
    paste_tab: ?u32 = null,
    drop_revision: u64 = 0,
    repeat_tab: ?u32 = null,
    selection_drag: selection_input.Drag = .{},
    primary_copy_requested: bool = false,
    primary_paste_requested: bool = false,
    primary_paste_tab: ?u32 = null,
    mouse_buttons: u8 = 0,
    mouse_x: f64 = -1,
    mouse_y: f64 = -1,
    pointer_hover: bool = false,
    wheel: f64 = 0,
    pub const FindTarget = enum { prev, next, close, field };
    pub const Command = ?[*:null]const ?[*:0]const u8;
    pub const poll_slots = sessions.poll_slots;

    const CaretOrigin = struct {
        line: i64,
        row: c_int,
        shape: c_int,
        alternate: bool,

        fn follows(next: CaretOrigin, previous: CaretOrigin) bool {
            if (previous.alternate or next.alternate or previous.shape != next.shape) return false;
            // A newline at the bottom advances scrollback, keeping the same screen row.
            return (next.line == previous.line and next.row == previous.row + 1) or
                (next.line == previous.line + 1 and next.row == previous.row);
        }
    };

    pub fn deinit(self: *App) void {
        for (self.tabs.items) |tab| tab.deinit();
        self.tabs.deinit(gpa);
        if (self.initial_directory) |path| gpa.free(path);
        self.clipboard.deinit(gpa);
        self.osc52.deinit();
        self.preedit.deinit(gpa);
        self.find_query.deinit(gpa);
        self.find_scratch.deinit(gpa);
        self.children.deinit(gpa);
        self.kitty.deinit();
        self.hints.deinit();
    }

    pub const requestClose = sessions.requestClose;
    pub const pollFds = sessions.pollFds;
    pub const pollReady = sessions.pollReady;
    pub const timeoutMs = sessions.timeoutMs;
    pub const current = sessions.current;
    pub const inputTab = sessions.inputTab;
    pub const newTab = sessions.newTab;
    pub const takeNewWindow = sessions.takeNewWindow;
    pub const selectTab = sessions.selectTab;
    pub const closeTab = sessions.closeTab;
    pub const canTransferTab = sessions.canTransferTab;
    pub const transferTab = sessions.transferTab;

    pub fn initDetached(self: *const App) App {
        return .{
            .w = self.w,
            .h = self.h,
            .directory = self.directory,
            .io = self.io,
            .environ = self.environ,
            .started = true,
            .terminal_opacity = self.terminal_opacity,
            .auto_copy_preference = self.auto_copy_preference,
            .paste_preference = self.paste_preference,
            .busy_preference = self.busy_preference,
            .lantern_preference = self.lantern_preference,
            .colors_preference = self.colors_preference,
            .applied_scheme = self.applied_scheme,
            .font_delta = self.font_delta,
            .font_path = self.font_path,
            .osc52_copy = self.osc52_copy,
        };
    }

    pub const titlebarTabHandler = controls.titlebarTabHandler;
    pub const publishTitlebarTabs = controls.publishTitlebarTabs;
    pub const damageStrip = controls.damageStrip;
    pub const headerTabList = controls.tabList;
    pub const headerSelectedId = controls.selectedId;
    pub const headerAction = controls.headerAction;

    pub fn takeHeaderDamage(self: *App) bool {
        const dirty = self.header_dirty;
        self.header_dirty = false;
        return dirty;
    }

    pub fn getTitle(self: *App) [*:0]const u8 {
        return self.title orelse if (self.current()) |tab| tab.name() else "RediTerm";
    }

    pub fn invalidateComposition(self: *App) void {
        self.composition_generation +%= 1;
        self.setPreedit(.{});
    }

    /// Retire input requests without changing the routing of an in-flight Find reply.
    pub fn keyboardLeave(self: *App) void {
        @import("find.zig").interrupt(self);
        self.paste_tab = null;
        self.paste_requested = false;
        self.primary_paste_tab = null;
        self.primary_paste_requested = false;
    }

    /// Release the old PTY's pointer grab and focus before changing selection.
    pub fn leaveTab(self: *App) void {
        self.invalidateComposition();
        self.cancelDrag();
        self.drop_revision +%= 1;
        self.osc52.reset();
        if (self.reported_focus) {
            if (self.current()) |tab| if (tab.session) |session| tc.ft_focus(session, false);
            self.reported_focus = false;
        }
        self.keyboardLeave();
        self.repeat_tab = null;
    }

    pub fn viewChanged(self: *App) void {
        menus.dismiss(self);
        self.wheel = 0;
        self.find_span = null;
        self.find_index = 0;
        self.find_total = 0;
        self.find_choice = .keep;
        self.find_stale = true;
        self.resetCaret();
        // Another tab's job, or none.
        self.busy = .{};
        busy.wake(self);
        self.damage = .whole;
        self.dirty = true;
    }

    pub fn setTitlebarTabs(self: *App, enabled: bool, header_width: f64) void {
        const changed = self.strip_in_titlebar != enabled or (self.header_width == 0) != (header_width == 0);
        self.header_width = header_width;
        if (!changed) return;
        self.strip_in_titlebar = enabled;
        self.cancelDrag();
        self.strip.hover = 0;
        self.header_strip.hover = 0;
        self.viewChanged();
    }

    pub fn setSuspended(self: *App, suspended: bool) void {
        self.suspended = suspended;
        if (suspended) {
            self.cancelDrag();
            menus.dismiss(self);
            self.resetCaret();
        }
        self.damage = .whole;
        self.dirty = true;
    }

    pub fn resize(self: *App, w: i32, h: i32) void {
        self.w = w;
        self.h = h;
        self.layout();
        self.damage = .whole;
        self.dirty = true;
    }

    pub fn onLoop(self: *App, _: i64) void {
        if (self.applied_scheme != self.colors_preference.scheme) self.applyColors();
    }

    fn applyColors(self: *App) void {
        self.applied_scheme = self.colors_preference.scheme;
        for (self.tabs.items) |tab| if (tab.session) |session| paint.applyScheme(session, self.applied_scheme);
        self.damage = .whole;
        self.dirty = true;
    }

    pub fn themeChanged(self: *App) void {
        self.applyColors();
        self.measured_density = 0; // The text size may have changed too.
        self.layout();
        self.damage = .whole;
    }

    /// Cell metrics for the current density and the grid that fits the
    /// window; the session starts with the first grid.
    fn layout(self: *App) void {
        const size = paint.zoomedFontSize(shell.textSize(), self.font_delta);
        if (self.measured_density != self.density or self.measured_size != size) {
            self.metrics = paint.Metrics.measureAt(@floatCast(self.density), size);
            self.measured_density = self.density;
            self.measured_size = size;
            self.resetCaret();
            self.damage = .whole;
        }
        const cols: i32 = @intFromFloat(std.math.clamp(@floor(@as(f64, @floatFromInt(self.w - 2 * pad - self.scrollbarGutter())) / self.metrics.cell_w), 2, 512));
        const rows: i32 = @intFromFloat(std.math.clamp(@floor((@as(f64, @floatFromInt(self.h - pad)) - self.gridTop()) / self.metrics.cell_h), 1, 512));
        if (rows != self.rows or cols != self.cols) {
            if (cols != self.cols) self.selection_drag.cancel();
            self.rows = rows;
            self.cols = cols;
            for (self.tabs.items) |*tab| tab.resize(rows, cols);
            if (self.find_open) self.find_stale = true;
            self.resetCaret();
            self.dirty = true;
        }
        if (!self.started) {
            self.started = true;
            self.terminal_opacity = @import("app_kit").settings.terminalOpacity();
            sessions.add(self, self.command, self.hold, self.title);
        }
        for (self.tabs.items) |tab| if (tab.session) |session| self.metrics.reportCellPixels(session, self.density);
    }

    /// `direction` is +1, −1, or 0 (back to the UI text size). One point per step.
    pub fn adjustFont(self: *App, direction: i8) void {
        const step: f32 = switch (direction) {
            1 => paint.font_zoom_step,
            -1 => -paint.font_zoom_step,
            else => 0,
        };
        const next = paint.zoomDelta(shell.textSize(), self.font_delta, step);
        if (next != self.font_delta) {
            self.font_delta = next;
            self.layout();
            self.damage = .whole;
            self.dirty = true;
        } else if (direction != 0) return;
        // Ctrl+0 also resets the saved default if another window changed it.
        if (self.font_path) |file| preferences.saveFont(self.io, file, next) catch |err| {
            std.log.warn("could not save terminal font preference: {s}", .{@errorName(err)});
        };
    }

    pub fn gridTop(self: *const App) f64 {
        return controls.inset(self) + pad;
    }

    fn resetCaret(self: *App) void {
        self.caret_origin = null;
        self.animating = false;
    }

    fn caretPosition(self: *App, session: *tc.FT) ?paint.CursorPosition {
        const target = if (self.focused) paint.Cursor.get(session) else null;
        const cursor = target orelse {
            self.resetCaret();
            return null;
        };
        const origin: CaretOrigin = .{
            .line = tc.ft_line(session),
            .row = cursor.row,
            .shape = cursor.shape,
            .alternate = tc.ft_alternate(session),
        };
        const now = nowMs();
        const x: f32 = @floatCast(@as(f64, @floatFromInt(cursor.col)) * self.metrics.cell_w);
        const y: f32 = @floatCast(@as(f64, @floatFromInt(cursor.row)) * self.metrics.cell_h);
        const motion_ms: i64 = ui.input.caret_config.motion_ms;
        if (!std.meta.eql(self.caret_origin, @as(?CaretOrigin, origin))) {
            const from_x = self.caret.offset(now);
            const from_y = self.caret.y.value(now);
            const newline = if (self.caret_origin) |previous| origin.follows(previous) else false;
            if (newline and motion_ms > 0 and (x != from_x or y != from_y) and @abs(y - from_y) <= ui.input.caret_snap_distance) {
                const duration = motion_ms + @divTrunc(motion_ms, 2);
                self.caret.x = .initDuration(from_x, x, now, duration, .out_cubic);
                self.caret.y = .initDuration(from_y, y, now, duration, .out_cubic);
                self.caret.last_move_ms = now;
            } else {
                self.caret.snap = true;
                self.caret.y.cancel(y);
            }
            self.caret_origin = origin;
        }
        if (self.caret.y.settled(now)) {
            self.caret.track(now, x);
        } else if (self.caret.x.to != x) {
            // A prompt can arrive during the glide. Both axes still land together.
            const elapsed: i64 = @intFromFloat(self.caret.y.elapsedEffective(now));
            self.caret.x = .initDuration(self.caret.offset(now), x, now, self.caret.y.settle_ms - elapsed, .out_cubic);
        }
        const moving = self.caret.moving(now);
        self.animating = moving;
        return if (moving) .{ .x = self.caret.offset(now), .y = self.caret.y.value(now) } else null;
    }

    pub const translateKeysym = @import("input.zig").translateKeysym;
    pub const handleKey = @import("input.zig").handleKey;
    pub const keyEvent = kitty_keys.keyEvent;
    pub const keyRepeats = @import("input.zig").keyRepeats;
    pub const handleMotion = @import("input.zig").handleMotion;
    pub const handleButton = @import("input.zig").handleButton;
    pub const handleAxis = @import("input.zig").handleAxis;
    pub const cancelDrag = @import("input.zig").cancelDrag;
    pub const refreshFind = @import("find.zig").refresh;
    pub const renderFind = @import("find.zig").render;
    pub const findDamageRect = @import("find.zig").damageRect;
    pub const composition = @import("ime.zig").composition;
    pub const commitComposition = @import("ime.zig").commitComposition;
    pub const setPreedit = @import("ime.zig").setPreedit;

    pub fn cursorName(self: *App) [*:0]const u8 {
        if (self.close_dialog.target != null or self.menu.isOpen() or self.mouse_y < controls.inset(self) or self.overScrollbar()) return "default";
        if (@import("find.zig").cursor(self)) |name| return name;
        var buffer: [links.buffer_size]u8 = undefined;
        return if (self.ctrl and self.linkAt(&buffer) != null) "pointer" else "text";
    }

    pub fn linkAt(self: *App, buffer: *[links.buffer_size]u8) ?[]const u8 {
        if (!self.pointer_hover or self.mouse_y < self.gridTop() or
            self.mouse_x < pad or self.mouse_x >= @as(f64, @floatFromInt(self.w - pad - self.scrollbarGutter()))) return null;
        const tab = self.inputTab() orelse return null;
        const session = tab.session orelse return null;
        if ((!self.shift and tc.ft_running(session) and tc.ft_mouse_mode(session) != 0) or self.mouse_y >= self.gridTop() + self.selectionGrid().height) return null;
        return links.at(session, self.pointAt(session, self.mouse_x, self.mouse_y), buffer);
    }

    pub fn openLink(self: *App, uri: []const u8) void {
        links.launch(gpa, self.io, self.directory, links.scopes(self.environ), &self.children, uri) catch |err| {
            std.log.warn("could not open terminal link: {s}", .{@errorName(err)});
        };
    }

    pub fn scrollbarGutter(self: *const App) i32 {
        _ = self;
        return @intFromFloat(scrollbar.gutter(ui.theme.global.scrollbar_width));
    }

    fn scrollbarTrack(self: *const App) scrollbar.Rect {
        return .{
            .x = @floatFromInt(self.w - pad - self.scrollbarGutter()),
            .y = @floatCast(self.gridTop()),
            .w = @floatFromInt(self.scrollbarGutter()),
            .h = @floatCast(self.selectionGrid().height),
        };
    }

    pub fn scrollbarGeometry(self: *const App, session: *tc.FT) ?scrollbar.Geometry {
        return history_bar.geometry(session, self.scrollbarTrack());
    }

    pub fn overScrollbar(self: *App) bool {
        const tab = self.inputTab() orelse return false;
        const session = tab.session orelse return false;
        const bar = self.scrollbarGeometry(session) orelse return false;
        return bar.overTrack(@floatCast(self.mouse_x), @floatCast(self.mouse_y));
    }

    pub fn stepScrollbar(self: *App, now: i64) void {
        const tab = self.current() orelse return;
        const session = tab.session orelse return;
        const geometry = self.scrollbarGeometry(session);
        const history = if (geometry == null) 0 else tc.ft_history(session);
        const offset = tc.ft_offset(session);
        const hovered = if (geometry) |bar| self.pointer_hover and !self.menu.isOpen() and bar.overThumb(@floatCast(self.mouse_x), @floatCast(self.mouse_y)) else false;
        const visual = self.scrollbar_appearance.step(now, offset != self.scrollbar_offset, hovered, self.scrollbar_drag.active, geometry != null);
        if (visual or offset != self.scrollbar_offset or history != self.scrollbar_history) {
            const track = self.scrollbarTrack();
            self.damage.add(Rect.around(track.x, track.y - 2, track.w + pad, track.h + 4));
            self.dirty = true;
        }
        self.scrollbar_offset = offset;
        self.scrollbar_history = history;
    }

    pub fn copySelection(self: *App) void {
        const bytes = self.primarySelectionText(gpa) catch return;
        defer gpa.free(bytes);
        self.copyText(bytes);
    }

    pub fn copyText(self: *App, bytes: []const u8) void {
        if (bytes.len == 0) return;
        self.clipboard.ensureTotalCapacity(gpa, bytes.len) catch return;
        self.clipboard.clearRetainingCapacity();
        self.clipboard.appendSliceAssumeCapacity(bytes);
        self.clipboard_revision +%= 1;
    }

    pub fn requestPaste(self: *App) void {
        const tab = self.inputTab() orelse return;
        if (!tc.ft_running(tab.session orelse return)) return;
        self.find_paste = false;
        self.find_paste_owner = null;
        self.paste_tab = tab.id;
        self.paste_requested = true;
    }
    pub fn clipboardText(self: *App) []const u8 {
        return self.clipboard.items;
    }
    pub fn takeBell(self: *App) bool {
        const pending = self.bell_pending;
        self.bell_pending = false;
        return pending;
    }
    pub fn primarySelectionText(self: *App, allocator: std.mem.Allocator) ![]u8 {
        const tab = self.inputTab() orelse return &.{};
        const session = tab.session orelse return &.{};
        const selection = tab.selection orelse return &.{};
        return paint.selectionText(allocator, session, selection);
    }
    pub fn pasteText(self: *App, bytes: []const u8) void {
        if (self.find_paste) {
            self.find_paste = false;
            self.paste_tab = null;
            if (@import("find.zig").consumePaste(self)) @import("find.zig").pasteQuery(self, bytes);
            return;
        }
        const target = self.paste_tab;
        self.paste_tab = null;
        _ = self.pasteIntoTab(target, bytes);
    }
    pub fn pastePrimary(self: *App, bytes: []const u8) void {
        const target = self.primary_paste_tab;
        self.primary_paste_tab = null;
        if (self.focused) _ = self.pasteIntoTab(target, bytes);
    }
    fn pasteIntoTab(self: *App, target: ?u32, bytes: []const u8) bool {
        const tab = self.inputTab() orelse return false;
        if (tab.id != target) return false;
        const session = tab.session orelse return false;
        if (!tc.ft_running(session)) return false;
        // Bracketed paste; control bytes and ESC are dropped by the engine.
        const accepted = tc.ft_paste(session, bytes.ptr, bytes.len);
        busy.input(self);
        self.selection_drag.cancel();
        tab.selection = null;
        self.dirty = true;
        return accepted;
    }

    fn dropTab(self: *App) ?*sessions.Tab {
        if (self.closed or self.closing or self.suspended or self.menu.isOpen()) return null;
        const tab = self.inputTab() orelse return null;
        if (!tc.ft_running(tab.session orelse return null)) return null;
        return tab;
    }

    pub fn fileDropTarget(self: *App, x: f64, y: f64) ?u64 {
        if (x < 0 or y < 0 or x >= @as(f64, @floatFromInt(self.w)) or y >= @as(f64, @floatFromInt(self.h))) return null;
        _ = self.dropTab() orelse return null;
        return self.drop_revision;
    }

    pub fn receiveFileDrop(self: *App, token: u64, data: []const u8) bool {
        if (token != self.drop_revision) return false;
        const tab = self.dropTab() orelse return false;
        const decoded = @import("../files/clipboard.zig").decodeUris(gpa, data) catch return false;
        defer decoded.deinit(gpa);
        if (decoded.paths.len == 0) return false;
        const quoted = @import("../files/terminal/paths.zig").quotePaths(gpa, decoded.paths) catch return false;
        defer gpa.free(quoted);
        return self.pasteIntoTab(tab.id, quoted);
    }

    pub fn reportTerminalFocus(self: *App) void {
        const tab = self.current() orelse return;
        const session = tab.session orelse return;
        const focus = self.focused and self.inputTab() != null;
        // A completion in the selected tab of an unfocused window remains
        // pending until the user returns to that window.
        if (focus and tab.completion_attention) {
            tab.completion_attention = false;
            tab.completion_result = .none;
            self.dirty = true;
            self.damageStrip();
        }
        if (focus == self.reported_focus) return;
        self.reported_focus = focus;
        tc.ft_focus(session, focus);
    }

    pub fn holdFrame(self: *App) bool {
        const tab = self.current() orelse return false;
        return tc.ft_sync_deadline(tab.session orelse return false) != 0;
    }

    /// The rows the engine changed, the caret's old and new boxes and a
    /// changed selection; the frame repaints only those. Lays out first, so a
    /// new grid size is in it.
    pub fn frameDamage(self: *App) Region {
        // Before the copy below, and after the caret overwrites `animating`.
        const menu_live = menus.step(self);
        defer if (menu_live) {
            self.animating = true;
        };
        self.layout();
        hints.check(self);
        var region = self.damage;
        // Labels sit over any rows; while they show every frame is whole.
        if (self.hints.active) region = .whole;
        self.damage = .{};
        if (self.find_open) {
            const before_span = self.find_span;
            const before_index = self.find_index;
            const before_total = self.find_total;
            if (self.find_stale) self.refreshFind();
            if (!std.meta.eql(before_span, self.find_span) or before_index != self.find_index or before_total != self.find_total)
                region = .whole;
        }
        const message_ptr: ?[*]const u8 = if (self.message()) |text| text.ptr else null;
        if (message_ptr != self.painted_message) region = .whole;
        self.painted_message = message_ptr;
        const tab = self.current() orelse return self.withFindBar(region);
        const session = tab.session orelse {
            self.frame_caret = null;
            return self.withFindBar(region);
        };
        tc.ft_sync_presented(session);
        var rows: [512]u8 = undefined;
        const count: usize = @intCast(std.math.clamp(tc.ft_rows(session), 0, rows.len));
        if (tc.ft_take_damage(session, &rows, @intCast(count))) region = .whole;
        var row: usize = 0;
        while (row < count) {
            if (rows[row] == 0) {
                row += 1;
                continue;
            }
            const first = row;
            while (row < count and rows[row] != 0) row += 1;
            region.add(self.rowsRect(@intCast(first), @intCast(row)));
        }
        if (!std.meta.eql(tab.selection, self.painted_selection)) {
            if (self.painted_selection) |old| if (self.selectionRect(session, old)) |area| region.add(area);
            if (tab.selection) |new| if (self.selectionRect(session, new)) |area| region.add(area);
            self.painted_selection = tab.selection;
        }
        busy.framed(self, session);
        // Where the caret was and where it is now; a glide repaints just these.
        self.frame_caret = self.caretPosition(session);
        const caret = self.caretRect(session);
        if (self.painted_caret) |previous_caret| region.add(previous_caret);
        if (caret) |next_caret| region.add(next_caret);
        self.painted_caret = caret;
        @import("lantern.zig").framed(self, session, tab.id, &region);
        // The preedit stays on the cursor's row, inside the grid.
        const preedit = if (self.preedit.items.len > 0 and self.focused) paint.preeditCell(session) else null;
        if (self.preedit_changed or !std.meta.eql(preedit, self.painted_preedit)) {
            if (self.painted_preedit) |cell| region.add(self.rowsRect(cell[0], cell[0] + 1));
            if (preedit) |cell| region.add(self.rowsRect(cell[0], cell[0] + 1));
            self.painted_preedit = preedit;
            self.preedit_changed = false;
        }
        return self.withFindBar(region);
    }

    fn withFindBar(self: *const App, region: Region) Region {
        var out = region;
        if (self.find_open) if (self.findDamageRect()) |bar| out.add(bar);
        return out;
    }

    /// Full-width band over grid rows [first, end), in content coordinates.
    fn rowsRect(self: *const App, first: i32, end: i32) Rect {
        const cell_h = self.metrics.cell_h;
        const top = self.gridTop() + @as(f64, @floatFromInt(first)) * cell_h;
        return .around(0, top, @floatFromInt(self.w), @as(f64, @floatFromInt(end - first)) * cell_h);
    }

    fn selectionRect(self: *const App, session: *tc.FT, selection: model.Selection) ?Rect {
        const ends = selection.ordered();
        const view_top = tc.ft_line(session) - tc.ft_offset(session);
        const rows: i64 = tc.ft_rows(session);
        const first = std.math.clamp(ends[0].line - view_top, 0, rows);
        const last = std.math.clamp(ends[1].line - view_top + 1, 0, rows);
        if (last <= first) return null;
        return self.rowsRect(@intCast(first), @intCast(last));
    }

    /// The box `paint.paintCursor` draws the caret in this frame.
    fn caretRect(self: *const App, session: *tc.FT) ?Rect {
        const cursor = paint.Cursor.get(session) orelse return null;
        const metrics = self.metrics;
        const rest = cursor.rest(metrics);
        const position = if (self.focused) self.frame_caret orelse rest else rest;
        return .around(pad + position.x, self.gridTop() + position.y, metrics.cell_w, metrics.cell_h);
    }

    fn message(self: *App) ?[]const u8 {
        const tab = self.current() orelse return self.failure;
        if (tab.failure) |text| return text;
        const session = tab.session orelse return null;
        return if (tc.ft_error(session)) |text| std.mem.span(text) else null;
    }

    pub fn render(self: *App, cr: *c.cairo_t) void {
        self.reportTerminalFocus();
        const tab = self.current();
        const colors = self.applied_scheme.colors();
        var background = colors.background;
        if (self.terminal_opacity) |alpha| background[3] = alpha;
        // Replace pixels inside the damage clip so reused buffers keep the same alpha.
        shell.setSource(cr, background);
        shell.pixelRect(cr, 0, 0, @floatFromInt(self.w), @floatFromInt(self.h));
        c.cairo_set_operator(cr, c.CAIRO_OPERATOR_SOURCE);
        c.cairo_fill(cr);
        c.cairo_set_operator(cr, c.CAIRO_OPERATOR_OVER);
        if (tab) |active| if (active.session) |session| {
            const metrics = self.metrics;
            paint.paintCells(cr, session, .{
                .x = pad,
                .y = self.gridTop(),
                .w = @as(f64, @floatFromInt(tc.ft_cols(session))) * metrics.cell_w,
                .h = @as(f64, @floatFromInt(tc.ft_rows(session))) * metrics.cell_h,
                .metrics = metrics,
                .selection = active.selection,
                .focused = self.focused,
                .hollow_cursor = true,
                .transparent_default_bg = self.terminal_opacity != null,
                .background_alpha = self.terminal_opacity orelse 1,
                .scheme = self.applied_scheme,
                .cursor_position = self.frame_caret,
                .busy = self.busy.phase,
                .lantern = &self.lantern,
                .preedit = self.preedit.items,
                .preedit_caret = self.preedit_caret,
                .find_query = if (self.find_open) self.find_query.text.items else "",
                .find_current = if (self.find_open) self.find_span else null,
                .find_scratch = if (self.find_open and self.find_query.text.items.len > 0) &self.find_scratch else null,
            });
            if (self.scrollbarGeometry(session)) |bar|
                shell.drawScrollbar(cr, scrollbar.look(bar, self.scrollbar_appearance, ui.theme.global.scrollbar_width, ui.theme.shellPalette()));
        };
        hints.paint(self, cr);
        self.renderFind(cr);
        if (self.message()) |text| {
            shell.setSource(cr, colors.foreground);
            shell.drawText(cr, text, pad + 8, self.gridTop() + 8 + shell.textSize(), shell.textSize(), true);
        }
        controls.render(self, cr);
        menus.render(self, cr);
        self.close_dialog.render(self, cr);
    }

    pub fn selectionGrid(self: *const App) selection_input.Grid {
        return .{
            .x = pad,
            .y = self.gridTop(),
            .cell_w = self.metrics.cell_w,
            .cell_h = self.metrics.cell_h,
            .height = @as(f64, @floatFromInt(self.rows)) * self.metrics.cell_h,
        };
    }

    pub fn pointAt(self: *const App, session: *tc.FT, x: f64, y: f64) model.Point {
        return self.selectionGrid().point(session, x, y);
    }
};
