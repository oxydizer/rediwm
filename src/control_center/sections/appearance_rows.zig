//! Building the Appearance page's rows: themes and colors, motion and feedback, fonts and cursor, and window chrome.

const i18n = @import("i18n");
const std = @import("std");
const layout = @import("ui").layout;
const theme = @import("ui").theme;
const theme_presets = @import("config").theme_pack;
const Widget = layout.Widget;
const panel = @import("../panel.zig");
const loader = @import("config").loader;
const cursor_theme = @import("../../cursor_theme.zig");
const appearance_colors = @import("appearance_colors.zig");
const appearance_themes = @import("appearance_themes.zig");
const appearance_chrome = @import("appearance_chrome.zig");
const appColorsNote = appearance_colors.appColorsNote;
const onApplyAppColors = appearance_colors.onApplyAppColors;
const onThemePicked = appearance_themes.onThemePicked;
const onTaskbarThemePicked = appearance_themes.onTaskbarThemePicked;
const onFontFamilyChanged = appearance_chrome.onFontFamilyChanged;
const onFontSizeChanged = appearance_chrome.onFontSizeChanged;
const onRadiusChanged = appearance_chrome.onRadiusChanged;
const onShadowChanged = appearance_chrome.onShadowChanged;
const onBorderGlowChanged = appearance_chrome.onBorderGlowChanged;
const onButtonHoverGlowChanged = appearance_chrome.onButtonHoverGlowChanged;
const onChromeOpacityChanged = appearance_chrome.onChromeOpacityChanged;
const onChromeDarknessChanged = appearance_chrome.onChromeDarknessChanged;
const onInactiveDimChanged = appearance_chrome.onInactiveDimChanged;
const onInactiveOpacityChanged = appearance_chrome.onInactiveOpacityChanged;
const onTerminalOpacityChanged = appearance_chrome.onTerminalOpacityChanged;
const onFocusZoomChanged = appearance_chrome.onFocusZoomChanged;
const onDragFeedbackChanged = appearance_chrome.onDragFeedbackChanged;
const onDragScaleChanged = appearance_chrome.onDragScaleChanged;
const onAnimationsEnabledChanged = appearance_chrome.onAnimationsEnabledChanged;
const onAnimSpeedChanged = appearance_chrome.onAnimSpeedChanged;
const onReducedMotionChanged = appearance_chrome.onReducedMotionChanged;
const onCursorThemePicked = appearance_chrome.onCursorThemePicked;
const onCursorAppearanceChanged = appearance_chrome.onCursorAppearanceChanged;
const onCursorHandChanged = appearance_chrome.onCursorHandChanged;
const onDarkModeChanged = appearance_chrome.onDarkModeChanged;
const onSplashStartupChanged = appearance_chrome.onSplashStartupChanged;
const onDodgeFileDragsChanged = appearance_chrome.onDodgeFileDragsChanged;
const EffectToggle = appearance_chrome.EffectToggle;
const appearance = @import("appearance.zig");
const segmented_width = appearance.segmented_width;
/// Three styles, the longest "Cover flow", need more than the usual control's
/// third of 180 px each, in English and the translations alike.
const switcher_style_width: f32 = 300;
const dialog_button_order_width: f32 = 260;
const font_values = appearance.font_values;
const font_labels = appearance.font_labels;
const radius_labels = appearance.radius_labels;
const shadow_size_values = appearance.shadow_size_values;
const shadow_labels = appearance.shadow_labels;
const anim_speed_values = appearance.anim_speed_values;
const anim_speed_labels = appearance.anim_speed_labels;
const reduced_motion_labels = appearance.reduced_motion_labels;
const focus_zoom_labels = appearance.focus_zoom_labels;
const focus_zoom_descriptions = appearance.focus_zoom_descriptions;
const indexOfReducedMotion = appearance.indexOfReducedMotion;
const px_chrome_height = appearance.px_chrome_height;
const px_chrome_control_gap = appearance.px_chrome_control_gap;
const Section = appearance.Section;
const indexOfNearest = appearance.indexOfNearest;
const labelWidget = appearance.labelWidget;
const pillWidget = appearance.pillWidget;
const pxGroup = appearance.pxGroup;
const PxHandler = appearance.PxHandler;

