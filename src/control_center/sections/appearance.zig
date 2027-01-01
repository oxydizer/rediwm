const i18n = @import("i18n");
// Control center "Appearance" section: UI font, font size, and corner
// radius, all of which write back to REDIWM_THEME and hot-reload (design
// doc Part 3, Section 2), plus the apps' dark mode and the wallpaper, which
// are `[compositor] dark_mode` and `wallpaper` in config.toml.
//
// Widget callbacks carry their owning Section explicitly.
const std = @import("std");

const layout = @import("ui").layout;
const ui_slider = @import("ui").widgets.slider;
const theme = @import("ui").theme;
const theme_presets = @import("config").theme_pack;
const Widget = layout.Widget;
const main = @import("memory");
const panel = @import("../panel.zig");
const loader = @import("config").loader;
const Taskbar = @import("../../Taskbar.zig");
const Server = @import("../Host.zig");
const dock_mod = @import("../../Dock.zig");
const taskbar_items = @import("config").taskbar_items;
const cursor_theme = @import("../../cursor_theme.zig");
const wallpapers = @import("../../wallpapers.zig");
const wallpaper_strip = @import("../../wallpaper_strip.zig");
const folder_picker = @import("../folder_picker.zig");
const wl = @import("wayland").server.wl;
const anim = @import("ui").anim;
const col = @import("../../color.zig");
const geometry = @import("../../geometry.zig");
const start_button = @import("../../taskbar/start_button.zig");
const menu_size = @import("../../start_menu/size.zig");
const wlr = @import("wlroots");
const app_theme = @import("config").app_theme;
const appearance_wallpaper = @import("appearance_wallpaper.zig");
const appearance_colors = @import("appearance_colors.zig");
const appearance_themes = @import("appearance_themes.zig");
const appearance_chrome = @import("appearance_chrome.zig");
const appearance_items = @import("appearance_items.zig");
const appearance_dock = @import("appearance_dock.zig");
pub const tile_w = appearance_wallpaper.tile_w;
pub const tile_h = appearance_wallpaper.tile_h;
pub const tile_pad = appearance_wallpaper.tile_pad;
pub const tile_extent = appearance_wallpaper.tile_extent;
pub const strip_gap = appearance_wallpaper.strip_gap;
pub const check_size = appearance_wallpaper.check_size;
pub const chosen_dir = appearance_wallpaper.chosen_dir;
pub const stripFolder = appearance_wallpaper.stripFolder;
pub const tildePath = appearance_wallpaper.tildePath;
pub const stopStrip = appearance_wallpaper.stopStrip;
pub const deinit = appearance_wallpaper.deinit;
pub const appColorsNote = appearance_colors.appColorsNote;
pub const onApplyAppColors = appearance_colors.onApplyAppColors;
pub const stripWake = appearance_wallpaper.stripWake;
pub const restartStrip = appearance_wallpaper.restartStrip;
pub const buildWallpaper = appearance_wallpaper.buildWallpaper;
pub const buildStrip = appearance_wallpaper.buildStrip;
pub const onStripTile = appearance_wallpaper.onStripTile;
pub const onStripCheck = appearance_wallpaper.onStripCheck;
pub const pickStripEntry = appearance_wallpaper.pickStripEntry;
pub const onWallpaperPicked = appearance_wallpaper.onWallpaperPicked;
pub const applyWallpaper = appearance_wallpaper.applyWallpaper;
pub const onChooseWallpaperFolder = appearance_wallpaper.onChooseWallpaperFolder;
pub const onFolderChosen = appearance_wallpaper.onFolderChosen;
pub const applyThemeChange = appearance_themes.applyThemeChange;
pub const applyThemeChangeImpl = appearance_themes.applyThemeChangeImpl;
pub const saveThemeChange = appearance_themes.saveThemeChange;
pub const onChooseStartLogo = appearance_themes.onChooseStartLogo;
pub const onStartLogoChosen = appearance_themes.onStartLogoChosen;
pub const onAutoMenuSize = appearance_themes.onAutoMenuSize;
pub const onResetStartLogo = appearance_themes.onResetStartLogo;
pub const refreshTheme = appearance_themes.refreshTheme;
pub const onResetTheme = appearance_themes.onResetTheme;
pub const themeFailure = appearance_themes.themeFailure;
pub const onInstallTheme = appearance_themes.onInstallTheme;
pub const themeFileChosen = appearance_themes.themeFileChosen;
pub const onReplaceTheme = appearance_themes.onReplaceTheme;
pub const onRemoveTheme = appearance_themes.onRemoveTheme;
pub const onExportTheme = appearance_themes.onExportTheme;
pub const exportFileChosen = appearance_themes.exportFileChosen;
pub const onIconThemePicked = appearance_themes.onIconThemePicked;
pub const onThemePicked = appearance_themes.onThemePicked;
pub const onTaskbarThemePicked = appearance_themes.onTaskbarThemePicked;
pub const ClockStyle = appearance_chrome.ClockStyle;
pub const onFontFamilyChanged = appearance_chrome.onFontFamilyChanged;
pub const onFontSizeChanged = appearance_chrome.onFontSizeChanged;
pub const onRadiusChanged = appearance_chrome.onRadiusChanged;
pub const onShadowChanged = appearance_chrome.onShadowChanged;
pub const onBorderGlowChanged = appearance_chrome.onBorderGlowChanged;
pub const onButtonHoverGlowChanged = appearance_chrome.onButtonHoverGlowChanged;
pub const onChromeOpacityChanged = appearance_chrome.onChromeOpacityChanged;
pub const onChromeDarknessChanged = appearance_chrome.onChromeDarknessChanged;
pub const onInactiveDimChanged = appearance_chrome.onInactiveDimChanged;
pub const onInactiveOpacityChanged = appearance_chrome.onInactiveOpacityChanged;
pub const onTerminalOpacityChanged = appearance_chrome.onTerminalOpacityChanged;
pub const max_window_gap = appearance_chrome.max_window_gap;
pub const onWindowGapChanged = appearance_chrome.onWindowGapChanged;
pub const onTaskbarPositionChanged = appearance_chrome.onTaskbarPositionChanged;
pub const onTaskbarAlignmentChanged = appearance_chrome.onTaskbarAlignmentChanged;
pub const onFocusZoomChanged = appearance_chrome.onFocusZoomChanged;
pub const onSwitcherStyleChanged = appearance_chrome.onSwitcherStyleChanged;
pub const onDragFeedbackChanged = appearance_chrome.onDragFeedbackChanged;
pub const onDragScaleChanged = appearance_chrome.onDragScaleChanged;
pub const onAnimationsEnabledChanged = appearance_chrome.onAnimationsEnabledChanged;
pub const onAnimSpeedChanged = appearance_chrome.onAnimSpeedChanged;
pub const onReducedMotionChanged = appearance_chrome.onReducedMotionChanged;
pub const onCursorThemePicked = appearance_chrome.onCursorThemePicked;
pub const onCursorAppearanceChanged = appearance_chrome.onCursorAppearanceChanged;
pub const onCursorHandChanged = appearance_chrome.onCursorHandChanged;
pub const onDarkModeChanged = appearance_chrome.onDarkModeChanged;
pub const onSplashStartupChanged = appearance_chrome.onSplashStartupChanged;
pub const onDodgeFileDragsChanged = appearance_chrome.onDodgeFileDragsChanged;
pub const saveItems = appearance_items.saveItems;
pub const item_row_height = appearance_items.item_row_height;
pub const itemRowStyle = appearance_items.itemRowStyle;
pub const itemZoneStyle = appearance_items.itemZoneStyle;
pub const itemName = appearance_items.itemName;
pub const syncItems = appearance_items.syncItems;
pub const itemHandle = appearance_items.itemHandle;
pub const beginItemDrag = appearance_items.beginItemDrag;
pub const previewItems = appearance_items.previewItems;
pub const moveItemDrag = appearance_items.moveItemDrag;
pub const endItemDrag = appearance_items.endItemDrag;
pub const restoreItemFocus = appearance_items.restoreItemFocus;
pub const captureItemFocus = appearance_items.captureItemFocus;
pub const itemKey = appearance_items.itemKey;
pub const ItemToggle = appearance_items.ItemToggle;
pub const section = appearance_dock.section;
pub const onDockChanged = appearance_dock.onDockChanged;
pub const onDockAutoHideChanged = appearance_dock.onDockAutoHideChanged;
pub const onDockOpacityChanged = appearance_dock.onDockOpacityChanged;
pub const onDockActiveHighlightChanged = appearance_dock.onDockActiveHighlightChanged;
pub const onDockShowTrashChanged = appearance_dock.onDockShowTrashChanged;
pub const onDockPositionChanged = appearance_dock.onDockPositionChanged;
pub const onDockHeightChanged = appearance_dock.onDockHeightChanged;
pub const updateDockZoomLabel = appearance_dock.updateDockZoomLabel;
pub const onDockHoverZoomChanged = appearance_dock.onDockHoverZoomChanged;

