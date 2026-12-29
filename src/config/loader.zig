// Compositor config: TOML load/save, defaults, and hot-reload apply.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const xkb = @import("xkbcommon");

const theme_mod = @import("ui").theme;
const Theme = theme_mod.Theme;
const keybinds = @import("keybinds.zig");
const shortcut_slots_mod = @import("shortcut_slots.zig");
const Action = keybinds.Action;
const Keybind = keybinds.Keybind;
const default_file = @import("default.zig");
const types = @import("types.zig");
pub const window_rules = @import("window_rules.zig");
pub const WindowRule = window_rules.WindowRule;
pub const sandbox_allow = @import("sandbox_allow.zig");
pub const SandboxAllowRule = sandbox_allow.SandboxAllowRule;
pub const input_device = @import("input_device.zig");
const anim = @import("ui").anim;
const anim_cfg = @import("animations.zig");
const output_transform = @import("output_transform.zig");
pub const schedule_mod = @import("schedule.zig");
pub const ScheduleMode = schedule_mod.ScheduleMode;
pub const NightLightConfig = schedule_mod.NightLightConfig;
pub const AccelProfile = types.AccelProfile;
pub const PanModifier = types.PanModifier;
pub const AccelCurve = types.AccelCurve;
const loader_edit = @import("loader_edit.zig");
const loader_fields = @import("loader_fields.zig");
const loader_compare = @import("loader_compare.zig");
pub const resolvePath = loader_edit.resolvePath;
pub const replaceThemeSection = loader_edit.replaceThemeSection;
pub const replaceThemeOverrides = loader_edit.replaceThemeOverrides;
pub const withThemeOverrides = loader_edit.withThemeOverrides;
pub const replaceTaskbarThemeSection = loader_edit.replaceTaskbarThemeSection;
pub const rewriteSection = loader_edit.rewriteSection;
pub const spliceSection = loader_edit.spliceSection;
pub const FieldRule = loader_fields.FieldRule;
pub const input_rules = loader_fields.input_rules;
pub const region_rules = loader_fields.region_rules;
pub const compositor_rules = loader_fields.compositor_rules;
pub const idle_rules = loader_fields.idle_rules;
pub const desktop_rules = loader_fields.desktop_rules;
pub const ipc_rules = loader_fields.ipc_rules;
pub const output_rules = loader_fields.output_rules;
pub const ruleHint = loader_fields.ruleHint;
pub const enumHint = loader_fields.enumHint;
pub const fieldHint = loader_fields.fieldHint;
pub const applyField = loader_fields.applyField;
pub const applyInputKey = loader_fields.applyInputKey;
pub const applyCompositorKey = loader_fields.applyCompositorKey;
pub const applyPolkitKey = loader_fields.applyPolkitKey;
pub const applyIdleKey = loader_fields.applyIdleKey;
pub const applyDesktopKey = loader_fields.applyDesktopKey;
pub const applyIpcKey = loader_fields.applyIpcKey;
pub const applyNightLightKey = loader_fields.applyNightLightKey;
pub const applyNotificationsKey = loader_fields.applyNotificationsKey;
pub const applyNotificationRuleKey = loader_fields.applyNotificationRuleKey;
pub const parseZoomSteps = loader_fields.parseZoomSteps;
pub const parseEnum = loader_fields.parseEnum;
pub const parseAccelProfile = loader_fields.parseAccelProfile;
pub const parseVec2 = loader_fields.parseVec2;
pub const parseBool = loader_fields.parseBool;
pub const parseU32Range = loader_fields.parseU32Range;
pub const parseI32Range = loader_fields.parseI32Range;
pub const parseOutputScale = loader_fields.parseOutputScale;
pub const parseString = loader_fields.parseString;
pub const unquoteKey = loader_fields.unquoteKey;
pub const outputsLayoutEql = loader_compare.outputsLayoutEql;
pub const outputsColorEql = loader_compare.outputsColorEql;
pub const outputsAdaptiveSyncEql = loader_compare.outputsAdaptiveSyncEql;
pub const outputsHdrEql = loader_compare.outputsHdrEql;
pub const outputsEql = loader_compare.outputsEql;
pub const nightLightEql = loader_compare.nightLightEql;
pub const wheelAccel = loader_compare.wheelAccel;
pub const inputEql = loader_compare.inputEql;
pub const themeEql = loader_compare.themeEql;
pub const regionEql = loader_compare.regionEql;

pub const log = std.log.scoped(.config);

pub const max_zoom_steps: u8 = 8;
pub const max_column_widths: u8 = 8;
pub const drag_scale_min: f32 = 1.0;
pub const drag_scale_max: f32 = 1.10;
pub const default_zoom_percents = [_]u8{ 100, 85, 70, 55 };

