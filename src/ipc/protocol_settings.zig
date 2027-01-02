//! What rediwm-settings needs from the compositor that the config file does
//! not hold: displays, input devices, workspaces, power and what is in effect
//! now. `get_settings_state` answers with one `State`; `settings_changed`
//! says it is worth asking again. Plain data, serialized by std.json both ways.
const std = @import("std");
const config = @import("config");

const rfkill = @import("platform").rfkill;

/// The pages of Settings by name; `--page` and `open_control_center` take one.
pub const Page = enum { general, input, displays, audio, network, appearance, shortcuts, desktop, bluetooth, region, users, printers, services, power, keys, system_info };

pub const Mode = struct { width: i32, height: i32, refresh_mhz: i32 };

pub const Output = struct {
    name: []const u8,
    enabled: bool,
    /// On and placed in the layout: the arrangement shows it.
    placed: bool,
    x: i32 = 0,
    y: i32 = 0,
    logical_width: i32 = 0,
    logical_height: i32 = 0,
    width: i32 = 0,
    height: i32 = 0,
    refresh_mhz: i32 = 0,
    scale: f32 = 1,
    transform: config.output_transform.Transform = .normal,
    /// Advertised by the display.
    modes: []const Mode = &.{},
    /// Lower resolutions the driver accepted.
    custom_modes: []const Mode = &.{},
    adaptive_sync: config.output_config.AdaptiveSync = .auto,
    adaptive_sync_supported: bool = false,
    adaptive_sync_active: bool = false,
    adaptive_sync_needs_modeset: bool = false,
    backend: []const u8 = "",
    scanout_allowed: ?bool = null,
    direct_scanout: bool = false,
    scroll_direction: config.output_config.ScrollDirection = .auto,
    hdr: config.output_config.Hdr = .off,
    hdr_supported: bool = false,
    hdr_active: bool = false,
    hdr_refused: bool = false,
    sdr_white: f32 = 0,
};

/// A pointer device's live values. Null: the device does not have the setting.
pub const PointerValues = struct {
    pointer_speed: ?f64 = null,
    natural_scroll: ?bool = null,
    left_handed: ?bool = null,
    tap_to_click: ?bool = null,
    tap_drag: ?bool = null,
    click_lock: ?bool = null,
    tap_button_map: ?config.input_device.Value("tap_button_map") = null,
    tap_drag_fingers: ?config.input_device.Value("tap_drag_fingers") = null,
    disable_while_typing: ?bool = null,
};

pub const PointerKind = enum { mouse, touchpad, trackball };

pub const Pointer = struct {
    id: u64,
    name: []const u8,
    sysname: ?[]const u8 = null,
    kind: PointerKind = .mouse,
    /// The key of its `[[input_devices]]` record, or null: not editable.
    persistent_id: ?[]const u8 = null,
    /// Not a companion interface of another device.
    primary: bool = true,
    values: PointerValues = .{},
};

pub const TouchTarget = enum { configured, suspended, backend, builtin, layout };

pub const Touchscreen = struct {
    id: u64,
    name: []const u8,
    sysname: ?[]const u8 = null,
    persistent_id: ?[]const u8 = null,
    configured_output: ?[]const u8 = null,
    target: TouchTarget = .layout,
    target_output: []const u8 = "",
};

pub const Zone = struct {
    wallpaper: ?[]const u8 = null,
    wallpaper_failed: bool = false,
};

pub const Workspace = struct {
    output: ?[]const u8 = null,
    exists: bool = false,
    layout: config.workspace_layout.Layout = .floating,
    /// Zone A (left or top), then zone B. Null: one zone.
    zones: ?[2]Zone = null,
    /// 0 single, 1 rows, 2 columns: the choices `zone_arrangement` takes.
    arrangement: u8 = 0,
};

pub const Workspaces = struct {
    active: bool = false,
    default_layout: config.workspace_layout.Layout = .floating,
    last_tiled: config.loader.DesktopMode = .tiling,
    items: []const Workspace = &.{},
};

pub const Power = struct {
    battery: bool = false,
    percent: ?u8 = null,
    status: []const u8 = "",
    estimate: ?[]const u8 = null,
    health: ?u8 = null,
    source: ?config.power.Source = null,
    message: []const u8 = "",
    /// Automatic power actions run in this session.
    enabled: bool = false,
    /// `power_profiles.Profile` by index; null without a profile service.
    profile: ?u8 = null,
    profiles: [3]bool = @splat(false),
    charge_supported: bool = false,
    charge_writable: bool = false,
    charge_percent: ?u32 = null,
};

pub const Renderer = enum { gles2, vulkan };

/// The color export to GTK and Qt, which the compositor runs.
pub const AppColors = struct {
    busy: bool = false,
    action: ?ColorTarget = null,
    failure: ?[]const u8 = null,
    done: bool = false,
    qt_error: ?[]const u8 = null,
    gtk_notified: bool = false,
    qt5: bool = false,
    qt6: bool = false,
};

pub const ColorTarget = enum { gtk, qt, follow };

/// The bass filter's setting, which plays in the compositor's audio client.
pub const Bass = struct { gain: f32 = 0, treble: f32 = 0, available: bool = false, save_failed: bool = false };