pub const segmented_width = panel.metrics.segmented_width;
/// The dock's corner radius slider. A theme's `dock_radius` of zero means "the
/// window radius", so the slider starts at 1 px (square to the eye) and a
/// chosen value is never mistaken for it. Half the tallest dock caps it.
pub const dock_radius_min: f32 = 1;
pub const dock_radius_max: f32 = 48;

pub const font_values = [3]f32{ 12, 13, 14 };
pub const font_labels = [_]i18n.Message{ i18n.msg("Small"), i18n.msg("Medium"), i18n.msg("Large") };
pub const radius_labels = [_]i18n.Message{ i18n.msg("Square"), i18n.msg("Sharp"), i18n.msg("Default"), i18n.msg("Round") };
pub const shadow_size_values = [3]f32{ 0, 16, 32 };
pub const shadow_alpha_values = [3]f32{ 0, 0.28, 0.45 };
pub const shadow_labels = [_]i18n.Message{ i18n.msg("None"), i18n.msg("Soft"), i18n.msg("Strong") };
pub const anim_speed_values = [4]f32{ 0.5, 1.0, 1.5, 2.0 };
pub const anim_speed_labels = [_][]const u8{ "0.5×", "1.0×", "1.5×", "2.0×" };
pub const reduced_motion_values = [3]anim.ReducedMotion{ .auto, .on, .off };
pub const reduced_motion_labels = [_]i18n.Message{ i18n.msg("Auto"), i18n.msg("On"), i18n.msg("Off") };
pub const focus_zoom_labels = [_]i18n.Message{ i18n.msg("Keep zoom"), i18n.msg("Boost window"), i18n.msg("Focus camera") };
pub const focus_zoom_descriptions = [_]i18n.Message{
    i18n.msg("Pan to the selected window without changing zoom."),
    i18n.msg("Temporarily show the selected window at full size; keep desktop zoom."),
    i18n.msg("Zoom the desktop to the selected window's level; fade windows passed by the camera."),
};