/// Browsers smooth wheel scrolling themselves (prefixes also cover their
/// installed web apps, e.g. `brave-<id>-Default`).
pub const default_smooth_scroll_exclude = [_][]const u8{
    "brave",   "chromium",  "google-chrome", "microsoft-edge", "vivaldi", "opera",
    "firefox", "librewolf", "floorp",        "zen",
};

pub const InputConfig = struct {
    pub const TapButtonMap = enum { device_default, lrm, lmr, lrn };
    pub const TapDragFingers = enum { device_default, single, single_two, single_two_three };

    xkb_layout: []const u8 = "",
    xkb_variant: []const u8 = "",
    xkb_options: []const u8 = "",
    xkb_model: []const u8 = "",
    /// Optional indicator texts for the layouts above, by position
    /// (`input_sources.zig`); empty entries use the layout's language code.
    xkb_labels: []const u8 = "",
    natural_scroll: bool = true,
    pointer_speed: f32 = 0.0,
    pointer_speed_touchpad: f32 = 0.0,
    accel_profile: AccelProfile = .bezier,
    accel_p1: [2]f32 = .{ 0.0, 0.0 },
    accel_p2: [2]f32 = .{ 0.15, 1.0 },
    accel_max_speed: f32 = 10.0,
    // Multiplies camera-pan distance. At 1.0 the canvas follows the pointer or fingers 1:1.
    pan_speed: f32 = 2.0,
    canvas_three_finger_pan: bool = true,
    titlebar_scroll_window_actions: bool = false,
    // Modifiers that, held while the pointer moves, pan the canvas
    // (`Input.isPanModifierHeld`). Super+Alt+wheel zooms the whole desktop
    // whichever is chosen.
    pan_modifier: PanModifier = .super_alt,
    // Middle-mouse-button drag pans the canvas when true. Modifier-drag panning
    // is unaffected; disabling this only stops the middle button itself from
    // starting a pan, so it goes back to acting as an ordinary client button
    // (e.g. middle-click paste). See Input.processButton.
    middle_button_pan: bool = true,
    // Mouse-wheel acceleration, in shell panels and apps alike: fast runs of
    // notches move further per notch. 0 disables; see `ui/wheel.zig`.
    wheel_acceleration: f32 = 1.0,
    wheel_acceleration_max: f32 = 5.0,
    // App ids (prefix match) whose wheel notches are forwarded unscaled.
    wheel_acceleration_exclude: []const []const u8 = &.{},
    // Glide each wheel notch into apps as a run of small high-resolution
    // steps (`input/client_wheel.zig`). Apps that already smooth their own
    // wheel scrolling are excluded, so it is not smoothed twice.
    smooth_scroll: bool = false,
    smooth_scroll_exclude: []const []const u8 = &default_smooth_scroll_exclude,
    // A wheel click against the run this soon after its last click is held
    // as a likely encoder bounce (`input/wheel_debounce.zig`). 0 disables.
    wheel_debounce_ms: u32 = 60,
    // Swap the primary and secondary buttons (libinput left-handed mode).
    left_handed: bool = false,
    tap_to_click: bool = true,
    tap_drag: bool = true,
    click_lock: bool = false,
    tap_button_map: TapButtonMap = .device_default,
    tap_drag_fingers: TapDragFingers = .device_default,
    disable_while_typing: bool = true,
    disable_while_typing_touchpad: bool = true,
    /// Optional strict physical-seat filter (native KMS only).
    strict_disable_while_typing: bool = false,
    key_repeat_delay: u32 = 400,
    key_repeat_rate: u32 = 25,
    cursor_theme: []const u8 = "default",
    /// Hyprcursor directory id. Empty keeps the Xcursor path in `cursor_theme`.
    hyprcursor_theme: []const u8 = "",
    cursor_size: u32 = 32,
    /// Text-caret behavior, beside the other typing settings. Appearance
    /// (`caret`, `caret_width`) is in `[theme]`. Applied through
    /// `ui.input.caret_config`; see its doc comment for the semantics of 0.
    caret_blink_ms: u32 = 1060,
    caret_blink_timeout: u32 = 10,
    caret_motion_ms: u32 = 80,
};

/// Personal session preferences. Empty strings inherit the login environment.
pub const RegionConfig = struct {
    timezone: []const u8 = "",
    language: []const u8 = "",
    formats: []const u8 = "",
    clock_24h: bool = false,
    clock_show_seconds: bool = false,
    clock_show_day: bool = true,
    clock_date_position: enum { below, beside } = .below,
    first_day_of_week: enum { sunday, monday, tuesday, wednesday, thursday, friday, saturday } = .sunday,

    pub fn timeFormat(self: RegionConfig) [:0]const u8 {
        return if (self.clock_24h) "%H:%M" else "%l:%M %p";
    }

    pub fn taskbarTimeFormat(self: RegionConfig) [:0]const u8 {
        if (!self.clock_show_seconds) return self.timeFormat();
        return if (self.clock_24h) "%H:%M:%S" else "%l:%M:%S %p";
    }
};