/// The theme and taskbar theme pickers; returns the matched preset.
pub fn buildThemeRows(out: *Section, arena: std.mem.Allocator) ?usize {
    out.presets = theme_presets.pickerList(arena, out.cc.server.io, out.cc.server.environ, out.cc.server.config.path, out.cc.server.config.theme_base) catch &.{};
    var preset_labels: [][]const u8 = &.{};
    var matched_index: ?usize = null;
    if (arena.alloc([]const u8, out.presets.len)) |labels| {
        preset_labels = labels;
        for (out.presets, 0..) |preset, i| {
            preset_labels[i] = preset.name;
            if (std.mem.eql(u8, preset.id, out.cc.server.config.theme_base)) matched_index = i;
        }
    } else |_| {}
    out.theme_row_children = .{
        labelWidget(i18n.tr("Theme")),
        .{
            .name = "theme",
            .kind = .{ .select = .{
                .labels = preset_labels,
                .selected = matched_index,
                .placeholder = i18n.tr("Custom"),
                .disabled = preset_labels.len == 0,
                .owner = out,
                .on_change = &onThemePicked,
            } },
            .width = .{ .fixed = segmented_width },
        },
    };

    // The same presets for the taskbar alone, led by a choice that follows
    // the theme above. Its tokens are compared, not the whole theme.
    var taskbar_labels: [][]const u8 = &.{};
    var taskbar_selected: ?usize = null;
    if (arena.alloc([]const u8, out.presets.len + 1)) |labels| {
        taskbar_labels = labels;
        labels[0] = i18n.tr("Same as theme");
        if (theme.taskbar_override == null) taskbar_selected = 0;
        for (out.presets, 1..) |preset, i| {
            labels[i] = preset.name;
            const chosen = theme.taskbar_override orelse continue;
            if (taskbar_selected != null) continue;
            const parsed = preset.tokens;
            if (theme.taskbarTokensEql(parsed, chosen)) taskbar_selected = i;
        }
    } else |_| {}
    out.taskbar_theme_row_children = .{
        labelWidget(i18n.tr("Taskbar theme")),
        .{
            .name = "taskbar_theme",
            .kind = .{ .select = .{
                .labels = taskbar_labels,
                .selected = taskbar_selected,
                .placeholder = i18n.tr("Custom"),
                .disabled = taskbar_labels.len == 0,
                .owner = out,
                .on_change = &onTaskbarThemePicked,
            } },
            .width = .{ .fixed = segmented_width },
        },
    };
    return matched_index;
}

/// The app color buttons and the dark mode toggle.
pub fn buildColorRows(out: *Section, arena: std.mem.Allocator, pal: theme.Theme) void {
    const following = out.cc.server.config.compositor.follow_app_colors;
    const busy = out.cc.server.state.app_colors.busy;
    out.follow_colors_children = .{
        labelWidget(i18n.tr("Follow RediWM application colors")),
        .{ .name = "follow_app_colors", .kind = .{ .toggle = .{ .on = following, .owner = out, .on_change = &appearance_colors.onFollowChanged } } },
    };
    out.app_colors_buttons = .{
        .{ .name = "apply_gtk_colors", .kind = .{ .button = .{ .label = i18n.tr("Apply GTK colors"), .owner = out, .id = 0, .on_click = &onApplyAppColors, .state = if (busy) .disabled else .idle } }, .width = .{ .flex = 1 }, .height = .{ .fixed = 32 } },
        .{ .name = "apply_qt_colors", .kind = .{ .button = .{ .label = i18n.tr("Apply Qt colors"), .owner = out, .id = 1, .on_click = &onApplyAppColors, .state = if (busy) .disabled else .idle } }, .width = .{ .flex = 1 }, .height = .{ .fixed = 32 } },
    };
    const follow_row = panel.settingRow(&out.follow_colors_children);
    const note = appColorsNote(out, arena, pal.dim);
    // Following keeps both toolkits current; a manual GTK snapshot would pin
    // newly started apps to its colors, so the buttons exist only when off.
    out.app_colors_children = if (following)
        .{ follow_row, note, undefined, undefined }
    else
        .{ follow_row, .{ .kind = .container, .direction = .row, .gap = panel.metrics.row_gap, .children = &out.app_colors_buttons }, note, undefined };
    out.app_colors_len = if (following) 2 else 3;
    const dark_mode = out.cc.server.config.compositor.dark_mode;
    out.dark_label_children = .{
        .{ .kind = .{ .text = .{ .content = i18n.tr("Dark mode"), .font_size = theme.global.app_text_size, .weight = 600, .color = pal.fg } } },
        .{ .kind = .{ .text = .{ .content = i18n.tr("Apps and web pages"), .font_size = theme.global.settings_description_size, .color = pal.dim } } },
    };
    out.dark_row_children = .{
        // Flex like the other rows' text labels: an auto-width column is only
        // as wide as its measured text, which fractional scales ellipsize.
        .{ .kind = .container, .direction = .column, .gap = 2, .width = .{ .flex = 1 }, .children = &out.dark_label_children },
        .{ .name = "dark_mode", .kind = .{ .toggle = .{ .on = dark_mode, .owner = out, .on_change = &onDarkModeChanged } } },
    };
}