pub fn indexOfReducedMotion(reduced_motion: anim.ReducedMotion) usize {
    return switch (reduced_motion) {
        .auto => 0,
        .on => 1,
        .off => 2,
    };
}

/// One "label + value" slider row (e.g. "Taskbar size ... 54px"), keyed by
/// index into `Section.px` below. Grouped into an array instead of one field
/// per control since the pixel sliders
/// are otherwise identical boilerplate.
const Disclosure = @import("../disclosure.zig").Section;

pub const PxControl = struct {
    header_children: [2]Widget = undefined,
    group_children: [2]Widget = undefined,
    value_buf: [16]u8 = undefined,
    editor: @import("../number.zig").Editor = .{},

    pub fn updateValue(control: *PxControl, value: []const u8) void {
        const readout = &control.header_children[1];
        if (readout.kind == .text) {
            readout.kind.text.content = value;
            readout.markPaintDirty();
        } else {
            control.editor.update();
        }
    }
};

pub const px_taskbar_size = 0;
pub const px_chip_gap = 1;
pub const px_start_button_gap = 2;
pub const px_start_icon_size = 3;
pub const px_menu_left = 4;
pub const px_menu_bottom = 5;
pub const px_icon_left = 6;
pub const px_icon_bottom = 7;
pub const px_scrollbar_width = 8;
pub const px_chip_width = 9;
pub const px_window_gap = 10;
pub const px_chrome_height = 11;
pub const px_chrome_control_gap = 12;
pub const px_menu_width = 13;
pub const px_menu_height = 14;
pub const px_dock_height = 15;
pub const px_dock_hover_zoom = 16;
pub const px_taskbar_edge_gap = 17;
pub const px_taskbar_length = 18;
pub const px_taskbar_radius = 19;
pub const px_dock_opacity = 20;
pub const px_dock_radius = 21;
/// 22–27 are the projection sliders and 28 is the popup material intensity.
pub const px_taskbar_width = 29;
pub const px_taskbar_material_intensity = 30;