pub const TaskbarItems = @import("taskbar_items.zig").Config;

/// Classic and Canvas stack windows in one shared view. The tiled modes give
/// each display workspaces laid out as split tiles or as a scrolling strip.
pub const DesktopMode = enum {
    classic,
    canvas,
    tiling,
    scrolling,

    pub fn fromName(name: []const u8) ?DesktopMode {
        if (std.mem.eql(u8, name, "workspaces")) return .tiling;
        return std.meta.stringToEnum(DesktopMode, name);
    }

    pub fn tiled(mode: DesktopMode) bool {
        return mode == .tiling or mode == .scrolling;
    }
};
pub const dock_height_min: u32 = 48;
pub const dock_height_max: u32 = 96;
pub const dock_height_default: u32 = 68;
pub const dock_hover_zoom_max: f32 = 1.5;

pub const TitlebarVisibility = enum { always_visible, on_hover, hidden };
pub const SmokeColor = enum { foreground, background, accent, danger, black };

pub const CompositorConfig = struct {
    titlebar_visibility: TitlebarVisibility = .on_hover,
    desktop_mode: DesktopMode = .canvas,
    workspace_window_chrome: bool = true,
    other_app_chrome: enum { automatic, always, never } = .automatic,
    panorama_angle: u32 = 65,
    panorama_width: u32 = 22,
    panorama_peripheral_height: u32 = 40,
    panorama_height: u32 = 90,
    panorama_zoom: u32 = 110,
    panorama_peripheral_zoom: u32 = 110,
    floating_apps: []const []const u8 = &.{},
    default_file_manager: []const u8 = "",
    default_terminal: []const u8 = "",
    dock_enabled: bool = false,
    dock_position: types.DockPosition = .bottom,
    dock_height: u32 = dock_height_default,
    dock_hover_zoom: f32 = 1.05,
    dock_auto_hide: bool = false,
    /// Alpha of the dock's background. Unset keeps the theme's own (`dock_bg`).
    dock_opacity: ?f32 = null,
    /// A rectangle behind the focused application's icon; the running pill shows regardless.
    dock_active_highlight: bool = false,
    /// A Trash icon at the dock's far end (right, or bottom on a side dock).
    dock_show_trash: bool = true,
    dock_hidden_shortcuts: []const []const u8 = &.{},
    dock_pinned_apps: []const []const u8 = &.{},
    taskbar_items: TaskbarItems = .{},
    taskbar_position: types.TaskbarPosition = .bottom,
    taskbar_icons_only: bool = false,
    taskbar_auto_hide: bool = false,
    desktop_mode_cube: bool = true,
    taskbar_alignment: types.TaskbarAlignment = .center,
    focus_follows_mouse: bool = false,
    clipboard_history: bool = false,
    // Legacy screen counts supply a zoom floor when camera_zoom_min is absent.
    canvas_columns: u32 = 3,
    canvas_rows: u32 = 3,
    // Super+arrow desktop slide; see `anim.desktopSwitchCurve`.
    desktop_switch_ms: u32 = anim.default_desktop_switch_ms,
    desktop_icons_fixed: bool = true,
    mini_map_enabled: bool = true,
    mini_map_position: types.MiniMapPosition = .bottom_right,
    mini_map_hide_ms: u32 = 1500,
    canvas_width: u32 = 7680,
    canvas_height: u32 = 4320,
    zoom_steps: [max_zoom_steps]f32 = .{ 1.0, 0.85, 0.70, 0.55, 0, 0, 0, 0 },
    zoom_step_count: u8 = 4,
    zoom_percents: []const u8 = &default_zoom_percents,
    camera_zoom_min: f32 = 0.60,
    canvas_scroll_grid: bool = true,
    canvas_edge_scroll_speed: types.CanvasEdgeScrollSpeed = .normal,
    camera_zoom_max: f32 = 1.0,
    /// How explicit window switching brings a small window into focus.
    focus_zoom: types.FocusZoom = .boost,
    /// Explicit space around/between tiles. Unset uses the active mode's default.
    window_gap: ?u32 = null,
    /// Preferred expanded side tab width in logical pixels, shared by all windows.
    title_rail_width: i32 = @import("ui").widgets.title_rail.default_width,
    /// Scrolling: the column widths Super+W steps through, as fractions of
    /// the screen, and a new column's width.
    scroll_column_widths: [max_column_widths]f32 = .{ 1.0 / 3.0, 0.5, 2.0 / 3.0, 1.0, 0, 0, 0, 0 },
    scroll_column_width_count: u8 = 4,
    scroll_column_width: f32 = 0.5,
    /// Scrolling: when focus scrolls a column into view.
    scroll_center: types.ScrollCenter = .on_overflow,
    /// Dragging a window to an open screen edge tiles or maximizes it.
    snap_to_edges: bool = true,
    /// Soft presentation-only lift while moving a window.
    drag_feedback: bool = true,
    drag_scale: f32 = 1.002,
    /// A file manager slides aside while a file is dragged out of it; see
    /// `input/drag_dodge.zig`.
    dodge_file_drags: bool = true,
    /// Files opens an item with one click on its icon; names still select.
    files_single_click_open: bool = true,
    /// Files plays audio files in the built-in player (rediwm-player), with a
    /// play button on audio rows, unless an explicit default application is set.
    files_audio_player: bool = true,
    /// Files lists folders ahead of files in folders whose view was not
    /// changed in Files (`files/folder_views.zig`).
    files_folders_first: bool = true,
    /// Files measures visible folders on supported local drives.
    files_auto_folder_sizes: bool = true,
    /// Save interactive screenshots to the XDG screenshots folder, in addition to the clipboard.
    screenshot_save_to_disk: bool = true,
    /// Dialog footers: the primary action last (Cancel · OK) or first
    /// (OK · Cancel), for compositor and app dialogs alike. An interaction
    /// preference, not a theme property.
    dialog_button_order: types.DialogButtonOrder = .trailing,
    window_controls: types.WindowControls = .buttons,
    /// Super+click on a window opens the window grid. Unset: on with
    /// `window_controls = "border"`, off with buttons.
    window_grid: ?bool = null,
    /// In the window grid, leaving the grid through a cell runs it.
    window_grid_flick: bool = true,
    inactive_opacity: f32 = 1.0,
    /// Background alpha handed to Foot, kitty, Alacritty, Ghostty and WezTerm at launch (`config/terminal_theme.zig`).
    /// Unset keeps the `alpha` of the user's own Foot configuration.
    terminal_opacity: ?f32 = null,
    /// A window that is not the focus loses `inactive_dim_amount` of its
    /// brightness and of its color (`Toplevel.applyDim`).
    inactive_dim: bool = true,
    inactive_dim_amount: f32 = 0.08,
    /// Alt+Tab layout; circular stacks windows belonging to the same app.
    switcher_style: types.SwitcherStyle = .linear,
    switcher_opacity: f32 = 1.0,
    /// Circular style only: paint a disc behind it, colored by the window
    /// chrome's own opacity and darkness settings.
    switcher_circle_bg: bool = false,
    /// Laser projection (`effects/laser.zig`): live window previews over
    /// taskbar chips, and taskbar popups and the start menu growing out of
    /// their trigger in a beam of light.
    taskbar_previews: bool = true,
    popup_projection: bool = true,
    start_projection: bool = true,
    preview_size: types.PreviewSize = .balanced,
    /// Background opacity of a projected surface; its text stays opaque.
    projection_surface_opacity: f32 = 0.82,
    projection_beams: bool = true,
    projection_beam_intensity: f32 = 1.0,
    projection_haze: f32 = 1.0,
    projection_drift_speed: f32 = 0.75,
    projection_duration_ms: u32 = 225,
    projection_sheen: bool = true,
    /// Backdrop blur behind a projected surface, logical px; 0 turns it off.
    projection_blur: f32 = 18,
    projection_opening: types.ProjectionOpening = .scan_in,
    projection_outline_trace: bool = true,
    text_field_focus_trace: bool = true,
    button_underglow_enabled: bool = false,
    button_underglow_style: theme_mod.ButtonUnderglowStyle = .theme_accent,

    // Legacy keys remain readable for existing configuration files.
    projection_motion: types.ProjectionMotion = .off,
    projection_motion_style: types.ProjectionMotionStyle = .scan,
    /// Seconds from one pass to the next (always: the length of one pass).
    projection_motion_period: f32 = 5,
    /// The laser also projects the control under the pointer on a settled,
    /// projected surface. Needs the projection; materials do not.
    projection_widget_focus: bool = true,
    /// Popup background materials (`effects/popup_material.zig`): shader
    /// backgrounds behind the Start menu and taskbar popups' controls, with
    /// or without the laser projection. Off keeps the theme's background.
    popup_material_enabled: bool = false,
    taskbar_material_enabled: bool = false,
    taskbar_material: types.TaskbarMaterial = .clear,
    taskbar_material_intensity: f32 = 0.65,
    popup_material: types.PopupMaterial = .smoke,
    popup_material_intensity: f32 = 0.65,
    popup_material_animated: bool = true,
    ghost_trails: bool = false,
    window_cloth: bool = false,
    liquid_collisions: bool = false,
    underwater: bool = false,
    crt_power_on: bool = false,
    crt_shutdown: bool = false,
    open_smoke: bool = false,
    close_smoke: bool = false,
    smoke_color: SmokeColor = .foreground,
    move_smoke: bool = false,
    move_smoke_color: SmokeColor = .black,
    smoke_body_size: f32 = 0.50,
    smoke_follow_ms: f32 = 95,
    smoke_trail_ms: f32 = 680,
    smoke_reform_ms: f32 = 500,
    border_radius: u32 = 10,
    renderer: types.RenderingBackend = .auto,
    allow_tearing: bool = false,
    /// Start frames as late as the display allows instead of right after
    /// each vblank (`output/late_render.zig`).
    late_render: bool = false,
    /// The least safety time (ms) late rendering keeps before a vblank.
    late_render_margin_ms: f32 = 2.0,
    xwayland: bool = true,
    xwayland_native_scaling: bool = false,
    /// 0 follows the native-scaling policy; explicit factors require restart.
    xwayland_scale: f64 = 0,
    /// Color scheme apps are told to prefer through the Settings portal
    /// (`session/settings_portal.zig`): dark when true, light when false.
    dark_mode: bool = false,
    /// Export the main palette to installed GTK/Qt integrations on theme changes.
    follow_app_colors: bool = false,
    /// Delay before showing a placeholder frame for an unmapped launch (ms).
    /// 0 disables the placeholder frame.
    placeholder_delay_ms: u32 = 0,
    /// Empty for RediWM's own, a file name in the wallpaper directories, or a
    /// path; see `wallpapers.zig`.
    wallpaper: []const u8 = "",
    icon_theme: []const u8 = "",
    sound_theme: []const u8 = "freedesktop",
    sound_enabled: bool = true,
    sound_disabled_events: []const []const u8 = &.{},
    /// Sounds for what happens on the desktop. The bell and `play_sound`
    /// need only `sound_enabled`.
    automatic_sounds: bool = false,
    /// What closing the laptop lid does; see `input/lid.zig`.
    lid_close: LidAction = .display_off,
    /// Lock before the system sleeps, however sleep was requested; logind
    /// waits until the lock is on screen (`session/power.zig`).
    lock_on_suspend: bool = true,

    pub fn buttonUnderglow(self: *const CompositorConfig) theme_mod.ButtonUnderglow {
        return .{ .enabled = self.button_underglow_enabled, .style = self.button_underglow_style };
    }

    pub fn minimumZoomPercent(self: CompositorConfig) u8 {
        return @intFromFloat(std.math.clamp(@round(self.camera_zoom_min * 100), 1, 100));
    }

    /// The preference in effect: Border controls always need the compositor's
    /// rim. The saved value stays, and applies again with Buttons.
    pub fn otherAppChrome(self: *const CompositorConfig) @FieldType(CompositorConfig, "other_app_chrome") {
        return if (self.window_controls == .border) .always else self.other_app_chrome;
    }

    pub fn windowGap(self: CompositorConfig) u32 {
        return self.window_gap orelse if (self.desktop_mode.tiled()) 8 else 0;
    }
};

