//! RediWM Theme Editor: edits the `[theme]` tokens of a theme pack, in the
//! manner of Windows 95's Appearance dialog, and saves packs RediWM reads.
//!
//!   scheme row   pack picker · Save · Save As… · Delete · Undo · Redo · Preview session
//!   tabs         Material (flat or neumorphic, the light, finishing)
//!                Item (one group's key tokens, More… for the rest)
//!                All tokens (searchable) · TOML (the pack text, editable)
//!   right        the widget factory's page for what is being edited, drawn
//!                with the draft
//!
//! The editor's own controls use the user's theme; only the preview pane and
//! the nested preview session show the draft. System and built-in packs open
//! as a copy: saving one asks for a new name (Save As). Saving writes only
//! `$XDG_DATA_HOME/rediwm/themes/<id>/`.
const std = @import("std");
const ui = @import("ui");
const i18n = @import("i18n");
const c = @import("c_gfx");
const theme_pack = @import("config").theme_pack;
const cairo = ui.cairo;
const theme = ui.theme;
const catalogue = ui.theme_catalogue;
const W = ui.layout.Widget;
const tr = i18n.tr;
const Draft = @import("draft.zig").Draft;
const Panel = @import("panel.zig").Panel;
const packs = @import("packs.zig");
const material = @import("material.zig");
const items = @import("items.zig");
const toml_view = @import("toml_view.zig");
const preview_session = @import("preview_session.zig");
const pages = @import("../widget_factory/pages.zig");
const gallery = @import("../widget_factory/gallery.zig");
const app_model = @import("app_model.zig");
const app_view = @import("app_view.zig");
const app_input = @import("app_input.zig");
const app_picker = @import("app_picker.zig");
pub const a = std.heap.c_allocator;

pub const bar_height: f32 = 56;
pub const tabs_height: f32 = 48;
pub const prompt_height: f32 = 48;
pub const margin: f32 = 20;
pub const panel_share: f32 = 0.5;
/// Slider drags and typing reach the preview session at most this often.
pub const preview_delay_ms: i64 = 120;

pub const Tab = enum { material, item, all, toml };

pub const Prompt = enum { none, save_as, delete, discard, close };

/// Callback ids of the editor's own widgets.
pub const Action = enum(usize) {
    scheme,
    save,
    save_as,
    delete,
    undo,
    redo,
    preview,
    tab,
    item,
    more,
    style,
    derive,
    search,
    prompt_name,
    prompt_confirm,
    prompt_cancel,
    toml_apply,
    toml_revert,
};

