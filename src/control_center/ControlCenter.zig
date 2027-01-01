//! The Settings window: its state, lifecycle and window plumbing. Building the
//! tree (`tree.zig`), keys (`keys.zig`), relayout (`relayout.zig`) and painting
//! (`paint.zig`) are beside it; `panel.zig` re-exports it as `panel.ControlCenter`.

const i18n = @import("i18n");
const std = @import("std");
const wl = @import("wayland").server.wl;
const gpa = @import("memory").gpa;
const anim = @import("ui").anim;
const panel_paint = @import("../panel_paint.zig");
const Server = @import("Host.zig");
const types = @import("../ipc/protocol_settings.zig");
const ui = @import("ui");
const layout = ui.layout;
const Widget = layout.Widget;
const display_section = @import("sections/display.zig");
const sound_section = @import("sections/sound.zig");
const appearance_section = @import("sections/appearance.zig");
const shortcut_section = @import("sections/shortcuts.zig");
const default_apps_section = @import("sections/default_apps.zig");
const portal_section = @import("sections/portals.zig");
const desktop_section = @import("sections/desktop.zig");
const input_section = @import("sections/input.zig");
const services_section = @import("sections/services.zig");
const printers_section = @import("sections/printers.zig");
const systemd = @import("../systemd.zig");
const users_section = @import("sections/users.zig");
const bluetooth_section = @import("sections/bluetooth.zig");
const region_section = @import("sections/region.zig");
const network_section = @import("sections/network.zig");
const log = std.log.scoped(.control_center);
const welcome_section = @import("welcome.zig");
const settings_search = @import("search.zig");
const theme = @import("ui").theme;
const Page = @import("search_index.zig").Page;
const panel = @import("panel.zig");
const default_width = panel.default_width;
const default_height = panel.default_height;
const page_labels = panel.page_labels;
const page_names = panel.page_names;
const page_descriptions = panel.page_descriptions;
const page_icons = panel.page_icons;
const max_devices = panel.max_devices;
const palette = panel.palette;
const label = panel.label;
const sectionTitle = panel.sectionTitle;
const card = panel.card;
const restyle = panel.restyle;
const bodyColor = panel.bodyColor;
const pageClicked = panel.pageClicked;
const deviceClicked = panel.deviceClicked;
const brightnessChanged = panel.brightnessChanged;
const filesSingleClickChanged = panel.filesSingleClickChanged;
const filesFoldersFirstChanged = panel.filesFoldersFirstChanged;
const filesAudioPlayerChanged = panel.filesAudioPlayerChanged;
const page_intro_capacity = 2;
const general_card_count = 10;
const display_card_count = 9;
const ControlCenter = @This();

server: *Server,
/// The display Settings opened on: the Displays page's default.
home_output: [128]u8 = undefined,
home_output_len: usize = 0,
window: Window = .{},
selected_output_name: [128]u8 = undefined,
selected_output_name_len: usize = 0,

dirty: bool = true,
/// A resize waits for the next frame, so a drag relayouts once per frame.
layout_pending: bool = false,
/// The content viewport is rebuilt in place; pointer identity alone is not enough.
content_generation: u64 = 0,
/// Scale of the painted pixels; a new window scale repaints.
painted_scale: f32 = 0,
/// The last painted body, `panel_box` at `painted_scale`.
pixels: []u32 = &.{},
pixel_stamp: panel_paint.Stamp = .{},
/// Pixels the window has not shown yet.
unshown: ui.repaint.Region = .whole,
/// A frame was asked for (`scheduleFrame`), or an animation is running.
frame_wanted: bool = true,
/// A wheel glide is in flight somewhere in `root` (`stepGlides`).
scroll_gliding: bool = false,
/// Scrollbar feedback still to play out (`stepBars`): `active` is a widening
/// or fade in flight, `deadline` the end of the hold after a scroll.
bars: ui.widgets.scroll_container.BarStep = .{},
/// Row-index positions outlive page rebuilds and follow resized rows.
nav_selection: anim.Anim = .{},
nav_selected_row: f32 = 0,
nav_hover: ui.hover_glide.Glide = .{},
reveal_nav: bool = true,
background: panel_paint.Background = .{},
/// Fires `idle_release_ms` after the last paint (`releaseIdlePixels`).
idle_timer: ?*wl.EventSource = null,
shortcut_autosave_timer: ?*wl.EventSource = null,
/// Content size.
panel_box: struct { width: i32 = 0, height: i32 = 0 } = .{},