pub const Section = struct {
    cc: *panel.ControlCenter = undefined,
    root: Widget = undefined,
    arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    presets: []const theme_presets.Pack = &.{},
    top_children: [2]Widget = undefined,
    font_arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    font_families: ?[][]const u8 = null,
    /// Installed cursor themes, scanned once per section like the fonts.
    cursor_themes: ?[]cursor_theme.Theme = null,
    cursor_options: ?[]cursor_theme.PickerOption = null,
    cursor_row_children: [2]Widget = undefined,
    cursor_appearance_children: [2]Widget = undefined,
    cursor_hand_children: [2]Widget = undefined,
    /// The live cursor selection could not be saved: it is temporary, and
    /// picking it again retries the save instead of taking the unchanged
    /// fast path.
    cursor_save_pending: bool = false,
    /// Waiting for the compositor to load it. A null Xcursor name stays as saved.
    cursor_pick: ?struct { xcursor: ?[]const u8, hyprcursor: []const u8 } = null,
    cursor_pick_arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator),
    family_row_children: [2]Widget = undefined,
    row_storage: [row_count]Widget = undefined,
    /// The page: `groups`, each one card with a title over its rows.
    group_storage: [row_count + groups.len]Widget = undefined,
    group_cards: [groups.len]Widget = undefined,
    window_detail_rows: [5]Widget = undefined,
    animation_detail_rows: [2]Widget = undefined,
    theme_management: Disclosure = .{},
    toolkit_integration: Disclosure = .{},
    window_advanced: Disclosure = .{},
    animation_advanced: Disclosure = .{},
    dock_children: [2]Widget = undefined,
    dock_position_children: [2]Widget = undefined,
    dock_auto_hide_children: [2]Widget = undefined,
    dock_active_children: [2]Widget = undefined,
    dock_trash_children: [2]Widget = undefined,
    dock_group_children: [10]Widget = undefined,
    focus_zoom_children: [3]Widget = undefined,
    switcher_style_children: [2]Widget = undefined,
    dialog_button_order_children: [2]Widget = undefined,
    dialog_button_order_group: [2]Widget = undefined,
    /// "Cancel, OK" and "OK, Cancel" from the translated button labels.
    dialog_button_order_labels: [2][]const u8 = undefined,
    dialog_button_order_label_buf: [2][96]u8 = undefined,
    window_controls_children: [2]Widget = undefined,
    window_controls_group: [2]Widget = undefined,
    window_controls_labels: [2][]const u8 = undefined,
    window_grid_children: [2]Widget = undefined,
    drag_feedback_children: [2]Widget = undefined,
    drag_scale_header_children: [2]Widget = undefined,
    drag_scale_children: [2]Widget = undefined,
    drag_scale_value_buf: [16]u8 = undefined,
    /// Rescanned on every build, so images added meanwhile show up.
    wallpapers: []const wallpapers.Entry = &.{},
    wallpaper_children: [3]Widget = undefined,
    /// What the wallpaper strip shows: the chosen folder's images, or
    /// the wallpaper directories'. Thumbnails decode on a worker.
    strip_entries: []const wallpapers.Entry = &.{},
    strip: ?*wallpaper_strip.Strip = null,
    strip_source: ?*wl.EventSource = null,
    /// `wallpaper_children[strip_index]` holds a scroll container to carry over.
    strip_built: bool = false,
    wallpaper_row_children: [2]Widget = undefined,
    wallpaper_footer_children: [2]Widget = undefined,
    theme_row_children: [2]Widget = undefined,
    theme_actions: [5]Widget = undefined,
    theme_preview_pending: bool = false,
    theme_message: []const u8 = "",
    theme_message_buf: [768]u8 = undefined,
    theme_pending_path: ?[]u8 = null,
    icon_theme_row: [2]Widget = undefined,
    icon_theme_names: []const []const u8 = &.{},

    taskbar_theme_row_children: [2]Widget = undefined,
    app_colors_children: [4]Widget = undefined,
    app_colors_len: usize = 4,
    follow_colors_children: [2]Widget = undefined,
    app_colors_buttons: [2]Widget = undefined,
    app_colors_message: []const u8 = "",
    app_colors_message_buf: [384]u8 = undefined,
    dark_row_children: [2]Widget = undefined,
    dark_label_children: [2]Widget = undefined,
    splash_row_children: [2]Widget = undefined,
    splash_label_children: [2]Widget = undefined,
    dodge_row_children: [2]Widget = undefined,
    dodge_label_children: [2]Widget = undefined,
    dim_row_children: [2]Widget = undefined,
    dim_label_children: [2]Widget = undefined,
    anim_enabled_row_children: [2]Widget = undefined,
    anim_enabled_label_children: [2]Widget = undefined,
    anim_speed_row_children: [2]Widget = undefined,
    reduced_motion_row_children: [2]Widget = undefined,
    smoke_color_row: [2]Widget = undefined,
    move_smoke_color_row: [2]Widget = undefined,
    effect_row_children: [12][2]Widget = undefined,
    effect_label_children: [12][2]Widget = undefined,
    font_rendering_children: [2]Widget = undefined,
    font_row_children: [2]Widget = undefined,
    radius_row_children: [2]Widget = undefined,
    shadow_row_children: [2]Widget = undefined,
    glow_row_children: [2]Widget = undefined,
    glow_label_children: [2]Widget = undefined,
    button_hover_glow_row_children: [2]Widget = undefined,
    button_hover_glow_label_children: [2]Widget = undefined,
    button_underglow_row_children: [2]Widget = undefined,
    button_underglow_style_children: [2]Widget = undefined,
    opacity_header_children: [2]Widget = undefined,
    opacity_group_children: [2]Widget = undefined,
    opacity_value_buf: [16]u8 = undefined,
    darkness_header_children: [2]Widget = undefined,
    darkness_group_children: [2]Widget = undefined,
    darkness_value_buf: [16]u8 = undefined,
    /// Chrome geometry and tint share one card.
    tab_position_children: [2]Widget = undefined,
    stack_position_children: [2]Widget = undefined,
    titlebar_visibility_children: [2]Widget = undefined,
    titlebar_visibility_label: [2]Widget = undefined,
    other_app_chrome_children: [2]Widget = undefined,
    chrome_position_children: [2]Widget = undefined,
    chrome_group_children: [4]Widget = undefined,
    inactive_opacity_header_children: [2]Widget = undefined,
    inactive_opacity_group_children: [2]Widget = undefined,
    inactive_opacity_value_buf: [16]u8 = undefined,
    terminal_opacity_header_children: [2]Widget = undefined,
    terminal_opacity_group_children: [2]Widget = undefined,
    terminal_opacity_value_buf: [16]u8 = undefined,
    px: [px_taskbar_material_intensity + 1]PxControl = @splat(.{}),
    projection_children: [17]Widget = undefined,
    projection_advanced: Disclosure = .{},
    projection_details: [10]Widget = undefined,
    /// Title, the primary switches, then the folded motion and look controls.
    projection_main: [6]Widget = undefined,
    projection_widget_focus_children: [2]Widget = undefined,
    material_children: [6]Widget = undefined,
    material_preset_children: [2]Widget = undefined,
    material_animated_children: [2]Widget = undefined,
    projection_opening_children: [2]Widget = undefined,
    projection_outline_trace_children: [2]Widget = undefined,
    text_field_focus_trace_children: [2]Widget = undefined,
    taskbar_previews_children: [2]Widget = undefined,
    preview_size_children: [2]Widget = undefined,
    popup_projection_children: [2]Widget = undefined,
    start_projection_children: [2]Widget = undefined,
    projection_beams_children: [2]Widget = undefined,
    projection_sheen_children: [2]Widget = undefined,
    taskbar_section_children: [13]Widget = undefined,
    taskbar_disclosures: [6]Disclosure = @splat(.{}),
    taskbar_geometry_rows: [3]Widget = undefined,
    taskbar_window_rows: [3]Widget = undefined,
    taskbar_clock_rows: [2]Widget = undefined,
    taskbar_start_rows: [2]Widget = undefined,
    taskbar_material_children: [2]Widget = undefined,
    taskbar_position_children: [2]Widget = undefined,
    taskbar_icons_children: [2]Widget = undefined,
    taskbar_auto_hide_children: [2]Widget = undefined,
    desktop_mode_cube_children: [2]Widget = undefined,
    taskbar_alignment_children: [2]Widget = undefined,
    clock_bold_children: [2]Widget = undefined,
    clock_italic_children: [2]Widget = undefined,
    items_children: [6]Widget = undefined,
    /// Per section: its title and the well that holds its rows.
    items_section_children: [3][2]Widget = undefined,
    /// What an empty well shows instead of rows.
    items_placeholder: [3][1]Widget = undefined,
    /// Spacer, text, spacer: centered, since a lone text in a row is flexed.
    items_placeholder_body: [3][3]Widget = undefined,
    /// Rows follow `order`; `syncItems` hands each well its run of them.
    item_rows: [taskbar_items.count]Widget = undefined,
    /// Grip, label, section selector, visibility toggle.
    item_controls: [taskbar_items.count][4]Widget = undefined,
    item_drag: ?struct { index: usize, press_y: f32, moved: bool = false, items: taskbar_items.Config } = null,
    item_focus: ?taskbar_items.Item = null,
    start_menu_section_children: [9]Widget = undefined,
    start_size_children: [2]Widget = undefined,
    start_logo_children: [3]Widget = undefined,
    start_logo_adaptive_row: [2]Widget = undefined,
    start_logo_body: [2]Widget = undefined,
    start_logo_tile: [1]Widget = undefined,
    start_logo_info: [2]Widget = undefined,
    start_logo_buttons: [2]Widget = undefined,
    start_logo_error: ?[]const u8 = null,
    /// The preview is waiting on the icon service; `iconsReady` rebuilds.
    start_logo_pending: bool = false,
};