/// Launch splash, file-drag dodge, inactive dimming, animations, focus zoom and drag feedback.
pub fn buildBehaviorRows(out: *Section, pal: theme.Theme) Widget {
    const splash_on = out.cc.server.config.compositor.placeholder_delay_ms > 0;
    out.splash_label_children = .{
        .{ .kind = .{ .text = .{ .content = i18n.tr("Show launch splash"), .font_size = theme.global.app_text_size, .weight = 600, .color = pal.fg } } },
        .{ .kind = .{ .text = .{ .content = i18n.tr("Brief placeholder while apps start"), .font_size = theme.global.settings_description_size, .color = pal.dim } } },
    };
    out.splash_row_children = .{
        .{ .kind = .container, .direction = .column, .gap = 2, .width = .{ .flex = 1 }, .children = &out.splash_label_children },
        .{ .name = "launch_splash", .kind = .{ .toggle = .{ .on = splash_on, .owner = out, .on_change = &onSplashStartupChanged } } },
    };

    const dodge_on = out.cc.server.config.compositor.dodge_file_drags;
    out.dodge_label_children = .{
        .{ .kind = .{ .text = .{ .content = i18n.tr("Move file manager aside"), .font_size = theme.global.app_text_size, .weight = 600, .color = pal.fg } } },
        .{ .kind = .{ .text = .{ .content = i18n.tr("While dragging a file out of it"), .font_size = theme.global.settings_description_size, .color = pal.dim } } },
    };
    out.dodge_row_children = .{
        .{ .kind = .container, .direction = .column, .gap = 2, .width = .{ .flex = 1 }, .children = &out.dodge_label_children },
        .{ .name = "dodge_file_drags", .kind = .{ .toggle = .{ .on = dodge_on, .owner = out, .on_change = &onDodgeFileDragsChanged } } },
    };

    out.dim_label_children = .{
        .{ .kind = .{ .text = .{ .content = i18n.tr("Dim inactive windows"), .font_size = theme.global.app_text_size, .weight = 600, .color = pal.fg } } },
        .{ .kind = .{ .text = .{ .content = i18n.tr("Slightly darken and mute windows that are not focused"), .font_size = theme.global.settings_description_size, .color = pal.dim } } },
    };
    out.dim_row_children = .{
        .{ .kind = .container, .direction = .column, .gap = 2, .width = .{ .flex = 1 }, .children = &out.dim_label_children },
        .{ .name = "inactive_dim", .kind = .{ .toggle = .{ .on = out.cc.server.config.compositor.inactive_dim, .owner = out, .on_change = &onInactiveDimChanged } } },
    };

    const anim_enabled = out.cc.server.config.animations.enabled;
    out.anim_enabled_label_children = .{
        .{ .kind = .{ .text = .{ .content = i18n.tr("Animations"), .font_size = theme.global.app_text_size, .weight = 600, .color = pal.fg } } },
        .{ .kind = .{ .text = .{ .content = i18n.tr("Window and panel transitions"), .font_size = theme.global.settings_description_size, .color = pal.dim } } },
    };
    out.anim_enabled_row_children = .{
        .{ .kind = .container, .direction = .column, .gap = 2, .width = .{ .flex = 1 }, .children = &out.anim_enabled_label_children },
        .{ .name = "animations", .kind = .{ .toggle = .{ .on = anim_enabled, .owner = out, .on_change = &onAnimationsEnabledChanged } } },
    };

    const anim_speed = out.cc.server.config.animations.speed;
    out.anim_speed_row_children = .{
        labelWidget(i18n.tr("Animation speed")),
        .{
            .name = "anim_speed",
            .kind = .{ .segmented = .{ .labels = &anim_speed_labels, .selected = indexOfNearest(&anim_speed_values, anim_speed), .owner = out, .on_change = &onAnimSpeedChanged } },
            .width = .{ .fixed = segmented_width },
        },
    };

    const reduced_motion = out.cc.server.config.animations.reduced_motion;
    out.reduced_motion_row_children = .{
        labelWidget(i18n.tr("Reduced motion")),
        .{
            .name = "reduced_motion",
            .kind = .{ .segmented = .{ .labels = panel.translatedLabels(&reduced_motion_labels), .selected = indexOfReducedMotion(reduced_motion), .owner = out, .on_change = &onReducedMotionChanged } },
            .width = .{ .fixed = segmented_width },
        },
    };

    const focus_zoom = out.cc.server.config.compositor.focus_zoom;
    out.focus_zoom_children = .{
        labelWidget(i18n.tr("Window switching zoom")),
        .{ .name = "focus_zoom", .kind = .{ .segmented = .{ .labels = panel.translatedLabels(&focus_zoom_labels), .selected = @backingInt(focus_zoom), .owner = out, .on_change = &onFocusZoomChanged } }, .width = .{ .percent = 1 } },
        .{ .kind = .{ .text = .{ .content = focus_zoom_descriptions[@backingInt(focus_zoom)].get(), .font_size = theme.global.settings_description_size, .color = pal.dim } } },
    };

    out.switcher_style_children = .{
        labelWidget(i18n.tr("Window switcher")),
        .{
            .name = "switcher_style",
            .kind = .{ .segmented = .{ .labels = panel.translatedLabels(&.{ i18n.msg("Linear"), i18n.msg("Circular"), i18n.msg("Cover flow") }), .selected = @backingInt(out.cc.server.config.compositor.switcher_style), .owner = out, .on_change = &appearance_chrome.onSwitcherStyleChanged } },
            .width = .{ .fixed = switcher_style_width },
        },
    };

    // A visual example rather than "leading"/"trailing": the two orders
    // spelled with the dialog buttons' own translated labels.
    for ([2][2][]const u8{ .{ i18n.tr("Cancel"), i18n.tr("OK") }, .{ i18n.tr("OK"), i18n.tr("Cancel") } }, &out.dialog_button_order_labels, &out.dialog_button_order_label_buf) |pair, *label, *buf| {
        label.* = i18n.fmt(buf, i18n.tr("{first}, {second}"), .{ .first = pair[0], .second = pair[1] }) catch pair[0];
    }
    out.dialog_button_order_children = .{
        labelWidget(i18n.tr("Dialog buttons")),
        .{
            .name = "dialog_button_order",
            .kind = .{ .segmented = .{ .labels = &out.dialog_button_order_labels, .selected = @backingInt(out.cc.server.config.compositor.dialog_button_order), .owner = out, .on_change = &appearance_chrome.onDialogButtonOrderChanged } },
            .width = .{ .fixed = dialog_button_order_width },
        },
    };
    out.dialog_button_order_group = .{
        panel.settingRow(&out.dialog_button_order_children),
        .{ .kind = .{ .text = .{ .content = i18n.tr("Qt apps that RediWM colors and some GTK 3 dialogs follow this too. GTK 4 apps always show Cancel, OK."), .font_size = theme.global.settings_description_size, .color = pal.dim } } },
    };

    out.window_controls_labels = .{ i18n.tr("Buttons"), i18n.tr("Border") };
    out.window_controls_children = .{
        labelWidget(i18n.tr("Window controls")),
        .{
            .name = "window_controls",
            .kind = .{ .segmented = .{ .labels = &out.window_controls_labels, .selected = @backingInt(out.cc.server.config.compositor.window_controls), .owner = out, .on_change = &appearance_chrome.onWindowControlsChanged } },
            .width = .{ .fixed = segmented_width },
        },
    };
    out.window_controls_group = .{
        panel.settingRow(&out.window_controls_children),
        .{ .kind = .{ .text = .{ .content = i18n.tr("Border: click a window's edge to tile, maximize or minimize it; drag the edge to move it."), .font_size = theme.global.settings_description_size, .color = pal.dim } } },
    };
    const compositor = &out.cc.server.config.compositor;
    out.window_grid_children = .{
        labelWidget(i18n.tr("Super+click opens the window grid")),
        .{ .name = "window_grid", .kind = .{ .toggle = .{ .on = compositor.window_grid orelse (compositor.window_controls == .border), .owner = out, .on_change = &appearance_chrome.onWindowGridChanged } } },
    };

    out.drag_feedback_children = .{
        labelWidget(i18n.tr("Drag feedback")),
        .{ .name = "drag_feedback", .kind = .{ .toggle = .{ .on = out.cc.server.config.compositor.drag_feedback, .owner = out, .on_change = &onDragFeedbackChanged } } },
    };
    const drag_scale = out.cc.server.config.compositor.drag_scale;
    const drag_formatted = std.fmt.bufPrint(&out.drag_scale_value_buf, "{d:.3}×", .{drag_scale}) catch "?";
    return panel.sliderRow(&out.drag_scale_children, &out.drag_scale_header_children, i18n.tr("Drag lift scale"), .{
        .name = "drag_scale",
        .kind = .{ .slider = .{
            .value = drag_scale,
            .min = loader.drag_scale_min,
            .max = loader.drag_scale_max,
            .step = 0.001,
            .owner = out,
            .on_change = &onDragScaleChanged,
        } },
    }, drag_formatted);
}

