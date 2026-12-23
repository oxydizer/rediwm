//! The start menu and the centered launcher: state, lifecycle and closing.
//! Animation, tree building, cards, presentation, keys and pointer input are in
//! `menu_*.zig` beside it; `panel.zig` re-exports it as `panel.StartMenu`.

const i18n = @import("i18n");
const std = @import("std");
const Allocator = std.mem.Allocator;
const glass = @import("../glass.zig");
const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");
const sn = @import("../node.zig");
const xkb = @import("xkbcommon");
const gpa = @import("../main.zig").gpa;
const anim = @import("ui").anim;
const geometry = @import("../geometry.zig");
const panel_buffer = @import("../panel_buffer.zig");
const panel_paint = @import("../panel_paint.zig");
const panel_present = @import("../panel_present.zig");
const scene_data = @import("../scene_data.zig");
const PanelBuffer = panel_buffer.PanelBuffer;
const Taskbar = @import("../Taskbar.zig");
const Server = @import("../Server.zig");
const Output = @import("../Output.zig");
const icon_service = @import("../icon_service.zig");
const ui = @import("ui");
const layout = ui.layout;
const Widget = layout.Widget;
const theme = ui.theme;
const clipboard = @import("../clipboard.zig");
pub const launch = @import("launch.zig");
const model_mod = @import("model.zig");
const size_mod = @import("size.zig");
const Model = model_mod.Model;
const Category = model_mod.Category;
const SearchResult = model_mod.SearchResult;
const Anim = anim.Anim;
const log = std.log.scoped(.start_menu);
const panel = @import("panel.zig");
const slide_distance = panel.slide_distance;
const State = panel.State;
const Highlights = panel.Highlights;
const row_pitch = panel.row_pitch;
const updateIcon = panel.updateIcon;
const menuPalette = panel.menuPalette;
const StartMenu = @This();

pub const Mode = enum { start, launcher, clipboard, emoji };
emoji_picker: @import("menu_emoji.zig").Picker = .{},
clipboard_picker: @import("menu_clipboard.zig").Picker = .{},
mode: Mode = .start,
/// The start menu's chosen list (`menu_start.zig`); a query shows results over it.
view: menu_start.View = .home,
/// Result indices of the tiles shown, pinned first (tree arena).
tile_indices: []usize = &.{},
/// Current app items by tile position or list position, kept in the tree arena.
view_items: []const @import("menu_view.zig").Item = &.{},
pinned_count: usize = 0,
/// The result whose tile or row shows its hover buttons.
hover_item: ?usize = null,
/// A running app opened to its windows (`menu_windows.zig`), and the window
/// ids and actions its rows stand for (tree arena).
drill: ?menu_windows.Drill = null,
drill_windows: []u64 = &.{},
drill_actions: []menu_view_windows.ActionRow = &.{},
/// Windows changed since the tree was built (`menu_windows.windowsChanged`).
windows_dirty: bool = false,
windows_signature: u64 = 0,
/// The keyboard-selected tile, pinned then recent.
card_selection: ?usize = null,
/// What each list row stands for and the result index of its icon
/// (`menu_list.zig`; tree arena).
list: []menu_list.Entry = &.{},
list_icons: []?usize = &.{},
server: *Server,
wlr_output: *wlr.Output,
buffer_node: *sn.Buffer,
glass_effect: ?*glass.Effect = null,
foreground: @import("../popup_foreground.zig").Surface = .{},
previews: @import("menu_previews.zig").Previews = .{},
preview_band_hover: ?@import("menu_preview_band.zig").Target = null,
preview_band_press: ?@import("menu_preview_band.zig").Target = null,
/// The chevron joining Start to the start button when it is not projected
/// (`menu_present.syncChevron`); created on first use.
chevron: ?*sn.Buffer = null,
chevron_box: wlr.Box = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
node_data: scene_data.SceneData = undefined,