/// Slider ranges for the start menu's size. They only bound what the sliders
/// offer: `StartMenu.relayout` caps both to the output and floors them at
/// 320 x 240, which a hand-edited theme can still reach but leaves one row.
/// Until a slider is moved the theme holds 0 and the menu is sized to the
/// output (`start_menu/size.zig`); the sliders show that size.
pub const menu_width_min = menu_size.min_width;
pub const menu_width_max: f32 = 900;
pub const menu_height_min = menu_size.min_height;
pub const menu_height_max: f32 = 900;
pub const start_logo_tile_size: f32 = 56;

pub const StartLogo = struct {
    image: layout.ImageData,
    /// Logical size the image is drawn at.
    size: i32,
    /// A chosen file failed to load, so `image` is the bundled logo.
    failed: bool,
};

/// The logo the taskbar is showing: the chosen file, else the bundled R (also
/// when the file cannot be loaded), with the bundled one tinted the way
/// `Taskbar.paintPartPixel` tints it. Mirrors `Taskbar.refreshStartLogo`.
/// Pixels are copied into `a`, so nothing is pinned in the icon service.
pub fn startLogoImage(out: *Section, a: std.mem.Allocator, logical: i32) StartLogo {
    const server = out.cc.server;
    const custom = theme.global.start_button_icon;
    const size_px = geometry.devicePixels(logical, out.cc.window.scale);
    var result: StartLogo = .{ .image = .{ .fallback_icon = null }, .size = logical, .failed = false };
    out.start_logo_pending = false;

    var lookup = server.iconLookup(if (custom.len > 0) custom else start_button.builtin_logo, size_px);
    if (lookup == .missing and custom.len > 0) {
        result.failed = true;
        lookup = server.iconLookup(start_button.builtin_logo, size_px);
    }
    const entry = switch (lookup) {
        .ready => |entry| entry,
        .pending => {
            out.start_logo_pending = true;
            return result;
        },
        .missing => return result,
    };
    const pixels = a.dupe(u32, entry.pixels) catch return result;
    if (custom.len == 0) {
        if (theme.taskbar(.start_button_logo_color)) |tint| {
            for (pixels) |*pixel| {
                var color = col.Straight.fromRgba(tint);
                color.a *= @as(f32, @floatFromInt(pixel.* >> 24)) / 255.0;
                pixel.* = color.argb();
            }
        }
    }
    result.image = .{ .pixels = pixels, .width = entry.size, .height = entry.size, .fallback_icon = null };
    return result;
}

/// A decode finished: a preview that was waiting for one can now show it.
pub fn iconsReady(self: *Section) void {
    if ((self.start_logo_pending or self.theme_preview_pending) and self.cc.page == .appearance) self.cc.refresh();
}

pub fn indexOfNearest(values: []const f32, wanted: f32) usize {
    var best: usize = 0;
    var best_d = @abs(values[0] - wanted);
    for (values, 0..) |candidate, i| {
        const distance = @abs(candidate - wanted);
        if (distance < best_d) {
            best_d = distance;
            best = i;
        }
    }
    return best;
}