const smoke_labels = [_]i18n.Message{ i18n.msg("Window text"), i18n.msg("Window background"), i18n.msg("Accent"), i18n.msg("Alert"), i18n.msg("Black") };

pub fn MotionToggle(comptime key: []const u8) type {
    return struct {
        pub fn changed(owner: ?*anyopaque, _: usize, on: bool) void {
            const server = @import("appearance_dock.zig").section(owner).cc.server;
            @import("../../config_runtime/save_jobs.zig").queueWith(server, @import("config").setting_save.saveCompositor, .{ key, on }, .{}, on, saved) catch |err| saved(server, on, err);
        }

        fn saved(server: *@import("../Host.zig"), enabled: bool, result: anyerror!void) void {
            result catch |err| {
                std.log.warn("could not save " ++ key ++ ": {}", .{err});
                if (server.input.open_control_center) |cc| cc.refresh();
                return;
            };
            @field(server.config.compositor, key) = enabled;
        }
    };
}

fn smokeColorRow(out: *Section, comptime key: []const u8, label: []const u8) [2]Widget {
    const color = @field(out.cc.server.config.compositor, key);
    return .{
        labelWidget(label),
        .{ .name = key, .kind = .{ .select = .{ .labels = panel.translatedLabels(&smoke_labels), .selected = @backingInt(color), .owner = out, .on_change = &appearance_chrome.ChromeSetting(key).changed } } },
    };
}