state: State = .opening,
slide: Anim = .{},
/// Start mode grows out of the start button (`effects/laser_scene.zig`).
projector: @import("../effects/laser_scene.zig").Projector = .{},
/// Where the pointer is over the menu, in its tree's coordinates; null once
/// it leaves. Widget projection looks up its control from here each frame.
pointer_at: ?[2]f32 = null,
/// The background material behind the menu's controls (`effects/popup_material.zig`).
material: @import("../effects/material_scene.zig").Material = .{},
dirty: bool = true,
/// A wheel glide is in flight somewhere in `root` (`stepGlides`).
scroll_gliding: bool = false,
/// Scrollbar feedback still to play out (`stepBars`).
bars: ui.widgets.scroll_container.BarStep = .{},
/// Caret blink phase and glide position as of the last paint, so `tick`
/// can repaint when the caret's pixels actually change rather than on
/// every frame it happens to be blinking or gliding.
caret_shown: bool = true,
caret_offset: f32 = 0,
/// List highlight glide, in row-index units so it follows the rows through
/// scrolling and rebuilds (the tree is thrown away on every selection
/// change; these outlive it). `hl` is what the last tick sampled, which
/// the scroll container's underlay paints.
sel_pos: Anim = .{},
hover_pos: Anim = .{},
hover_alpha: Anim = .{ .property = .opacity },
hover_row: ?usize = null,
hl: Highlights = .{},
background: panel_paint.Background = .{},
panel_box: wlr.Box = .{ .x = 0, .y = 0, .width = 0, .height = 0 },

model: Model,
dispatcher: ui.input.Dispatcher = .{},
/// Caret and selection into `model.query`. The widget tree is rebuilt on
/// every keystroke, so the `Widget` that holds them is thrown away and
/// recreated mid-edit; whoever outlives the tree has to own them. (Before
/// this, `buildTree` hard-coded the caret to the end of the query, so
/// typing anywhere but the end teleported it back.)
query_cursor: usize = 0,
query_anchor: ?usize = null,

tree_arena: std.heap.ArenaAllocator,
root: Widget = undefined,
visible_icon_ids: []?u64 = &.{},

// Scroll-direction/query-change prefetch bookkeeping (step 5/6); see
// `prefetchAhead`. `prefetch_initialized` distinguishes "never ran yet"
// from a real previous scroll_offset of 0.
prefetch_results_ptr: [*]const SearchResult = undefined,
prefetch_scroll_offset: f32 = 0,
prefetch_initialized: bool = false,

pub fn create(server: *Server, wlr_output: *wlr.Output) !*StartMenu {
    return createMode(server, wlr_output, .start);
}

pub fn createMode(server: *Server, wlr_output: *wlr.Output, mode: Mode) !*StartMenu {
    const menu = try gpa.create(StartMenu);
    errdefer gpa.destroy(menu);

    const buffer_node = try server.overlay_tree.createSceneBuffer(null);
    errdefer buffer_node.node.destroy();
    buffer_node.setFilterMode(.bilinear);

    menu.* = .{
        .server = server,
        .mode = mode,
        .wlr_output = wlr_output,
        .buffer_node = buffer_node,
        .glass_effect = glass.Engine.attach(server.glass_engine, buffer_node, &buffer_node.node, .panel),
        .model = Model.init(gpa),
        .tree_arena = std.heap.ArenaAllocator.init(gpa),
    };
    menu.node_data = .{ .role = .{ .start_menu = menu } };
    scene_data.SceneData.attach(&menu.node_data, &buffer_node.node);

    try menu.prepare();
    menu.buildTree();
    menu.slide.retargetTo(anim.nowMs(), 1, anim.curveFor(.panel_slide));
    menu.syncProjector(anim.nowMs());
    menu.relayout();

    return menu;
}

/// Switching between the launcher and history must never carry a query,
/// in-flight paste, result selection or pressed widget into the other panel.
pub fn changeMode(menu: *StartMenu, mode: Mode) void {
    if (menu.mode == .clipboard or mode == .clipboard or menu.mode == .emoji or mode == .emoji) {
        clipboard.cancelFor(menu);
        @import("../Keyboard.zig").forgetShellTarget(menu.server, menu);
        menu.model.deinit();
        menu.model = Model.init(gpa);
        menu.query_cursor = 0;
        menu.query_anchor = null;
        menu.clipboard_picker = .{};
        menu.emoji_picker = .{};
        menu.hover_item = null;
        menu.card_selection = null;
        menu.drill = null;
        menu.windows_dirty = false;
        menu.view = .home;
        menu.mode = mode;
        menu.prepare() catch {};
    } else menu.mode = mode;
    menu.buildTree();
    menu.relayout();
}