pub const LidAction = types.LidAction;

/// Per-output overrides matched against wlr_output.name. Omitted coordinates
/// retain automatic placement; scale-only entries do not pin an origin.
pub const OutputConfig = struct {
    width: ?i32 = null,
    height: ?i32 = null,
    refresh_mhz: ?i32 = null,
    name: []const u8 = "",
    x: ?i32 = null,
    y: ?i32 = null,
    /// null selects automatic density detection.
    scale: ?f32 = null,
    /// Keep the connector in the saved layout without enabling it.
    enabled: bool = true,
    /// Preferred fallback output for placement and desktop ownership.
    primary: bool = false,
    transform: output_transform.Transform = .normal,
    adaptive_sync: @import("output_config.zig").AdaptiveSync = .auto,
    hdr: @import("output_config.zig").Hdr = .off,
    /// Nits; see `output_config.sdr_white_default`.
    sdr_white: f32 = @import("output_config.zig").sdr_white_default,
    night_light: bool = true,
    gamma: f32 = 1.0,
    scroll_direction: @import("output_config.zig").ScrollDirection = .auto,
};

pub const PolkitConfig = struct {
    enable: bool = true,
    helper_socket: []const u8 = "/run/polkit/agent-helper.socket",
};

pub const IdleConfig = struct {
    enabled: ?bool = null,
    blank_after_seconds: u32 = 600,
    suspend_after_seconds: u32 = 0,
};