pub fn buildEffectRows(out: *Section, pal: theme.Theme) void {
    const config = out.cc.server.config.compositor;
    out.smoke_color_row = smokeColorRow(out, "smoke_color", i18n.tr("Smoke color"));
    out.move_smoke_color_row = smokeColorRow(out, "move_smoke_color", i18n.tr("Drag smoke color"));
    const effects = out.cc.server.config.effects;
    const rows = .{
        .{ "effect_window_move", i18n.msg("Glow while moving windows"), effects.window_move.enabled, &EffectToggle(.window_move).changed },
        .{ "effect_window_resize", i18n.msg("Glow while resizing windows"), effects.resize().enabled, &EffectToggle(.window_resize).changed },
        .{ "effect_window_minimize", i18n.msg("Filament glow when minimizing windows"), effects.minimize().enabled, &EffectToggle(.window_minimize).changed },
        .{ "window_cloth", i18n.msg("Cloth"), config.window_cloth, &MotionToggle("window_cloth").changed, i18n.msg("Let the loose edges trail behind the pointer") },
        .{ "liquid_collisions", i18n.msg("Liquid collisions"), config.liquid_collisions, &MotionToggle("liquid_collisions").changed, i18n.msg("Send a ripple through neighboring windows") },
        .{ "underwater", i18n.msg("Underwater"), config.underwater, &MotionToggle("underwater").changed, i18n.msg("Send ripples from every edge of a moving window") },
        .{ "close_smoke", i18n.msg("Smoke when closing windows"), config.close_smoke, &MotionToggle("close_smoke").changed, i18n.msg("Dissolve the window into smoke that sweeps downward") },
        .{ "crt_power_on", i18n.msg("CRT power-on"), config.crt_power_on, &MotionToggle("crt_power_on").changed, i18n.msg("Expand a glowing dot into a line, then open or restore the window") },
        .{ "crt_shutdown", i18n.msg("CRT shutdown"), config.crt_shutdown, &MotionToggle("crt_shutdown").changed, i18n.msg("Collapse to a line and dot on close or minimize instead of smoke or glow") },
        .{ "ghost_trails", i18n.msg("Ghost trails"), config.ghost_trails, &MotionToggle("ghost_trails").changed, i18n.msg("Leave four fading copies behind fast drags") },
        .{ "move_smoke", i18n.msg("Smoke while moving windows"), config.move_smoke, &MotionToggle("move_smoke").changed, i18n.msg("Turn the window into smoke and reform it as movement slows") },
        .{ "open_smoke", i18n.msg("Smoke when opening windows"), config.open_smoke, &MotionToggle("open_smoke").changed, i18n.msg("Gather smoke from below into the opening window") },
    };
    inline for (rows, 0..) |row, i| {
        out.effect_label_children[i] = .{
            .{ .kind = .{ .text = .{ .content = row[1].get(), .font_size = theme.global.app_text_size, .weight = 600, .color = pal.fg } } },
            .{ .kind = .{ .text = .{ .content = if (row.len > 4) row[4].get() else i18n.tr("Needs Animations to be on"), .font_size = theme.global.settings_description_size, .color = pal.dim } } },
        };
        out.effect_row_children[i] = .{
            .{ .kind = .container, .direction = .column, .gap = 2, .width = .{ .flex = 1 }, .children = &out.effect_label_children[i] },
            .{ .name = row[0], .kind = .{ .toggle = .{ .on = row[2], .owner = out, .on_change = row[3] } } },
        };
    }
}