is_welcome: bool = false,
welcome: welcome_section.State = .{},
page: Page = .general,
/// The page `root` was last built for; null until the first build, when
/// `root` is still undefined.
built_page: ?Page = null,
pending_page: ?Page = null,
refresh_pending: bool = false,
/// Configs replaced since the page was last built. The tree's strings (the
/// start logo's file name, a font family) point into their arenas, so each
/// is freed only once a rebuild has dropped those pointers (`retireConfig`).
retired_configs: std.ArrayList(@import("config").loader.Config) = .empty,
/// The same for the compositor's replaced answers (`retireState`).
retired_states: std.ArrayList(std.heap.ArenaAllocator) = .empty,
/// Asked to close; the window host ends once dispatch has returned.
closed: bool = false,
pointer_down: bool = false,
/// Appearance and panorama sliders preview into this and commit on release.
slider_live: @import("slider_live.zig").Live = .{},
/// The window has the keyboard.
focused: bool = false,
paste_target: ?*Widget = null,
paste_requested: bool = false,
/// What this window last copied.
copied: []const u8 = &.{},
copied_revision: u64 = 0,
root: Widget = undefined,
root_children: [2]Widget = undefined,
body_children: [2]Widget = undefined,
search: settings_search.State = .{},
sidebar_children: [2]Widget = undefined,
nav_rows: [@import("sidebar.zig").capacity]Widget = undefined,
page_grid: Widget = undefined,
page_intro: [2]Widget = undefined,
disclosed: std.EnumSet(@import("disclosure.zig").Id) = .empty,
nav_children: [page_names.len][2]Widget = undefined,
// A heading, a description and an unavailable-search-result hint can
// precede any page. General and Displays assemble individual cards in tree.zig.
content_children: [page_intro_capacity + @max(
    general_card_count, display_card_count,
    @typeInfo(@FieldType(input_section.Section, "row_storage")).array.len,
    @typeInfo(@FieldType(appearance_section.Section, "group_cards")).array.len,
    @typeInfo(@FieldType(shortcut_section.Section, "groups")).array.len,
)]Widget = undefined,
content_count: usize = 0,
general_rows: [2]Widget = undefined,
general_file_section: [5]Widget = undefined,
general_volume: [2]Widget = undefined,
general_output: [2]Widget = undefined,
general_output_text: [2]Widget = undefined,
general_display: [2]Widget = undefined,
general_display_text: [2]Widget = undefined,
general_files: [2]Widget = undefined,
general_files_text: [2]Widget = undefined,
general_folders: [2]Widget = undefined,
general_folders_text: [2]Widget = undefined,
general_folder_sizes: [2]Widget = undefined,
general_folder_sizes_text: [2]Widget = undefined,
general_audio: [2]Widget = undefined,
general_audio_text: [2]Widget = undefined,
brightness_children: [2]Widget = undefined,
brightness_row: [3]Widget = undefined,
brightness_percent: [8]u8 = undefined,
device_title: [2]Widget = undefined,
device_rows: [max_devices]Widget = undefined,
device_children: [max_devices][2]Widget = undefined,
device_names: [max_devices][256]u8 = undefined,
device_name_lens: [max_devices]usize = undefined,
device_labels: [max_devices][128]u8 = undefined,
device_count: usize = 0,
display: display_section.Section = .{},
sound: sound_section.Section = .{},
event_sounds: @import("sections/event_sounds.zig").Section = .{},
appearance: appearance_section.Section = .{},
shortcuts: shortcut_section.Section = .{},
desktop: desktop_section.Section = .{},
region: region_section.Section = .{},
portals: portal_section.Section = .{},
default_apps: default_apps_section.Section = .{},
input: input_section.Section = .{},
input_sources: @import("sections/input_sources.zig").Section = .{},
users: users_section.Section = .{},
network: network_section.Section = .{},
firewall: @import("sections/firewall.zig").Section = .{},
bluetooth: bluetooth_section.Section = .{},
services: services_section.Section = .{},
printers: printers_section.Section = .{},
system_info: @import("sections/system_info.zig").Section = .{},
key_settings: @import("sections/keys.zig").Section = .{},
power_settings: @import("sections/power.zig").Section = .{},
systemd_client: ?*systemd.Client = null,

/// The first-run welcome becomes the ordinary window.
pub fn leaveWelcome(cc: *ControlCenter) void {
    if (!cc.is_welcome) return;
    cc.is_welcome = false;
    cc.built_page = null;
    if (cc.systemd_client == null) cc.systemd_client = cc.server.getSystemd() catch null;
    _ = cc.window.requestSize(default_width, default_height);
}

pub const min_width = 420;
pub const min_height = 320;

pub fn minimumWidth(cc: *const ControlCenter) i32 {
    return if (cc.page == .services) 1040 else min_width;
}

pub fn minimumHeight(cc: *const ControlCenter) i32 {
    return if (cc.page == .services) 640 else min_height;
}