pub const App = struct {
    w: i32 = 1320,
    h: i32 = 860,
    scale: i32 = 1,
    density: f64 = 1,
    dirty: bool = true,
    closed: bool = false,
    suspended: bool = false,
    focused: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    shift: bool = false,
    animating: bool = false,
    /// The clipboard: Ctrl+C in the TOML tab copies the whole pack text.
    clipboard_revision: u64 = 0,
    paste_requested: bool = false,
    /// The open colour picker (`app_picker.zig`), if any.
    picker: ?app_picker.Pick = null,
    /// The picker's hex field: a shared text field in `Layout.hex`, its own
    /// dispatcher, and the arena its text grows in (reset on open).
    picker_field: W = .{ .kind = .container },
    picker_input: ui.input.Dispatcher = .{},
    picker_arena: std.heap.ArenaAllocator = .init(a),
    /// The light dial (Material tab) is being turned.
    dial_drag: bool = false,
    px: f32 = -1,
    py: f32 = -1,

    io: std.Io,
    env: std.process.Environ,
    config_path: []const u8 = "",
    exe_dir: []const u8 = "",

    /// Owns the pack list and the opened pack's strings until the next
    /// reload; draft strings live in the draft.
    packs_arena: std.heap.ArenaAllocator = .init(a),
    list: []theme_pack.Pack = &.{},
    labels: []const []const u8 = &.{},
    /// The pack the draft came from.
    selected: usize = 0,
    source: ?packs.Source = null,
    draft: Draft,
    /// The draft revision last saved (or opened).
    saved_revision: u64 = 0,

    tab: Tab = .material,
    item: catalogue.Group = .palette,
    more: bool = false,
    search: std.ArrayList(u8) = .empty,
    panel: Panel,
    /// What the panel's rows were built for, to keep the scroll across a rebuild.
    panel_tab: ?Tab = null,
    panel_item: ?catalogue.Group = null,
    /// Set by callbacks; applied once dispatch returns.
    rebuild_panel: bool = true,
    rebuild_chrome: bool = true,

    /// The scheme row, tabs and prompt: rebuilt when their state changes.
    chrome_arena: std.heap.ArenaAllocator = .init(a),
    chrome_widgets: std.ArrayList(W) = .empty,
    chrome_boxes: std.ArrayList(gallery.Box) = .empty,
    chrome_root: W = .{ .kind = .container },
    chrome: ui.input.Dispatcher = .{},
    chrome_signature: u64 = 0,
    prompt: Prompt = .none,
    prompt_name: std.ArrayList(u8) = .empty,
    pending_scheme: ?usize = null,
    status: std.ArrayList(u8) = .empty,
    status_error: bool = false,

    toml: toml_view.View,
    toml_revision: u64 = std.math.maxInt(u64),

    preview_arena: std.heap.ArenaAllocator = .init(a),
    preview_page: ?*gallery.Page = null,
    preview_id: ?pages.Id = null,
    preview_revision: u64 = std.math.maxInt(u64),
    preview_input: ui.input.Dispatcher = .{},
    preview_scroll: f32 = 0,

    session: preview_session.Session,
    /// When the session gets the draft next (monotonic ms), or null.
    session_due: ?i64 = null,
    session_revision: u64 = 0,

    pub fn init(io: std.Io, env: std.process.Environ) App {
        var app: App = .{
            .io = io,
            .env = env,
            .draft = Draft.init(a),
            .panel = undefined,
            .toml = .{ .gpa = a },
            .session = .{ .gpa = a, .io = io },
        };
        app.config_path = @import("config").path.resolvePath(env, a) catch "";
        app.exe_dir = std.process.executableDirPathAlloc(io, a) catch "";
        return app;
    }

    /// Call once the App sits where it stays (the panel points at its draft).
    pub fn start(self: *App, open_id: ?[]const u8) void {
        self.panel = Panel.init(a, &self.draft);
        self.reloadPacks();
        const wanted = open_id orelse packs.activeBase(self.packs_arena.allocator(), self.io, self.config_path) orelse "rediwm-dark";
        self.open(self.indexOf(wanted) orelse 0);
    }

    pub fn deinit(self: *App) void {
        self.session.stop();
        self.chrome.reset();
        self.preview_input.reset();
        self.picker_input.reset();
        self.picker_arena.deinit();
        self.panel.deinit();
        self.draft.deinit();
        self.toml.deinit();
        self.search.deinit(a);
        self.prompt_name.deinit(a);
        self.status.deinit(a);
        self.chrome_widgets.deinit(a);
        self.chrome_boxes.deinit(a);
        self.chrome_arena.deinit();
        self.preview_arena.deinit();
        self.packs_arena.deinit();
        if (self.config_path.len > 0) a.free(self.config_path);
        if (self.exe_dir.len > 0) a.free(self.exe_dir);
    }

    // ---- Window host contract

    pub fn getTitle(self: *App) [*:0]const u8 {
        _ = self;
        return i18n.trZ("Theme Editor");
    }
    /// Closing with unsaved changes asks first.
    pub fn requestClose(self: *App) void {
        if (self.unsaved() and self.prompt != .close) {
            self.openPrompt(.close);
            self.dirty = true;
            return;
        }
        self.closed = true;
    }
    pub fn setSuspended(self: *App, suspended: bool) void {
        self.suspended = suspended;
        if (suspended) self.cancelDrag();
        self.dirty = true;
    }
    /// The user's own theme changed: the editor's controls follow it.
    pub fn themeChanged(self: *App) void {
        self.rebuild_panel = true;
        self.rebuild_chrome = true;
        self.dirty = true;
    }
    pub fn resize(self: *App, width: i32, height: i32) void {
        self.w = width;
        self.h = height;
        self.dirty = true;
    }

    pub fn keyRepeats(self: *App, sym: u32, text: []const u8) bool {
        if (self.ctrl or self.alt) return false;
        return sym == c.XKB_KEY_BackSpace or sym == c.XKB_KEY_Delete or sym == c.XKB_KEY_Left or sym == c.XKB_KEY_Right or
            sym == c.XKB_KEY_Up or sym == c.XKB_KEY_Down or text.len > 0;
    }

    // The preview session's exit and readiness, and its debounced updates.

    pub fn pollFds(self: *App, fds: []c.struct_pollfd) usize {
        const fd = self.session.exitFd() orelse return 0;
        if (fds.len == 0) return 0;
        fds[0] = .{ .fd = fd, .events = c.POLLIN, .revents = 0 };
        return 1;
    }

    pub fn pollReady(self: *App, _: []const c.struct_pollfd) void {
        self.checkSession();
    }

    pub fn timeoutMs(self: *App, now: i64) ?i64 {
        var next: ?i64 = null;
        if (self.session_due) |due| next = @max(0, due - now);
        // Wait for the socket a quarter second at a time.
        if (self.session.running() and !self.session.ready) next = @min(next orelse 250, 250);
        return next;
    }

    pub fn onLoop(self: *App, now: i64) void {
        self.checkSession();
        if (self.session_due) |due| if (now >= due) self.sendSession();
        var active = false;
        if (ui.widgets.scroll_container.stepGlides(&self.panel.root, now, 1)) active = true;
        if (ui.widgets.scroll_container.stepBars(&self.panel.root, now).active) active = true;
        for ([_]*ui.input.Dispatcher{ &self.chrome, &self.panel.dispatcher, &self.picker_input }) |dispatcher| {
            if (dispatcher.focused != null and dispatcher.caret.animating(now)) active = true;
        }
        if (active) self.dirty = true;
        self.animating = active;
    }

    /// Ctrl+C in the TOML tab: the selection, or the whole pack.
    pub fn clipboardText(self: *App) []const u8 {
        const selected = self.toml.selectedText();
        return if (selected.len > 0) selected else self.toml.text.items;
    }

    pub fn pasteText(self: *App, bytes: []const u8) void {
        if (self.tab == .toml and self.toml.focused) {
            self.toml.insert(bytes);
            self.rebuild_chrome = true;
            self.dirty = true;
        }
    }

    // Packs, prompts, edits and the preview session (app_model.zig).
    pub const reloadPacks = app_model.reloadPacks;
    pub const indexOf = app_model.indexOf;
    pub const open = app_model.open;
    pub const unsaved = app_model.unsaved;
    pub const packText = app_model.packText;
    pub const save = app_model.save;
    pub const saveAs = app_model.saveAs;
    pub const deletePack = app_model.deletePack;
    pub const failed = app_model.failed;
    pub const setStatus = app_model.setStatus;
    pub const openPrompt = app_model.openPrompt;
    pub const promptId = app_model.promptId;
    pub const confirmPrompt = app_model.confirmPrompt;
    pub const draftChanged = app_model.draftChanged;
    pub const showStyle = app_model.showStyle;
    pub const undo = app_model.undo;
    pub const redo = app_model.redo;
    pub const setStyle = app_model.setStyle;
    pub const deriveRelief = app_model.deriveRelief;
    pub const applyToml = app_model.applyToml;
    pub const togglePreview = app_model.togglePreview;
    pub const scheduleSession = app_model.scheduleSession;
    pub const sendSession = app_model.sendSession;
    pub const checkSession = app_model.checkSession;

    // Rows, toolbar, layout, preview and painting (app_view.zig).
    pub const buildPanel = app_view.buildPanel;
    pub const fillPanel = app_view.fillPanel;
    pub const signature = app_view.signature;
    pub const addChrome = app_view.addChrome;
    pub const buildChrome = app_view.buildChrome;
    pub const button = app_view.button;
    pub const fillChrome = app_view.fillChrome;
    pub const promptText = app_view.promptText;
    pub const top = app_view.top;
    pub const panelBox = app_view.panelBox;
    pub const previewBox = app_view.previewBox;
    pub const ensure = app_view.ensure;
    pub const layout = app_view.layout;
    pub const previewPage = app_view.previewPage;
    pub const previewTheme = app_view.previewTheme;
    pub const layoutPreview = app_view.layoutPreview;
    pub const previewContent = app_view.previewContent;
    pub const inPreview = app_view.inPreview;
    pub const inPanel = app_view.inPanel;
    pub const dialGeometry = app_view.dialGeometry;
    pub const lendDraft = app_view.lendDraft;
    pub const unlendDraft = app_view.unlendDraft;
    pub const paintDial = app_view.paintDial;
    pub const render = app_view.render;

    // Pointer, keys and widget callbacks (app_input.zig).
    pub const cancelDrag = app_input.cancelDrag;
    pub const pointerLeave = app_input.pointerLeave;
    pub const cursorName = app_input.cursorName;
    pub const handleMotion = app_input.handleMotion;
    pub const handleButton = app_input.handleButton;
    pub const chromeHit = app_input.chromeHit;
    pub const chromeListOpen = app_input.chromeListOpen;

    // The colour picker popup (app_picker.zig).
    pub const openPicker = app_picker.openPicker;
    pub const closePicker = app_picker.closePicker;
    pub const suggestions = app_picker.suggestions;
    pub const pickerButton = app_picker.pickerButton;
    pub const pickerMotion = app_picker.pickerMotion;
    pub const pickerKey = app_picker.pickerKey;
    pub const pickerFollow = app_picker.pickerFollow;
    pub const paintPicker = app_picker.paintPicker;
    pub const layoutPicker = app_picker.layoutPicker;
    pub const onDial = app_input.onDial;
    pub const turnDial = app_input.turnDial;
    pub const handleAxis = app_input.handleAxis;
    pub const afterInput = app_input.afterInput;
    pub const handleKey = app_input.handleKey;
    pub const tomlKey = app_input.tomlKey;
    pub const onClick = app_input.onClick;
    pub const onIndex = app_input.onIndex;
    pub const onText = app_input.onText;
};

test {
    _ = @import("app_tests.zig");
}