pub const NotificationsConfig = struct {
    daemon: []const u8 = "", // Empty selects the built-in daemon; changes require restart.
    dnd: bool = false,
    /// A game filling the output toasts appear on holds non-critical toasts
    /// like DND (they still reach the history).
    game_dnd: bool = true,
    default_timeout_ms: u32 = 5000,
};

pub const DesktopConfig = struct {
    /// Desktop icons and wallpaper drawn by the compositor. Unset follows
    /// `desktopEnabled`: configs from before this section enabled the
    /// desktop by autostarting the retired rediwm-desktop client.
    enabled: ?bool = null,
    show_home: bool = true,
    show_trash: bool = true,
    show_mounted_volumes: bool = true,
};

pub const IpcConfig = struct {
    /// Synthetic input, pixel reads, buffer dumps and screenshots over the IPC
    /// socket. Off by default so ordinary clients get Wayland's usual
    /// isolation; test setups turn it on. Read once at startup.
    automation: bool = false,
};

/// Whether the compositor draws the desktop. An empty config draws none, as
/// before: the old client only ran from the default template's autostart.
pub fn desktopEnabled(cfg: *const Config) bool {
    if (cfg.desktop.enabled) |enabled| return enabled;
    for (cfg.autostart) |cmd| if (isDesktopClient(cmd)) return true;
    return false;
}