/// The window's side of things the pages ask about.
pub const Window = struct {
    /// Tells a save's completion which window queued it.
    id: u64 = 1,
    scale: f32 = 1,
    suspended: bool = false,
    /// Nonzero only while dispatching an actual client input event.
    action_serial: u32 = 0,
    /// A size a page asked for, taken by the window host.
    requested: ?[2]i32 = null,

    pub fn requestSize(window: *Window, width: i32, height: i32) bool {
        window.requested = .{ width, height };
        return true;
    }
};

pub fn create(server: *Server, width: i32, height: i32, welcome: bool) !*ControlCenter {
    const cc = try gpa.create(ControlCenter);
    cc.* = .{
        .server = server,
        .is_welcome = welcome,
        .panel_box = .{ .width = width, .height = height },
    };
    if (server.state.default_output) |name| {
        cc.home_output_len = @min(name.len, cc.home_output.len);
        @memcpy(cc.home_output[0..cc.home_output_len], name[0..cc.home_output_len]);
    }
    cc.idle_timer = server.wl_server.getEventLoop().addTimer(*ControlCenter, idleTimer, cc) catch null;
    cc.shortcut_autosave_timer = server.wl_server.getEventLoop().addTimer(*ControlCenter, shortcutAutosaveTimer, cc) catch null;
    server.input.open_control_center = cc;
    if (!welcome) {
        server.link.act(.query_brightness, null);
        cc.systemd_client = server.getSystemd() catch null;
    }
    return cc;
}

const no_output: types.Output = .{ .name = "", .enabled = false, .placed = false };

/// The display Settings opened on, or any when it is gone.
pub fn homeOutput(cc: *const ControlCenter) *const types.Output {
    if (cc.server.findOutput(cc.home_output[0..cc.home_output_len])) |output| return output;
    if (cc.server.state.outputs.len > 0) return &cc.server.state.outputs[0];
    return &no_output;
}

/// Asks the window host to close once dispatch has returned.
pub fn close(cc: *ControlCenter) void {
    // Keep the editor alive when a draft could not be persisted. The user
    // must be able to correct the command or retry the failed write.
    if (!cc.shortcuts.autosaveInline(cc)) {
        cc.shortcuts.close_after_saves = cc.shortcuts.savingInline();
        return;
    }
    cc.closed = true;
}

pub fn destroy(cc: *ControlCenter) void {
    // A drag can end because the window is closing, with no pointer release.
    cc.flushSliderLive();
    @import("folder_picker.zig").cancelFor(cc);
    if (cc.shortcut_autosave_timer) |timer| timer.remove();
    cc.shortcut_autosave_timer = null;
    cc.cancelPaste();
    if (cc.idle_timer) |timer| timer.remove();
    cc.idle_timer = null;
    // Dispatcher holds raw pointers into this tree. Drop them before the
    // allocation goes away so a later reopen's first motion doesn't
    // switch on a freed WidgetKind tag.
    ui.input.reset();
    cc.server.input.open_control_center = null;
    cc.shortcuts.cancel();
    if (cc.systemd_client) |client| client.detachSettings();
    cc.welcome.deinit();
    cc.search.deinit();
    for (&cc.appearance.px) |*control| control.editor.deinit();
    cc.input.arena.deinit();
    for (cc.input.changes.items) |change| change.free();
    cc.input.changes.deinit(gpa);
    cc.input_sources.deinit();
    cc.services.deinit();
    cc.printers.deinit();
    cc.system_info.deinit();
    cc.key_settings.deinit();
    if (cc.server.network) |manager| manager.cancelUnlock();
    cc.network.deinit();
    cc.firewall.deinit();
    if (cc.page == .bluetooth) if (cc.server.bluetooth) |manager| manager.closed();
    cc.bluetooth.deinit();
    users_section.deinit(cc);
    cc.shortcuts.deinit();
    cc.desktop.arena.deinit();
    cc.power_settings.arena.deinit();
    cc.region.deinit();
    cc.portals.arena.deinit();
    cc.default_apps.arena.deinit();
    cc.event_sounds.deinit();
    cc.display.arena.deinit();
    appearance_section.deinit(&cc.appearance);
    cc.appearance.arena.deinit();
    cc.appearance.font_arena.deinit();
    cc.appearance.cursor_pick_arena.deinit();
    @import("tree.zig").releaseRetired(cc);
    cc.retired_configs.deinit(gpa);
    cc.retired_states.deinit(gpa);
    cc.background.deinit(gpa);
    gpa.free(cc.pixels);
    gpa.free(cc.copied);
    gpa.destroy(cc);
}