/// The UI font, cursor theme, font size, radius, shadow, edge glow and button hover glow rows.
pub fn buildFontRows(out: *Section, arena: std.mem.Allocator, tokens: theme.Theme, pal: theme.Theme) void {
    if (out.font_families == null) {
        out.font_families = @import("ui").font_fallback.listFamilies(out.font_arena.allocator()) catch null;
    }
    const families = out.font_families orelse &.{};
    var family_index: ?usize = null;
    for (families, 0..) |family, i| {
        if (std.ascii.eqlIgnoreCase(family, tokens.font)) {
            family_index = i;
            break;
        }
    }
    out.family_row_children = .{
        labelWidget(i18n.tr("UI font")),
        .{
            .name = "font",
            .kind = .{ .select = .{
                .labels = families,
                .selected = family_index,
                .placeholder = arena.dupe(u8, tokens.font) catch i18n.tr("Current font"),
                .disabled = families.len == 0,
                .owner = out,
                .on_change = &onFontFamilyChanged,
            } },
            .width = .{ .fixed = segmented_width },
        },
    };
    if (out.cursor_themes == null) {
        out.cursor_themes = cursor_theme.list(out.font_arena.allocator(), out.cc.server.io) catch null;
    }
    const hypr = out.cc.server.state.hyprcursor_available;
    const picker: cursor_theme.PickerCache.View = if (out.cursor_themes) |installed|
        out.cursor_picker.get(out.font_arena.allocator(), installed, hypr) catch .{}
    else
        .{};
    const cursor_themes = picker.themes;
    const cursor_options = picker.options;
    var cursor_labels: [][]const u8 = &.{};
    if (arena.alloc([]const u8, cursor_options.len)) |labels| {
        for (cursor_options, labels) |option, *label| label.* = option.label(cursor_themes);
        cursor_labels = labels;
    } else |_| {}
    const active_cursor = cursor_theme.choiceFor(out.cc.server.cursorThemeName(), out.cc.server.hyprcursorThemeName());
    out.cursor_row_children = .{
        labelWidget(i18n.tr("Cursor theme")),
        .{
            .name = "cursor_theme",
            .kind = .{ .select = .{
                .labels = cursor_labels,
                .selected = cursor_theme.pickerIndex(cursor_options, active_cursor),
                .placeholder = arena.dupe(u8, active_cursor.id) catch i18n.tr("Current theme"),
                .disabled = cursor_labels.len == 0,
                // A save failure is retried by selecting the same family again.
                .notify_on_reselect = true,
                .owner = out,
                .id = @intFromBool(hypr),
                .on_change = &onCursorThemePicked,
            } },
            .width = .{ .percent = 1 },
            .height = .{ .fixed = panel.metrics.control_height },
        },
    };
    const active_variant = cursor_theme.variantFor(active_cursor.id);
    var can_toggle_appearance = false;
    var can_toggle_hand = false;
    if (active_variant) |variant| {
        const other_appearance: cursor_theme.Appearance = if (variant.appearance == .light) .dark else .light;
        const other_hand: cursor_theme.Hand = if (variant.hand == .right) .left else .right;
        can_toggle_appearance = cursor_theme.choiceForVariant(cursor_themes, .{
            .family = variant.family, .appearance = other_appearance, .hand = variant.hand,
        }) != null;
        can_toggle_hand = cursor_theme.choiceForVariant(cursor_themes, .{
            .family = variant.family, .appearance = variant.appearance, .hand = other_hand,
        }) != null;
    }
    out.cursor_appearance_children = .{
        labelWidget(i18n.tr("Cursor appearance")),
        if (can_toggle_appearance) .{
            .name = "cursor_appearance",
            .kind = .{ .segmented = .{
                .labels = panel.translatedLabels(&.{ i18n.msg("Light"), i18n.msg("Dark") }),
                .selected = @intFromEnum(active_variant.?.appearance),
                .owner = out,
                .id = @intFromBool(hypr),
                .on_change = &onCursorAppearanceChanged,
            } },
            .width = .{ .fixed = segmented_width },
        } else .{
            .name = "cursor_appearance_unavailable",
            .kind = .{ .text = .{ .content = i18n.tr("Unavailable"), .font_size = theme.global.app_text_size, .color = pal.dim } },
        },
    };
    out.cursor_hand_children = .{
        labelWidget(i18n.tr("Cursor handedness")),
        if (can_toggle_hand) .{
            .name = "cursor_hand",
            .kind = .{ .segmented = .{
                .labels = panel.translatedLabels(&.{ i18n.msg("Right"), i18n.msg("Left") }),
                .selected = @intFromEnum(active_variant.?.hand),
                .owner = out,
                .id = @intFromBool(hypr),
                .on_change = &onCursorHandChanged,
            } },
            .width = .{ .fixed = segmented_width },
        } else .{
            .name = "cursor_hand_unavailable",
            .kind = .{ .text = .{ .content = i18n.tr("Unavailable"), .font_size = theme.global.app_text_size, .color = pal.dim } },
        },
    };
    out.font_row_children = .{
        labelWidget(i18n.tr("Font size")),
        .{
            .name = "font_size",
            .kind = .{ .segmented = .{ .labels = panel.translatedLabels(&font_labels), .selected = indexOfNearest(&font_values, tokens.font_size), .owner = out, .on_change = &onFontSizeChanged } },
            .width = .{ .fixed = segmented_width },
        },
    };
    out.font_rendering_children = .{
        labelWidget(i18n.tr("Font rendering")),
        .{
            .name = "font_rendering",
            .kind = .{ .segmented = .{
                .labels = panel.translatedLabels(&.{ i18n.msg("Crisp"), i18n.msg("Balanced"), i18n.msg("Smooth") }),
                .selected = @intFromEnum(tokens.font_rendering),
                .owner = out,
                .on_change = &appearance_chrome.onFontRenderingChanged,
            } },
            .width = .{ .fixed = segmented_width },
        },
    };
    out.radius_row_children = .{
        labelWidget(i18n.tr("Radius")),
        .{
            .name = "radius",
            .kind = .{ .segmented = .{ .labels = panel.translatedLabels(&radius_labels), .selected = if (theme.radiusPreset(tokens)) |preset| @backingInt(preset) else radius_labels.len, .owner = out, .on_change = &onRadiusChanged } },
            .width = .{ .fixed = switcher_style_width },
        },
    };
    out.shadow_row_children = .{
        labelWidget(i18n.tr("Shadow")),
        .{
            .name = "shadow",
            .kind = .{ .segmented = .{ .labels = panel.translatedLabels(&shadow_labels), .selected = indexOfNearest(&shadow_size_values, tokens.shadow_size), .owner = out, .on_change = &onShadowChanged } },
            .width = .{ .fixed = segmented_width },
        },
    };

    out.glow_label_children = .{
        .{ .kind = .{ .text = .{ .content = i18n.tr("Edge glow"), .font_size = theme.global.app_text_size, .weight = 600, .color = pal.fg } } },
        .{ .kind = .{ .text = .{ .content = i18n.tr("Light the active window's edge near the pointer"), .font_size = theme.global.settings_description_size, .color = pal.dim } } },
    };
    out.glow_row_children = .{
        .{ .kind = .container, .direction = .column, .gap = 2, .width = .{ .flex = 1 }, .children = &out.glow_label_children },
        .{ .name = "border_glow", .kind = .{ .toggle = .{ .on = tokens.border_glow_enabled, .owner = out, .on_change = &onBorderGlowChanged } } },
    };

    out.button_hover_glow_label_children = .{
        .{ .kind = .{ .text = .{ .content = i18n.tr("Interactive surface glow"), .font_size = theme.global.app_text_size, .weight = 600, .color = pal.fg } } },
        .{ .kind = .{ .text = .{ .content = i18n.tr("Light interactive control edges near the pointer"), .font_size = theme.global.settings_description_size, .color = pal.dim } } },
    };
    out.button_hover_glow_row_children = .{
        .{ .kind = .container, .direction = .column, .gap = 2, .width = .{ .flex = 1 }, .children = &out.button_hover_glow_label_children },
        .{ .name = "button_hover_glow", .kind = .{ .toggle = .{ .on = tokens.button_hover_glow_enabled, .owner = out, .on_change = &onButtonHoverGlowChanged } } },
    };
    const prefs = out.cc.server.config.compositor.buttonUnderglow();
    out.button_underglow_row_children = .{
        labelWidget(i18n.tr("Underglow")),
        .{ .name = "button_underglow_enabled", .kind = .{ .toggle = .{
            .on = prefs.enabled,
            .owner = out,
            .on_change = &appearance_chrome.onButtonUnderglowChanged,
        } } },
    };
    out.button_underglow_style_children = .{
        labelWidget(i18n.tr("Underglow style")),
        .{ .name = "button_underglow_style", .kind = .{ .select = .{
            .labels = panel.translatedLabels(&.{ i18n.msg("Theme Accent"), i18n.msg("Rainbow"), i18n.msg("Warm"), i18n.msg("Cool"), i18n.msg("Soft White") }),
            .selected = @backingInt(prefs.style),
            .owner = out,
            .on_change = &appearance_chrome.onButtonUnderglowStyleChanged,
        } }, .width = .{ .fixed = segmented_width } },
    };
}