/// An autostart command for the retired rediwm-desktop client.
pub fn isDesktopClient(cmd: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, cmd, " \t");
    const program = words.next() orelse return false;
    return std.mem.eql(u8, std.fs.path.basename(program), "rediwm-desktop");
}

pub const NotificationRule = struct {
    app_name: ?[]const []const u8 = null,
    desktop_entry: ?[]const []const u8 = null,
    mute: ?bool = null,
    urgency: ?u8 = null,
    dnd_bypass: ?bool = null,
};

pub const Config = struct {
    theme: Theme = .{},
    theme_base: []const u8 = "",
    theme_defaults: Theme = .{},
    /// Effective config layer before REDIWM_THEME, for saving a small overlay.
    theme_config: Theme = .{},
    theme_pack: ?@import("theme_pack.zig").Pack = null,
    /// The `base` the config names when that pack is missing or invalid;
    /// `theme_base` then holds the embedded fallback in use (RediWM Dark or
    /// Light). Empty when the named pack loaded.
    theme_missing: []const u8 = "",
    /// `[taskbar_theme]`: the taskbar's own colors over the main theme's.
    /// Null (no section) follows the main theme. Only taskbar tokens are set.
    taskbar_theme: ?Theme = null,
    input: InputConfig = .{},
    input_devices: []input_device.Record = &.{},
    input_method: struct { env: types.InputMethod = .none } = .{},
    keyboard_keymap: ?*xkb.Keymap = null,
    compositor: CompositorConfig = .{},
    /// Explicit key presence, independent of the parsed value.
    taskbar_material_present: bool = false,
    taskbar_material_intensity_present: bool = false,
    region: RegionConfig = .{},
    polkit: PolkitConfig = .{},
    idle: IdleConfig = .{},
    power: @import("power.zig").Config = .{},
    night_light: NightLightConfig = .{},
    notifications: NotificationsConfig = .{},
    desktop: DesktopConfig = .{},
    automount_removable: bool = false,
    /// User-session startup preference, independent of provider availability.
    secret_service_enabled: bool = true,
    /// Reserved opt-in preference; does not enable any authentication adapter.
    secret_service_login_unlock: bool = false,
    ipc: IpcConfig = .{},
    outputs: []OutputConfig = &.{},
    keybinds: []Keybind = &.{},
    workspace_keybinds: []Keybind = &.{},
    shortcut_slots: shortcut_slots_mod.Table = .{},
    workspace_shortcut_slots: shortcut_slots_mod.Table = .{},
    shortcut_commands: std.StringArrayHashMapUnmanaged([]const u8) = .empty,
    workspace_lookup: std.AutoHashMapUnmanaged(u64, usize) = .empty,
    lookup: std.AutoHashMapUnmanaged(u64, usize) = .empty,
    autostart: [][]const u8 = &.{},
    window_rules: []WindowRule = &.{},
    notification_rules: []NotificationRule = &.{},
    sandbox_allow: []SandboxAllowRule = &.{},
    animations: anim.Settings = .{},
    effects: @import("effects.zig").Config = .{},
    path: []const u8 = "",
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *Config) void {
        if (self.keyboard_keymap) |map| map.unref();
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn lookupKeybind(self: *const Config, mods: anytype, sym: xkb.Keysym) ?Action {
        if (self.compositor.desktop_mode.tiled()) return keybinds.lookupKey(self.workspace_keybinds, self.workspace_lookup, mods, sym);
        return keybinds.lookupKey(self.keybinds, self.lookup, mods, sym);
    }

    pub fn activeKeybinds(self: *const Config) []Keybind {
        return if (self.compositor.desktop_mode.tiled()) self.workspace_keybinds else self.keybinds;
    }

    pub fn storedShortcutSlots(self: *const Config, action: Action) ?shortcut_slots_mod.Slots {
        return (if (self.compositor.desktop_mode.tiled())
            self.workspace_shortcut_slots
        else
            self.shortcut_slots).get(action);
    }

    pub fn sandboxAllowGroups(self: *const Config, app_id: ?[]const u8, engine: ?[]const u8) sandbox_allow.GroupSet {
        if (app_id == null) return sandbox_allow.GroupSet.empty;
        var set = sandbox_allow.GroupSet.empty;
        for (self.sandbox_allow) |rule| {
            if (rule.app_id.len > 0 and std.mem.eql(u8, rule.app_id, app_id.?)) {
                if (rule.engine == null or engine == null or std.mem.eql(u8, rule.engine.?, engine.?)) {
                    set.setUnion(rule.allow);
                }
            }
        }
        return set;
    }
};