/// Collected only when System Information asks. Older compositors and
/// backends without a particular capability leave its value unknown.
pub const Diagnostics = struct {
    backend: []const u8 = "",
    renderer: []const u8 = "",
    gl_renderer: []const u8 = "",
    gl_version: []const u8 = "",
    drm: ?u64 = null,
    dmabuf: ?bool = null,
    xwayland: ?bool = null,
    qt_colors: bool = false,
    cpu_samples: usize = 0,
    cpu_ms: f64 = 0,
    gpu_samples: usize = 0,
    gpu_ms: f64 = 0,
    interval_ms: f64 = 0,
    missed: ?u64 = null,
};

pub const State = struct {
    diagnostics: ?Diagnostics = null,
    outputs: []const Output = &.{},
    primary_output: ?[]const u8 = null,
    /// Where new windows go; Settings opened on it.
    default_output: ?[]const u8 = null,
    /// The active workspace of `default_output`.
    active_workspace: u8 = 1,
    /// `REDIWM_SCALE` decides scaling, not the file.
    scale_override: ?f32 = null,
    xwayland_scale: f64 = 1,
    xwayland_scale_pending: ?f64 = null,
    renderer: Renderer = .gles2,
    renderer_fallback: bool = false,
    /// `WLR_RENDERER` overrides the saved Classic setting.
    renderer_forced: bool = false,
    /// The native session launcher selects an executable, not a saved preference.
    /// This is ordinary Settings state, independent of optional diagnostics.
    renderer_launcher_controlled: bool = false,
    /// Experimental, explicitly enabled ABI1 client coast on a physical Clint seat.
    touchpad_client_momentum: bool = false,
    vulkan_available: bool = false,
    lid: bool = false,
    pointers: []const Pointer = &.{},
    // Same-seat global policy, not a libinput per-device preference.
    // Null when the current backend cannot enforce it.
    strict_disable_while_typing: ?bool = null,
    touchscreens: []const Touchscreen = &.{},
    key_repeat_delay: i32 = 0,
    key_repeat_rate: i32 = 0,
    cursor_theme: []const u8 = "",
    hyprcursor_theme: []const u8 = "",
    /// Compositor-owned cursor support. Older peers may omit this field.
    hyprcursor_available: bool = false,
    active_layout: u32 = 0,
    workspaces: Workspaces = .{},
    /// The desktop mode in effect while it is not the saved one.
    temporary_mode: ?config.loader.DesktopMode = null,
    panorama: bool = false,
    power: Power = .{},
    brightness: ?f32 = null,
    brightness_failed: bool = false,
    keyboard_brightness: ?f32 = null,
    app_colors: AppColors = .{},
    transfers: bool = false,
    /// Clint's own initialized vault can open a protected password editor.
    vault_password_change_available: bool = false,
    /// The theme file given on the command line, saved to instead of the config.
    theme_path: ?[]const u8 = null,
    /// The wallpaper file being shown.
    wallpaper_source: ?[]const u8 = null,
    bass: Bass = .{},
    /// The radios as they were before airplane mode (`remember_radios`).
    radios_before: ?rfkill.State = null,
};

pub const Placement = struct { name: []const u8, x: i32, y: i32 };

/// `settings_action`: changes the compositor makes itself. Everything the
/// config file holds is saved there instead, and the config watcher applies it.
pub const Action = union(enum) {
    /// Apply to a display, then save. Answered after both.
    output: config.output_config.Patch,
    arrange: []const Placement,
    brightness: f32,
    query_brightness,
    /// Without saving: the mode to use once it equals the saved one again.
    desktop_mode: config.loader.DesktopMode,
    /// Set these on the device, all or none. Settings saves them only then.
    pointer: struct { id: u64, values: PointerValues },
    /// Back to what the config says: the save after `pointer` failed.
    pointer_restore: u64,
    workspace_layout: struct { workspace: u8, layout: ?config.workspace_layout.Layout = null },
    zone_arrangement: struct { workspace: u8, choice: u8 },
    /// Zone A of workspace n is n + 32, zone B is n.
    zone_wallpaper: struct { zone: u8, path: ?[]const u8 = null },
    toggle_panorama,
    /// Load and show; saved only if that worked. Empty `hyprcursor`: none.
    cursor_theme: struct { xcursor: []const u8, hyprcursor: []const u8 },
    bass: f32,
    treble: f32,
    /// Of the default output, also while its volume is 0.
    balance: f32,
    /// The user moved the output volume in Settings, which changes it at the
    /// sound server itself. The compositor cannot tell that from another program.
    volume_moved,
    /// Play a sound of the catalog by name, also one that is turned off.
    preview_sound: []const u8,
    /// An input serial from the focused Settings client; no password data.
    vault_password_change: u32,
    /// The proxy preference was written: new apps start with it.
    proxy_changed,
    /// The active theme's files were replaced.
    reload_theme,
    /// Kept by the compositor, since Settings can close during airplane mode.
    remember_radios: ?rfkill.State,
    export_colors: ColorTarget,
    /// Show this config text without saving it, while a slider is dragged.
    /// Ends with `end_preview`, or when the connection closes.
    preview: []const u8,
    end_preview,
};