fn prepare(menu: *StartMenu) !void {
    const server = menu.server;
    if (menu.mode == .emoji) return @import("menu_emoji.zig").prepare(menu);
    if (menu.mode == .clipboard) {
        menu.clipboard_picker.focus_generation = server.clipboard_history.focus_generation;
        return;
    }
    const snap = server.start_menu_catalog.retainSnapshot();
    defer snap.release();
    menu.model.history = &server.launcher_history;
    try menu.model.bindSnapshot(snap, false);
    // Nothing pinned or launched yet: start on the full list.
    if (server.launcher_history.isEmpty()) {
        menu.view = .all;
        menu_start.syncCategory(menu);
    }
}

/// Project out of the start button in start mode; the centered launcher has
/// no trigger and keeps its slide.
fn syncProjector(menu: *StartMenu, now_ms: i64) void {
    const output = @import("../Output.zig").fromWlr(menu.wlr_output) orelse return menu.projector.release();
    const bar = output.taskbar orelse return menu.projector.release();
    if (menu.mode != .start) return menu.projector.release();
    if (menu.projector.on()) {
        menu.projector.retrigger(bar.startButtonBox());
        if (menu.state == .closing) menu.projector.close(now_ms) else menu.projector.reopen(now_ms);
    } else if (menu.state != .closing) {
        _ = menu.projector.begin(output, .start, bar.startButtonBox(), now_ms);
    }
}

pub fn destroy(menu: *StartMenu) void {
    // A Ctrl+V still reading the clipboard would otherwise deliver into
    // this allocation after it is gone.
    clipboard.cancelFor(menu);
    // A menu reopened at this address must not inherit a held key.
    @import("../Keyboard.zig").forgetShellTarget(menu.server, menu);
    menu.dispatcher.reset();
    if (menu.server.input.open_start_menu == menu) {
        menu.server.input.open_start_menu = null;
    }
    menu.model.deinit();
    menu.tree_arena.deinit();
    menu.background.deinit(gpa);
    menu.projector.release();
    menu.material.release();
    menu.previews.deinit();
    menu.foreground.deinit();
    if (menu.chevron) |chevron| chevron.node.destroy();
    menu.buffer_node.node.destroy();
    PanelBuffer.drainPool();
    gpa.destroy(menu);
}

/// Both entry points share Start's surface look. Only the taskbar entry point
/// has an emitter; the centered launcher still uses its own slide.
pub fn usesStartSurfaceEffects(menu: *const StartMenu) bool {
    return @import("../effects/laser_scene.zig").enabled(menu.server, .start);
}

pub fn wantsMaterial(menu: *const StartMenu) bool {
    return menu.usesStartSurfaceEffects() and
        @import("../effects/material_scene.zig").current(menu.server) != null;
}

/// Apply live Start projection/material settings without closing the menu.
/// Release the old mesh immediately so it stops driving the frame timer.
pub fn presentationConfigChanged(menu: *StartMenu, projection_changed: bool) void {
    if (projection_changed) {
        if (!menu.server.config.compositor.start_projection or menu.mode != .start) {
            menu.projector.release();
        } else {
            menu.syncProjector(anim.nowMs());
        }
    }
    menu.material.release();
    menu.buildTree();
    menu.relayout();
    menu.requestRepaint();
}

pub fn requestWidgetRepaint(menu: *StartMenu) void {
    menu.dirty = true;
    menu.wlr_output.scheduleFrame();
}

pub fn requestRepaint(menu: *StartMenu) void {
    menu.background.invalidate();
    menu.dirty = true;
    menu.wlr_output.scheduleFrame();
}

pub fn beginClose(menu: *StartMenu) void {
    if (menu.state == .closing) return;
    menu.state = .closing;
    menu.preview_band_press = null;
    menu.previews.clear();
    menu.slide.retargetTo(anim.nowMs(), 0, anim.curveFor(.panel_slide));
    menu.syncProjector(anim.nowMs());
    menu.wlr_output.scheduleFrame();
}