pub fn default(allocator: Allocator) !Config {
    var cfg = try initEmpty(allocator);
    errdefer cfg.deinit();
    cfg.keyboard_keymap = try @import("keymap.zig").compile(allocator, cfg.input);
    try applyDefaultKeybinds(&cfg);
    try applyWorkspaceKeybinds(&cfg, .empty);
    return cfg;
}

pub fn generateDefault(io: Io, path: []const u8) !void {
    if (std.fs.path.dirname(path)) |dir| {
        try Io.Dir.cwd().createDirPath(io, dir);
    }
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = default_file.source });
}

pub fn loadDefault(allocator: Allocator, io: Io, environ: std.process.Environ) !Config {
    const path = resolvePath(environ, allocator) catch |err| {
        log.warn("config path: {}, using built-in defaults", .{err});
        return default(allocator);
    };
    defer allocator.free(path);

    if (!fileExists(io, path)) {
        generateDefault(io, path) catch |err| {
            log.warn("could not write default config '{s}': {}", .{ path, err });
            return loadFromBytes(allocator, "", path, environ, io);
        };
        log.info("Generated default config at {s}", .{path});
    }

    return load(path, allocator, io, environ);
}

pub fn load(path: []const u8, allocator: Allocator, io: Io, environ: std.process.Environ) !Config {
    const bytes = Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1 << 20)) catch |err| {
        log.warn("failed to read '{s}': {}", .{ path, err });
        return err;
    };
    defer allocator.free(bytes);

    const cleaned = try loader_edit.removeLegacyInputKey(allocator, bytes);
    defer if (cleaned) |value| allocator.free(value);
    var cfg = try loadFromBytes(allocator, cleaned orelse bytes, path, environ, io);
    errdefer cfg.deinit();
    const saved = @import("setting_save.zig").migrateTaskbarMaterial(allocator, io, path, bytes, cleaned, &cfg) catch |err| blk: {
        log.warn("could not persist config migration in '{s}': {}", .{ path, err });
        break :blk false;
    };
    if (saved) {
        cfg.taskbar_material_present = true;
        cfg.taskbar_material_intensity_present = true;
    }
    return cfg;
}