/// Window chrome height, control gap, opacity and darkness.
pub fn buildChromeRow(out: *Section, tokens: theme.Theme) void {
    out.chrome_position_children = .{
        labelWidget(i18n.tr("Titlebar position")),
        .{
            .name = "chrome_position",
            .kind = .{ .segmented = .{
                .labels = panel.translatedLabels(&.{ i18n.msg("Top"), i18n.msg("Left"), i18n.msg("Right") }),
                .selected = if (std.mem.eql(u8, tokens.chrome_position, "top")) 0 else if (std.mem.eql(u8, tokens.chrome_position, "left")) 1 else 2,
                .owner = out,
                .on_change = &appearance_chrome.onChromePositionChanged,
            } },
            .width = .{ .fixed = segmented_width },
        },
    };
    const visibility_detail = i18n.tr("When window controls are on the left or right");
    out.titlebar_visibility_label = .{
        labelWidget(i18n.tr("Titlebar visibility")),
        // Keep the English line break consistent across frame widths without
        // changing the translation key or dictating other languages’ breaks.
        panel.description(if (std.mem.eql(u8, visibility_detail, "When window controls are on the left or right")) "When window controls\nare on the left or right" else visibility_detail),
    };
    out.titlebar_visibility_children = .{
        .{ .kind = .container, .direction = .column, .gap = 2, .children = &out.titlebar_visibility_label },
        .{
            .name = "titlebar_visibility",
            .kind = .{ .segmented = .{
                .labels = panel.translatedLabels(&.{ i18n.msg("Always visible"), i18n.msg("On hover"), i18n.msg("Hidden") }),
                .selected = @backingInt(out.cc.server.config.compositor.titlebar_visibility),
                .owner = out,
                .on_change = &appearance_chrome.ChromeSetting("titlebar_visibility").changed,
            } },
            .width = .{ .fixed = segmented_width + 3 * panel.metrics.row_gap },
        },
    };
    out.tab_position_children = .{
        labelWidget(i18n.tr("Tab position")),
        .{
            .name = "tab_position",
            .kind = .{ .segmented = .{
                .labels = panel.translatedLabels(&.{ i18n.msg("Auto"), i18n.msg("Top"), i18n.msg("Side") }),
                .selected = if (std.mem.eql(u8, tokens.tab_position, "follow")) 0 else if (std.mem.eql(u8, tokens.tab_position, "top")) 1 else 2,
                .owner = out,
                .on_change = &appearance_chrome.onTabPositionChanged,
            } },
            .width = .{ .fixed = segmented_width },
        },
    };
    out.stack_position_children = .{
        labelWidget(i18n.tr("Window stack position")),
        .{
            .name = "stack_position",
            .kind = .{ .segmented = .{
                .labels = panel.translatedLabels(&.{ i18n.msg("Left"), i18n.msg("Right") }),
                .selected = if (tokens.stackLeft()) 0 else 1,
                .owner = out,
                .on_change = &appearance_chrome.onStackPositionChanged,
            } },
            .width = .{ .fixed = segmented_width },
        },
    };
    out.other_app_chrome_children = .{
        labelWidget(i18n.tr("Other applications")),
        .{
            .name = "other_app_chrome",
            .kind = .{ .segmented = .{
                .labels = panel.translatedLabels(&.{ i18n.msg("Automatic"), i18n.msg("Always"), i18n.msg("Never") }),
                .selected = @backingInt(out.cc.server.config.compositor.otherAppChrome()),
                .disabled_options = if (out.cc.server.config.compositor.window_controls == .border) &.{ 0, 2 } else &.{},
                .owner = out,
                .on_change = &appearance_chrome.ChromeSetting("other_app_chrome").changed,
            } },
            .width = .{ .fixed = segmented_width },
        },
    };
    const opacity_val = std.math.clamp(tokens.window_bg[3], 0.0, 1.0);
    const opacity_formatted = std.fmt.bufPrint(&out.opacity_value_buf, "{d}%", .{@as(i32, @intFromFloat(@round(opacity_val * 100.0)))}) catch "?";
    const opacity_slider: Widget = .{
        .name = "chrome_opacity",
        .kind = .{ .slider = .{
            .value = opacity_val,
            .min = 0.0,
            .max = 1.0,
            .step = 0.01,
            .owner = out,
            .on_change = &onChromeOpacityChanged,
        } },
    };
    const opacity_row = panel.sliderRow(&out.opacity_group_children, &out.opacity_header_children, i18n.tr("Titlebar opacity"), opacity_slider, opacity_formatted);

    const darkness_val = theme.chromeDarkness(tokens.window_bg);
    const darkness_formatted = std.fmt.bufPrint(&out.darkness_value_buf, "{d}%", .{@as(i32, @intFromFloat(@round(darkness_val * 100.0)))}) catch "?";
    const darkness_slider: Widget = .{
        .name = "chrome_darkness",
        .kind = .{ .slider = .{
            .value = darkness_val,
            .min = 0.0,
            .max = 1.0,
            .step = 0.01,
            .owner = out,
            .on_change = &onChromeDarknessChanged,
        } },
    };
    const darkness_row = panel.sliderRow(&out.darkness_group_children, &out.darkness_header_children, i18n.tr("Titlebar darkness"), darkness_slider, darkness_formatted);
    const chrome_height_row = pxGroup(out, px_chrome_height, i18n.tr("Titlebar height"), tokens.chrome_height, 28, 84, 1, &PxHandler(px_chrome_height, "chrome_height", false).changed);
    out.px[px_chrome_height].header_children[0].name = "chrome_height";
    const chrome_gap_row = pxGroup(out, px_chrome_control_gap, i18n.tr("Window control gap"), tokens.chrome_control_gap, 0, 24, 1, &PxHandler(px_chrome_control_gap, "chrome_control_gap", false).changed);
    out.px[px_chrome_control_gap].header_children[0].name = "chrome_control_gap";
    out.chrome_group_children = .{ chrome_height_row, chrome_gap_row, opacity_row, darkness_row };
}