/// The session locked: nothing secret stays in the window or in memory.
pub fn sessionLocked(cc: *ControlCenter) void {
    @import("folder_picker.zig").cancelFor(cc);
    cc.cancelPaste();
    cc.shortcuts.cancelRecording();
    if (cc.server.network) |manager| manager.cancelUnlock();
    cc.network.clearForm();
    cc.firewall.hide();
    cc.system_info.hide();
    cc.key_settings.hide();
    cc.printers.hide();
    if (cc.server.bluetooth) |manager| manager.closed();
    cc.bluetooth.clearPin();
    cc.refresh();
}

fn shortcutAutosaveTimer(cc: *ControlCenter) c_int {
    _ = cc.shortcuts.autosaveInline(cc);
    return 0;
}

pub fn setActivated(cc: *ControlCenter, activated: bool) void {
    if (cc.focused == activated) return;
    cc.focused = activated;
    if (!activated) {
        _ = cc.shortcuts.autosaveInline(cc);
        cc.cancelPaste();
        cc.shortcuts.cancelRecording();
        cc.requestWidgetRepaint();
    }
}

pub fn hasKeyboardFocus(cc: *const ControlCenter) bool {
    return cc.focused;
}

pub fn scheduleFrame(cc: *ControlCenter) void {
    cc.frame_wanted = true;
}

/// Keeps a replaced answer until the page built from it is rebuilt.
pub fn retireState(cc: *ControlCenter, arena: std.heap.ArenaAllocator) void {
    cc.retired_states.append(gpa, arena) catch {
        var old = arena;
        old.deinit();
        return;
    };
    cc.refresh();
}

/// Nothing left to lay out, paint or glide.
pub fn settled(cc: *const ControlCenter) bool {
    return cc.root.measured_scale == cc.window.scale and !cc.dirty and !cc.refresh_pending and
        !cc.layout_pending and !cc.scroll_gliding and !cc.bars.active and
        cc.nav_selection.settled(anim.nowMs()) and !cc.nav_hover.animating(anim.nowMs());
}

/// The window's content size changed.
pub fn resize(cc: *ControlCenter, width: i32, height: i32) void {
    if (cc.panel_box.width == width and cc.panel_box.height == height) return;
    cc.panel_box.width = width;
    cc.panel_box.height = height;
    cc.layout_pending = true;
    cc.scheduleFrame();
}

const cc_tree = @import("tree.zig");
pub const buildTree = cc_tree.buildTree;
pub const append = cc_tree.append;
pub const retireConfig = cc_tree.retireConfig;
pub const buildGeneral = cc_tree.buildGeneral;
pub const buildDevices = cc_tree.buildDevices;

const cc_keys = @import("keys.zig");
pub const selectPage = cc_keys.selectPage;
pub const selectSearchPage = cc_keys.selectSearchPage;
pub const refresh = cc_keys.refresh;
pub const selectDisplayOutput = cc_keys.selectDisplayOutput;
pub const selectedDisplayOutput = cc_keys.selectedDisplayOutput;
pub const showingPage = cc_keys.showingPage;
pub const focusSearch = cc_keys.focusSearch;
pub const focusedTextField = cc_keys.focusedTextField;
pub const pasteText = cc_keys.pasteText;
pub const pasted = cc_keys.pasted;
pub const copyText = cc_keys.copyText;
pub const cancelPaste = cc_keys.cancelPaste;
pub const selectKey = cc_keys.selectKey;

const cc_relayout = @import("relayout.zig");
pub const applyOutputPatch = cc_relayout.applyOutputPatch;
pub const changeOutputs = cc_relayout.changeOutputs;
pub const applyPending = cc_relayout.applyPending;
pub const rebuildTree = cc_relayout.rebuildTree;
pub const relayout = cc_relayout.relayout;
pub const layoutContent = cc_relayout.layoutContent;
pub const resizeNeedsTree = cc_relayout.resizeNeedsTree;
pub const resizeLayout = cc_relayout.resizeLayout;
pub const navIndex = cc_relayout.navIndex;

const cc_paint = @import("paint.zig");
pub const tick = cc_paint.tick;
pub const flushSliderLive = @import("slider_live.zig").flush;
pub const syncNavHover = cc_paint.syncNavHover;
pub const stepNavHighlights = cc_paint.stepNavHighlights;
pub const paintNavHighlights = cc_paint.paintNavHighlights;
pub const requestWidgetRepaint = cc_paint.requestWidgetRepaint;
pub const requestRepaint = cc_paint.requestRepaint;
pub const paintContent = cc_paint.paintContent;
pub const pixelSize = cc_paint.pixelSize;
pub const releaseIdlePixels = cc_paint.releaseIdlePixels;

fn idleTimer(cc: *ControlCenter) c_int {
    cc.releaseIdlePixels();
    return 0;
}