/// Reverses an in-flight close. Animation only — call
/// `Output.openStartMenu` instead unless you are it, because
/// `Output.closeStartMenu` also drops `input.open_start_menu` and the
/// taskbar button's state, and this restores neither. (The control
/// center's `reopen` needs no such warning: it keeps
/// `input.open_control_center` until `destroy`.)
pub fn reopen(menu: *StartMenu) void {
    menu.state = .opening;
    menu.slide.retargetTo(anim.nowMs(), 1, anim.curveFor(.panel_slide));
    menu.syncProjector(anim.nowMs());
    menu.wlr_output.scheduleFrame();
}

pub fn finishedClosing(menu: *StartMenu, now_ms: i64) bool {
    return menu.state == .closing and menu.slide.settled(now_ms) and menu.projector.settled(now_ms);
}

const menu_start = @import("menu_start.zig");
const menu_list = @import("menu_list.zig");
const menu_windows = @import("menu_windows.zig");
const menu_view_windows = @import("menu_view_windows.zig");
pub const windowsChanged = menu_windows.windowsChanged;
pub const syncHoverItem = menu_start.syncHoverItem;
pub const clearHoverItem = menu_start.clearHoverItem;

const menu_anim = @import("menu_anim.zig");
pub const tick = menu_anim.tick;
pub const stepHighlights = menu_anim.stepHighlights;
pub const resultsScroll = menu_anim.resultsScroll;
pub const syncSelectionGlide = menu_anim.syncSelectionGlide;
pub const setHoverRow = menu_anim.setHoverRow;
pub const syncHoverRow = menu_anim.syncHoverRow;
pub const paintHighlights = menu_anim.paintHighlights;
pub const caretState = menu_anim.caretState;

const menu_tree = @import("menu_tree.zig");
pub const refreshCatalog = menu_tree.refreshCatalog;
pub const currentScrollOffset = menu_tree.currentScrollOffset;
pub const restoreScrollOffset = menu_tree.restoreScrollOffset;
pub const buildTree = menu_tree.buildTree;

// ---- Tree building ----

const menu_cards = @import("menu_cards.zig");
pub const onPinClick = menu_cards.onPinClick;
pub const onCardClick = menu_cards.onCardClick;

const menu_present = @import("menu_present.zig");
pub const wantedSize = menu_present.wantedSize;
pub const layoutWidth = menu_present.layoutWidth;
pub const relayout = menu_present.relayout;
pub const iconsReady = menu_present.iconsReady;
pub const loadVisibleIcons = menu_present.loadVisibleIcons;
pub const prefetchAhead = menu_present.prefetchAhead;
pub const paintContent = menu_present.paintContent;
pub const applyPresentation = menu_present.applyPresentation;

// ---- Interaction & Actions ----

const menu_keys = @import("menu_keys.zig");
pub const activateSelected = menu_keys.activateSelected;
pub const activateResult = menu_keys.activateResult;
pub const launchResult = menu_keys.launchResult;
pub const handleKey = menu_keys.handleKey;
pub const keyRepeats = menu_keys.keyRepeats;
pub const editKey = menu_keys.editKey;
pub const syncQueryState = menu_keys.syncQueryState;
pub const navigateResults = menu_keys.navigateResults;
pub const ensureSelectedVisible = menu_keys.ensureSelectedVisible;
pub const onQueryEdited = menu_keys.onQueryEdited;
pub const onQueryChanged = menu_keys.onQueryChanged;

// ---- Callbacks ----

const menu_pointer = @import("menu_pointer.zig");
pub const onRowClick = menu_pointer.onRowClick;
pub const onSettingsButtonClick = menu_pointer.onSettingsButtonClick;
pub const onPowerButtonClick = menu_pointer.onPowerButtonClick;
pub const pointerMotion = menu_pointer.pointerMotion;
pub const pressedApp = menu_pointer.pressedApp;
pub const cancelPress = menu_pointer.cancelPress;
pub const pointerButtonDown = menu_pointer.pointerButtonDown;
pub const pointerLeave = menu_pointer.pointerLeave;
pub const pointerButtonUp = menu_pointer.pointerButtonUp;
pub const scrollWheel = menu_pointer.scrollWheel;
pub const containsPoint = menu_pointer.containsPoint;

// ---- Pointer entry points ----