/// The inactive window opacity slider.
pub fn inactiveOpacityRow(out: *Section) Widget {
    const inactive_val = std.math.clamp(out.cc.server.config.compositor.inactive_opacity, 0.0, 1.0);
    const inactive_formatted = std.fmt.bufPrint(&out.inactive_opacity_value_buf, "{d}%", .{@as(i32, @intFromFloat(@round(inactive_val * 100.0)))}) catch "?";
    const inactive_opacity_slider: Widget = .{
        .name = "inactive_opacity",
        .kind = .{ .slider = .{
            .value = inactive_val,
            .min = 0.0,
            .max = 1.0,
            .step = 0.01,
            .owner = out,
            .on_change = &onInactiveOpacityChanged,
        } },
    };
    return panel.sliderRow(&out.inactive_opacity_group_children, &out.inactive_opacity_header_children, i18n.tr("Inactive window opacity"), inactive_opacity_slider, inactive_formatted);
}

/// The terminal opacity slider for new windows.
pub fn terminalOpacityRow(out: *Section) Widget {
    // Unset means a terminal keeps its own alpha; the slider then shows opaque.
    const terminal_val = std.math.clamp(out.cc.server.config.compositor.terminal_opacity orelse 1.0, 0.0, 1.0);
    const terminal_formatted = std.fmt.bufPrint(&out.terminal_opacity_value_buf, "{d}%", .{@as(i32, @intFromFloat(@round(terminal_val * 100.0)))}) catch "?";
    const terminal_opacity_slider: Widget = .{
        .name = "terminal_opacity",
        .kind = .{ .slider = .{
            .value = terminal_val,
            .min = 0.0,
            .max = 1.0,
            .step = 0.01,
            .owner = out,
            .on_change = &onTerminalOpacityChanged,
        } },
    };
    return panel.sliderRow(&out.terminal_opacity_group_children, &out.terminal_opacity_header_children, i18n.tr("Terminal opacity (new windows)"), terminal_opacity_slider, terminal_formatted);
}