pub const labelWidget = panel.settingLabel;

pub fn valueWidget(content: []const u8) Widget {
    const palette = panel.palette();
    return .{ .kind = .{ .text = .{ .content = content, .font_size = theme.global.app_text_size, .color = palette.dim } } };
}

/// The readout beside a slider, in a rounded label.
pub fn pillWidget(content: []const u8) Widget {
    return ui_slider.valuePill(content, theme.global.app_text_size, panel.palette().dim);
}

pub const sectionLabel = panel.sectionTitle;

/// Builds one "label ... value / slider" pixel-value row and formats its
/// initial value into `out.px[idx].value_buf`.
pub fn pxGroup(out: *Section, idx: usize, label_text: []const u8, value: f32, min: f32, max: f32, step: f32, on_change: *const fn (?*anyopaque, usize, f32) void) Widget {
    return unitGroup(out, idx, label_text, value, min, max, step, on_change, "px");
}

/// `pxGroup` for a value that isn't in pixels, such as a percentage.
pub fn unitGroup(out: *Section, idx: usize, label_text: []const u8, value: f32, min: f32, max: f32, step: f32, on_change: *const fn (?*anyopaque, usize, f32) void, unit: []const u8) Widget {
    const formatted = std.fmt.bufPrint(&out.px[idx].value_buf, "{d}{s}", .{ @as(i32, @intFromFloat(@round(value))), unit }) catch "?";
    const slider: Widget = .{ .kind = .{ .slider = .{ .value = value, .min = min, .max = max, .step = step, .owner = out, .on_change = on_change } } };
    const row = panel.sliderRow(&out.px[idx].group_children, &out.px[idx].header_children, label_text, slider, formatted);
    const edit_name: ?[]const u8 = switch (idx) {
        px_chrome_height => "chrome_height_value",
        px_chrome_control_gap => "chrome_control_gap_value",
        px_window_gap => "window_gap_value",
        else => null,
    };
    if (edit_name) |name| out.px[idx].editor.bind(&out.px[idx].header_children, name, unit);
    return row;
}

/// Comptime-specialized `on_change` handler for `Section.px[idx]`, writing
/// straight to `theme.global.<field>`. Each (idx, field) instantiation is a
/// distinct function; the callback owner identifies the section.
/// `taskbar_geometry` picks
/// which of applyThemeChange's two taskbar-refresh paths to use: the
/// fields that resize taskbar items (taskbar_size, chip_width, chip_gap,
/// start_button_gap, start_button_icon_size) need the full relayout since
/// they can change item sizes without changing `bar.box.height`, the only
/// thing the cheap height-guarded refresh notices; the start-menu-popup
/// padding fields don't touch taskbar geometry at all.
pub fn PxHandler(comptime idx: usize, comptime field: []const u8, comptime taskbar_geometry: bool) type {
    return UnitHandler(idx, field, taskbar_geometry, "px");
}

pub fn UnitHandler(comptime idx: usize, comptime field: []const u8, comptime taskbar_geometry: bool, comptime unit: []const u8) type {
    return struct {
        pub fn changed(owner: ?*anyopaque, _: usize, value: f32) void {
            const self = section(owner);
            @field(theme.global, field) = value;
            const formatted = std.fmt.bufPrint(&self.px[idx].value_buf, "{d}" ++ unit, .{@as(i32, @intFromFloat(@round(value)))}) catch "?";
            self.px[idx].updateValue(formatted);
            applyThemeChangeImpl(section(owner), taskbar_geometry);
        }
    };
}