pub fn loadFromBytes(
    allocator: Allocator,
    bytes: []const u8,
    path: []const u8,
    environ: std.process.Environ,
    io: Io,
) !Config {
    var cfg = parse(allocator, bytes, path) catch |err| {
        log.warn("config '{s}': parse failed ({s}), keeping caller fallback", .{ path, @errorName(err) });
        return err;
    };
    errdefer cfg.deinit();

    if (cfg.theme_base.len > 0) {
        const a = cfg.arena.allocator();
        cfg.theme_pack = @import("theme_pack.zig").find(a, io, environ, path, cfg.theme_base) catch null;
        if (cfg.theme_pack == null) {
            // An installed pack that went away (uninstalled, a build without
            // share/) falls back to the embedded RediWM Light when the user
            // asked for a light desktop, otherwise RediWM Dark.
            const fallback = @import("ui").theme_presets.fallback(userDarkMode(bytes) orelse true);
            log.warn("theme pack '{s}' is missing or invalid; using {s}", .{ cfg.theme_base, fallback.name });
            cfg.theme_missing = cfg.theme_base;
            cfg.theme_base = fallback.id;
            cfg.theme_pack = @import("theme_pack.zig").find(a, io, environ, path, fallback.id) catch null;
        }
        if (cfg.theme_pack) |pack| {
            cfg.theme_defaults = pack.tokens;
            cfg.theme = pack.tokens;
            try theme_mod.overlay(a, &cfg.theme, bytes);
            if (cfg.taskbar_theme == null) cfg.taskbar_theme = pack.taskbar;
            pack.layout.apply(&cfg.compositor);
            if (pack.color_scheme) |dark| cfg.compositor.dark_mode = dark;
            if (pack.cursor_theme.len > 0) {
                cfg.input.cursor_theme = if (std.mem.eql(u8, pack.cursor_theme, "pack"))
                    try std.fmt.allocPrint(a, "rediwm-{s}-cursors", .{pack.id})
                else
                    pack.cursor_theme;
            }
        }
    }
    if (cfg.theme_pack != null) {
        var section: []const u8 = "";
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |raw| {
            const line = theme_mod.stripComment(std.mem.trim(u8, raw, " \t\r"));
            if (line.len == 0) continue;
            if (line[0] == '[') {
                section = line;
                continue;
            }
            const equals = std.mem.indexOfScalar(u8, line, '=') orelse continue;
            const key = std.mem.trim(u8, line[0..equals], " \t");
            const value = std.mem.trim(u8, line[equals + 1 ..], " \t");
            if (std.mem.eql(u8, section, "[compositor]") and std.mem.eql(u8, key, "dark_mode")) cfg.compositor.dark_mode = std.mem.eql(u8, value, "true");
            if (std.mem.eql(u8, section, "[compositor]")) {
                inline for (@import("theme_pack.zig").Layout.keys) |layout_key| {
                    if (std.mem.eql(u8, key, layout_key)) try applyCompositorKey(&cfg.compositor, cfg.arena.allocator(), key, value);
                }
            }
            if (std.mem.eql(u8, section, "[input]") and std.mem.eql(u8, key, "cursor_theme")) cfg.input.cursor_theme = try cfg.arena.allocator().dupe(u8, try theme_mod.unquote(value));
        }
    }
    finishCompositor(&cfg);
    // The final layout (including theme-pack defaults and user overrides)
    // determines the automatic titlebar height. An explicit theme token,
    // even one equal to an old default, always wins.
    const pack_height = if (cfg.theme_pack) |pack| theme_mod.hasExplicitKey(pack.bytes, "chrome_height") else false;
    applyChromeHeightDefault(&cfg, pack_height, theme_mod.hasExplicitKey(bytes, "chrome_height"));
    cfg.theme_config = cfg.theme;
    if (theme_mod.resolvePath(environ)) |theme_path| {
        overlayThemeFile(cfg.arena.allocator(), io, &cfg.theme, theme_path) catch |err| {
            log.warn("REDIWM_THEME overlay '{s}': {}", .{ theme_path, err });
        };
    }
    return cfg;
}

/// Both compositor loaders and app settings use this fallback. Keep the
/// save baseline mode-relative so an unrelated theme save leaves it unset.
pub fn applyChromeHeightDefault(cfg: *Config, pack_explicit: bool, user_explicit: bool) void {
    const automatic: f32 = if (cfg.compositor.window_controls == .border) 42 else (Theme{}).chrome_height;
    if (!pack_explicit) cfg.theme_defaults.chrome_height = automatic;
    if (!pack_explicit and !user_explicit) cfg.theme.chrome_height = automatic;
}

const loader_parse = @import("loader_parse.zig");
pub const parse = loader_parse.parse;
pub const Section = loader_parse.Section;
pub const flushArrayTables = loader_parse.flushArrayTables;
pub const parseSection = loader_parse.parseSection;
pub const initEmpty = loader_parse.initEmpty;
pub const applyDefaultKeybinds = loader_parse.applyDefaultKeybinds;
pub const parseKeybindsOnly = loader_parse.parseKeybindsOnly;
pub const applyWorkspaceKeybinds = loader_parse.applyWorkspaceKeybinds;
pub const rebuildLookup = loader_parse.rebuildLookup;
pub const finishCompositor = loader_parse.finishCompositor;
pub const fail = loader_parse.fail;

/// `[compositor] dark_mode` as the user's config sets it, if it does.
fn userDarkMode(bytes: []const u8) ?bool {
    var section: []const u8 = "";
    var result: ?bool = null;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw| {
        const line = theme_mod.stripComment(std.mem.trim(u8, raw, " \t\r"));
        if (line.len == 0) continue;
        if (line[0] == '[') {
            section = line;
            continue;
        }
        if (!std.mem.eql(u8, section, "[compositor]")) continue;
        const equals = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        if (!std.mem.eql(u8, std.mem.trim(u8, line[0..equals], " \t"), "dark_mode")) continue;
        result = std.mem.eql(u8, std.mem.trim(u8, line[equals + 1 ..], " \t"), "true");
    }
    return result;
}

pub fn overlayThemeFile(allocator: Allocator, io: Io, theme: *Theme, path: []const u8) !void {
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1 << 20));
    defer allocator.free(bytes);
    try theme_mod.overlay(allocator, theme, bytes);
}

pub fn fileExists(io: Io, path: []const u8) bool {
    const bytes = Io.Dir.cwd().readFileAlloc(io, path, std.heap.page_allocator, .limited(1)) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return true,
    };
    std.heap.page_allocator.free(bytes);
    return true;
}

test {
    _ = @import("loader_tests.zig");
}