pub fn build(out: *Section, cc: *panel.ControlCenter) void {
    out.item_drag = null;
    out.cc = cc;
    _ = out.arena.reset(.free_all);
    const tokens = theme.global;
    const server = out.cc.server;
    const arena = out.arena.allocator();

    const matched_index = buildThemeRows(out, arena);

    buildWallpaper(out, arena);

    const pal = panel.palette();
    buildColorRows(out, arena, pal);

    const drag_scale_row = buildBehaviorRows(out, pal);
    buildEffectRows(out, pal);

    buildFontRows(out, arena, tokens, pal);

    buildChromeRow(out, tokens);

    const inactive_opacity_row = inactiveOpacityRow(out);

    const terminal_opacity_row = terminalOpacityRow(out);

    const gap_val: f32 = @floatFromInt(@min(out.cc.server.config.compositor.windowGap(), max_window_gap));
    const window_gap_row = pxGroup(out, px_window_gap, i18n.tr("Snapped window gap"), gap_val, 0, max_window_gap, 1, &onWindowGapChanged);
    out.px[px_window_gap].header_children[0].name = "window_gap";

    const projection_section = @import("appearance_projection.zig").build(out);
    const taskbar_section = buildTaskbarSection(out, tokens, pal);

    const start_menu_section = buildStartMenuSection(out, arena, tokens, pal);

    const pack_controls = buildThemePackRows(out, arena, server, matched_index);
    buildDockRows(out, server);
    var integration = out.toolkit_integration.build(cc, .app_integration, i18n.tr("App color integration"), .{
        .kind = .container,
        .direction = .column,
        .gap = panel.metrics.row_gap,
        .width = .{ .percent = 1 },
        .children = out.app_colors_children[0..out.app_colors_len],
    });
    integration.width = .{ .percent = 1 };
    out.window_detail_rows = .{
        out.chrome_group_children[1], out.chrome_group_children[2], out.chrome_group_children[3],
        inactive_opacity_row,         terminal_opacity_row,
    };
    const advanced_windows = out.window_advanced.advanced(cc, .window_chrome, .{
        .kind = .container,
        .direction = .column,
        .gap = panel.metrics.row_gap,
        .width = .{ .percent = 1 },
        .children = &out.window_detail_rows,
    });
    out.animation_detail_rows = .{ panel.settingRow(&out.anim_speed_row_children), drag_scale_row };
    const advanced_animation = out.animation_advanced.advanced(cc, .animation, .{
        .kind = .container,
        .direction = .column,
        .gap = panel.metrics.row_gap,
        .width = .{ .percent = 1 },
        .children = &out.animation_detail_rows,
    });
    out.row_storage = .{
        pack_controls,
        panel.settingRow(&out.icon_theme_row),
        panel.settingRow(&out.theme_row_children),
        panel.settingRow(&out.taskbar_theme_row_children),
        integration,
        panel.settingRow(&out.dark_row_children),
        .{ .kind = .container, .direction = .column, .gap = 12, .children = &out.wallpaper_children },
        panel.settingRow(&out.splash_row_children),
        panel.settingRow(&out.dodge_row_children),
        panel.settingRow(&out.anim_enabled_row_children),
        advanced_animation,
        panel.settingRow(&out.reduced_motion_row_children),
        .{ .kind = .container, .direction = .column, .gap = 8, .children = &out.focus_zoom_children },
        panel.settingRow(&out.switcher_style_children),
        panel.settingRow(&out.drag_feedback_children),
        panel.settingRow(&out.effect_row_children[0]),
        panel.settingRow(&out.effect_row_children[1]),
        panel.settingRow(&out.effect_row_children[3]),
        panel.settingRow(&out.effect_row_children[9]),
        panel.settingRow(&out.effect_row_children[10]),
        panel.settingRow(&out.move_smoke_color_row),
        panel.settingRow(&out.effect_row_children[4]),
        panel.settingRow(&out.effect_row_children[5]),
        panel.settingRow(&out.effect_row_children[7]),
        panel.settingRow(&out.effect_row_children[8]),
        panel.settingRow(&out.effect_row_children[11]),
        panel.settingRow(&out.effect_row_children[6]),
        panel.settingRow(&out.smoke_color_row),
        panel.settingRow(&out.effect_row_children[2]),
        .{ .kind = .container, .direction = .column, .gap = 8, .width = .{ .percent = 1 }, .children = &out.cursor_row_children },
        panel.settingRow(&out.cursor_appearance_children),
        panel.settingRow(&out.cursor_hand_children),
        panel.settingRow(&out.family_row_children),
        panel.settingRow(&out.font_row_children),
        panel.settingRow(&out.font_rendering_children),
        panel.settingRow(&out.radius_row_children),
        panel.settingRow(&out.shadow_row_children),
        panel.settingRow(&out.glow_row_children),
        panel.settingRow(&out.button_hover_glow_row_children),
        panel.settingRow(&out.button_underglow_row_children),
        panel.settingRow(&out.button_underglow_style_children),
        panel.settingRow(&out.chrome_position_children),
        panel.settingRow(&out.titlebar_visibility_children),
        panel.settingRow(&out.tab_position_children),
        panel.settingRow(&out.stack_position_children),
        panel.settingRow(&out.other_app_chrome_children),
        out.chrome_group_children[0],
        advanced_windows,
        panel.settingRow(&out.dim_row_children),
        window_gap_row,
        pxGroup(out, px_scrollbar_width, i18n.tr("Scrollbar width"), tokens.scrollbar_width, 4, 24, 1, &PxHandler(px_scrollbar_width, "scrollbar_width", false).changed),
        .{ .kind = .container, .direction = .column, .gap = 8, .children = &out.dialog_button_order_group },
        .{ .kind = .container, .direction = .column, .gap = 8, .children = &out.window_controls_group },
        panel.settingRow(&out.window_grid_children),
        .{ .kind = .container, .direction = .column, .gap = 12, .children = &out.dock_group_children },
        taskbar_section,
        start_menu_section,
        projection_section,
        @import("appearance_materials.zig").build(out),
    };
    var at: usize = 0;
    for (groups, &out.group_cards) |group, *card| {
        const start = at;
        if (group.title) |title| {
            out.group_storage[at] = panel.sectionTitle(title.get());
            at += 1;
        }
        for (group.rows) |row| {
            out.group_storage[at] = out.row_storage[@backingInt(row)];
            at += 1;
        }
        // An untitled group is one row that brings its own title.
        card.* = if (group.title == null) out.group_storage[start] else .{ .kind = .container, .direction = .column, .gap = panel.metrics.row_gap, .children = out.group_storage[start..at] };
        card.grid_span = group.full_width;
    }
    out.top_children = .{
        .{ .kind = .{ .text = .{ .content = i18n.tr("APPEARANCE"), .font_size = theme.global.app_heading_size, .weight = 700, .color = pal.dim } } },
        .{ .kind = .container, .direction = .column, .gap = 12, .children = &out.group_cards },
    };
    out.root = .{ .kind = .container, .direction = .column, .gap = 8, .children = &out.top_children };
}

const appearance_rows = @import("appearance_rows.zig");
const buildThemeRows = appearance_rows.buildThemeRows;
const buildColorRows = appearance_rows.buildColorRows;
const buildBehaviorRows = appearance_rows.buildBehaviorRows;
const buildEffectRows = appearance_rows.buildEffectRows;
const buildFontRows = appearance_rows.buildFontRows;
const buildChromeRow = appearance_rows.buildChromeRow;
const inactiveOpacityRow = appearance_rows.inactiveOpacityRow;
const terminalOpacityRow = appearance_rows.terminalOpacityRow;

const appearance_sections = @import("appearance_sections.zig");
const buildTaskbarSection = appearance_sections.buildTaskbarSection;
const buildStartMenuSection = appearance_sections.buildStartMenuSection;
const buildThemePackRows = appearance_sections.buildThemePackRows;
const buildDockRows = appearance_sections.buildDockRows;

pub const strip_index = 1;

/// `row_storage`, in the order `build` fills it.
pub const Row = enum {
    theme_pack,
    icon_theme,
    theme,
    taskbar_theme,
    app_colors,
    dark_mode,
    wallpaper,
    launch_splash,
    dodge_file_drags,
    animations,
    animation_speed,
    reduced_motion,
    focus_zoom,
    switcher_style,
    drag_feedback,
    effect_window_move,
    effect_window_resize,
    window_cloth,
    ghost_trails,
    move_smoke,
    move_smoke_color,
    liquid_collisions,
    underwater,
    crt_power_on,
    crt_shutdown,
    open_smoke,
    close_smoke,
    smoke_color,
    effect_window_minimize,
    cursor,
    cursor_appearance,
    cursor_hand,
    font_family,
    font_size,
    font_rendering,
    radius,
    shadow,
    edge_glow,
    button_hover_glow,
    button_underglow,
    button_underglow_style,
    chrome_position,
    titlebar_visibility,
    tab_position,
    stack_position,
    other_app_chrome,
    chrome_height,
    window_advanced,
    inactive_dim,
    window_gap,
    scrollbar_width,
    dialog_button_order,
    window_controls,
    window_grid,
    dock,
    taskbar,
    start_menu,
    projection,
    popup_material,
};
pub const row_count = @typeInfo(Row).@"enum".field_names.len;

pub const groups = [_]struct { title: ?i18n.Message, rows: []const Row, full_width: bool = false }{
    .{ .title = i18n.msg("Themes & colors"), .rows = &.{ .theme, .taskbar_theme, .theme_pack, .icon_theme, .dark_mode, .app_colors } },
    .{ .title = i18n.msg("Wallpaper"), .rows = &.{.wallpaper} },
    .{ .title = i18n.msg("Windows"), .full_width = true, .rows = &.{ .radius, .shadow, .edge_glow, .button_hover_glow, .button_underglow, .button_underglow_style, .inactive_dim, .window_gap, .scrollbar_width, .dialog_button_order } },
    .{ .title = i18n.msg("Window Chrome"), .full_width = true, .rows = &.{ .window_controls, .window_grid, .chrome_position, .titlebar_visibility, .tab_position, .stack_position, .other_app_chrome, .chrome_height, .window_advanced } },
    .{ .title = i18n.msg("Fonts & cursor"), .rows = &.{ .font_family, .font_size, .font_rendering, .cursor, .cursor_appearance, .cursor_hand } },
    .{ .title = i18n.msg("Motion & feedback"), .rows = &.{ .animations, .reduced_motion, .focus_zoom, .switcher_style, .drag_feedback, .dodge_file_drags, .launch_splash, .animation_speed } },
    .{ .title = i18n.msg("Moving and resizing windows"), .rows = &.{ .window_cloth, .ghost_trails, .move_smoke, .move_smoke_color, .liquid_collisions, .underwater, .effect_window_move, .effect_window_resize } },
    .{ .title = i18n.msg("Showing and hiding windows"), .rows = &.{ .crt_power_on, .crt_shutdown, .open_smoke, .close_smoke, .smoke_color, .effect_window_minimize } },
    .{ .title = null, .rows = &.{.dock} },
    .{ .title = null, .rows = &.{.popup_material} },
    .{ .title = null, .rows = &.{.taskbar}, .full_width = true },
    .{ .title = null, .rows = &.{.projection} },
    .{ .title = null, .rows = &.{.start_menu} },
};

comptime {
    // Every row is shown exactly once.
    var seen = @as([row_count]bool, @splat(false));
    for (groups) |group| for (group.rows) |row| {
        if (seen[@backingInt(row)]) @compileError("row in two groups: " ++ @tagName(row));
        seen[@backingInt(row)] = true;
    };
    for (seen, 0..) |shown, i| if (!shown) @compileError("row in no group: " ++ @tagName(@as(Row, @fromBackingInt(@intCast(i)))));
}
