const std = @import("std");

pub const canvas_layout_presets = [_]struct { key: []const u8, name: []const u8 }{
    .{ .key = "F1", .name = "home" },
    .{ .key = "F2", .name = "work" },
    .{ .key = "F3", .name = "comms" },
};

fn canvasLayoutBindings() []const u8 {
    comptime {
        var lines: []const u8 = "";
        for (canvas_layout_presets) |preset|
            lines = lines ++ std.fmt.comptimePrint("\"super+{s}\"          = \"save_layout {s}\"\n", .{ preset.key, preset.name });
        for (canvas_layout_presets) |preset|
            lines = lines ++ std.fmt.comptimePrint("\"ctrl+super+{s}\"     = \"restore_layout {s}\"\n", .{ preset.key, preset.name });
        return lines;
    }
}

// Documented default written to $XDG_CONFIG_HOME/rediwm/config.toml on first run.
pub const source =
    \\# ~/.config/rediwm/config.toml
    \\# Line-based TOML subset: one assignment/array per line, double-quoted strings.
    \\# Escape decoding applies to shortcut commands. No literal/multiline
    \\# strings, inline tables or dotted keys.
    \\# See README.md, Configuration, for the supported syntax.
    \\
    \\# ───────────────────────────────────────────────
    \\# Theme — merged with/replaces REDIWM_THEME
    \\# ───────────────────────────────────────────────
    \\[theme]
    \\font         = "Manrope"
    \\mono_font    = "JetBrains Mono"
    \\# start_button_icon = "/absolute/path/to/logo.svg" # omitted/empty: bundled Redi logo
    \\font_size    = 13.0
    \\title_size = 13.5          # window title font size, independent of titlebar height
    \\# chrome_height = 46.0     # optional override, 28–84px; default 46 Buttons / 42 Border
    \\chrome_control_gap = 4.0   # gap between window controls, 0–24px
    \\radius       = 5.0          # --r-sm base
    \\chrome_round_buttons = false # true: circular window controls and pill-shaped tabs
    \\bg           = "#090b18"    # shell background
    \\fg           = "#eef1fb"    # --text
    \\dim          = "#9aa2c4"    # --text-dim
    \\faint        = "#666d92"    # --text-faint
    \\accent       = "#5eead4"
    \\accent_2     = "#a78bfa"
    \\accent_3     = "#f472b6"
    \\danger       = "#f87171"
    \\glass        = "rgba(15,19,38,0.56)"
    \\border       = "rgba(255,255,255,0.09)"
    \\caret_width  = 1.5          # text insertion caret, not the mouse pointer
    \\scrollbar_width = 8.0      # every scrollbar, 4–24 logical px
    \\selection_alpha = 0.35       # highlight opacity when it follows the accent
    \\taskbar_size = 44.0         # taskbar height in pixels (36.0 to 84.0)
    \\# taskbar_width = 220.0      # side taskbar width in logical pixels (36–400)
    \\# taskbar_icon_width = 44.0  # side width in icons-only mode (36–400)
    \\# taskbar_edge_gap = 0       # floating taskbar: px between it and the screen edge (0–64)
    \\# taskbar_length   = 100     # percent of the screen edge it spans (20–100)
    \\# taskbar_radius   = 0       # corner radius in px; a pill at half the taskbar size
    \\# taskbar_outline_width = 1  # the bar's outline, px (0–8); color: taskbar_outline
    \\# taskbar_outline = "rgba(255,255,255,0.06)"   # unset follows border_soft
    \\chip_width  = 220.0        # preferred window item width, 64–400px; shrinks to fit
    \\chip_gap     = 4.0          # gap between taskbar window-item pills; also sets
    \\                            # each pill's top/bottom margin in the bar (capped)
    \\start_button_gap = 4.0     # gap to the left of the start button and between start button and first pill
    \\start_button_icon_size = 36.0  # start button logo size; capped to the button itself
    \\# start_menu_width = 560.0       # start menu size; omitted or 0 sizes it to the screen
    \\# start_menu_max_height = 600.0
    \\start_menu_left_pad = 2.0          # start menu distance from left edge
    \\start_menu_bottom_pad = 6.0        # start menu gap above the taskbar
    \\start_menu_icon_left_pad = 12.0   # start menu app row left/right inset
    \\start_menu_icon_bottom_pad = 6.0   # start menu app row top/bottom inset
    \\# More colors and styling: docs/wiki/Theme.md (all keys are optional).
    \\# control_thumb = "#ffffff"     # sliders and toggle thumbs
    \\# toggle_track = "rgba(255,255,255,0.12)"
    \\# slider_track_height = 5.5
    \\# app_text_size = 13.0
    \\# app_heading_size = 12.0
    \\# app_status_size = 11.5
    \\# desktop_selection = "rgba(237,27,46,0.15)"
    \\# battery_full = "#20e29d"
    \\# shell_accent = "#ed1b2e"      # unset follows start_menu_selected_marker
    \\# caret        = "#5eead4"   # unset follows whichever accent is in effect
    \\# selection    = "#5eead4"   # likewise, at selection_alpha
    \\# selection_fg = "#0a0e22"   # unset leaves selected text its normal color
    \\
    \\# ───────────────────────────────────────────────
    \\# Input devices
    \\# ───────────────────────────────────────────────
    \\[input]
    \\natural_scroll    = true
    \\pointer_speed         = 0.0       # -1.0 to 1.0
    \\pointer_speed_touchpad = 0.0       # -1.0 to 1.0
    \\accel_profile         = "bezier"   # flat | bezier
    \\accel_p1              = [0.0, 0.0]
    \\accel_p2              = [0.15, 1.0]
    \\accel_max_speed       = 10.0     # counts/ms at which curve reaches 1.0
    \\pan_speed         = 2.0      # 1.0-4.0, pan distance multiplier for drags and swipes
    \\canvas_three_finger_pan = true # pan the Canvas with a three-finger touchpad swipe
    \\titlebar_scroll_window_actions = false # wheel on titlebar: maximize, restore, minimize
    \\pan_modifier      = "super_alt" # super_alt | super: hold to pan by moving the pointer;
    \\                              # Super+Alt+wheel always zooms the whole desktop
    \\middle_button_pan = true      # middle-mouse-button drag pans the canvas; false leaves modifier-drag
    \\                              # panning intact and frees the middle button for client use
    \\wheel_acceleration     = 1.0  # 0-4; fast mouse-wheel runs scroll further per notch (0 = off)
    \\wheel_acceleration_max = 5.0  # 1-20; cap on the per-notch multiplier
    \\# wheel_acceleration_exclude = ["some-game"]  # app ids (prefix match) that get plain notches
    \\smooth_scroll     = false     # glide mouse-wheel notches in apps too (shell panels always glide)
    \\# smooth_scroll_exclude = ["brave", "chromium", "google-chrome", "microsoft-edge", "vivaldi",
    \\#                          "opera", "firefox", "librewolf", "floorp", "zen"]  # default: browsers,
    \\#                          # which smooth wheel scrolling themselves
    \\wheel_debounce_ms = 60        # 0-200; ignore a wheel click against the run this soon after
    \\                              # the last one (worn wheels bounce); 0 = off
    \\left_handed      = false     # true swaps left/right mouse buttons (touchpad: tap and click too)
    \\tap_to_click      = true
    \\tap_drag          = true
    \\click_lock        = false    # libinput 1.33: supported mouse and trackpoint devices
    \\tap_button_map    = "device_default" # lrm, lmr, lrn (left/right/none)
    \\tap_drag_fingers  = "device_default" # single, single_two, single_two_three
    \\disable_while_typing = true
    \\disable_while_typing_touchpad = true
    \\strict_disable_while_typing = false # native KMS: all physical keyboards on the same seat, 500 ms
    \\# Empty XKB names use XKB_DEFAULT_* or system defaults.
    \\# Several layouts are input sources (at most 4): the taskbar shows the active
    \\# one and switches on click; super+shift+space cycles them.
    \\xkb_layout = ""              # e.g. "fr" for AZERTY, "us,ru"
    \\xkb_variant = ""             # by position, e.g. ",nodeadkeys"
    \\xkb_labels = ""              # optional indicator texts by position, e.g. ",,JP"
    \\xkb_options = ""             # e.g. "grp:caps_toggle"
    \\xkb_model = ""
    \\key_repeat_delay  = 400       # ms
    \\key_repeat_rate   = 25        # keys/sec
    \\cursor_theme      = "default"   # "default" = system cursor theme; or "phinger-cursors-dark" / "phinger-cursors-light" (bundled)
    \\# hyprcursor_theme = ""        # Hyprcursor directory id; cursor_theme stays the Xcursor companion
    \\cursor_size       = 32
    \\caret_blink_ms    = 1060      # full on+off cycle; 0 = never blink
    \\caret_blink_timeout = 10      # seconds idle before it goes solid; 0 = never
    \\caret_motion_ms   = 80        # glide between positions (editor lines glide 1.5x as long); 0 = snap
    \\# Pointer values above are defaults. Settings > Input saves only changed
    \\# values in [[input_device]] records keyed by a stable generated id.
    \\# Omitted device fields inherit these defaults; delete a field to reset it.
    \\# Device fields: pointer_speed, natural_scroll, left_handed, tap_to_click,
    \\# tap_drag, click_lock, tap_button_map, tap_drag_fingers, disable_while_typing.
    \\# Disable while typing and pointer speed inherit the *_touchpad
    \\# defaults on touchpads. Scroll direction is controlled per device.
    \\# Touchscreens use the same record table with a generated touch-v1: id.
    \\# Set output = "DP-1" to assign a touchscreen to a display.
    \\# Omit output for automatic mapping. An unavailable assigned display pauses
    \\# touch delivery until it returns. Settings > Input can manage assignments.
    \\
    \\# ───────────────────────────────────────────────
    \\# Compositor behavior
    \\# ───────────────────────────────────────────────
    \\[input_method]
    \\env = "none"                 # none | fcitx | ibus; daemon uses [[autostart]]
    \\
    \\[compositor]
    \\# "classic" stacks windows in a fixed view. "canvas" adds pan and zoom.
    \\# "tiling" splits the screen; "scrolling" puts windows on a strip.
    \\# Override workspace shortcuts in [keybinds.workspace]. Super+Shift+W
    \\# (toggle_desktop_mode) switches between the last stacking and tiled modes.
    \\desktop_mode = "canvas"     # classic | canvas | tiling | scrolling
    \\titlebar_visibility = "on_hover" # Top bar with side controls: always_visible, on_hover, hidden
    \\other_app_chrome = "automatic" # RediWM frames for other applications: automatic, always, never
    \\workspace_window_chrome = true # show RediWM window chrome in Tiling and Scrolling
    \\panorama_angle = 65         # 0 flat to 100 pronounced
    \\panorama_width = 22         # percent of output width for each side pane
    \\panorama_peripheral_height = 40 # outer side edges: 0 as tall as the center, 100 full perspective
    \\panorama_height = 90        # 50 to 100 percent overall vertical scale
    \\panorama_zoom = 110         # 60 to 125 percent zoom in the center pane; below 100 shows more
    \\panorama_peripheral_zoom = 110 # 60 to 125 percent zoom in both side panes
    \\# Scrolling: the widths Super+W steps a column through (fractions of the
    \\# screen), a new column's width, and when focus centers a column:
    \\# never, on_overflow (one wider than the screen) or always.
    \\scroll_column_widths = [0.333, 0.5, 0.667, 1.0]
    \\scroll_column_width = 0.5
    \\scroll_center = "on_overflow"
    \\floating_apps = []          # app ID glob patterns that float in workspaces
    \\# Let a fullscreen or borderless game that asks for it (VSync off) show
    \\# frames at once instead of at the next refresh. The picture may tear.
    \\renderer = "auto" # auto, vulkan or gles2; applies at sign-in
    \\allow_tearing = false
    \\# Render as late as the display allows, so input made just before a refresh
    \\# still reaches it. Only displays that report presentation times qualify
    \\# (DRM; not VRR, tearing or nested ones), and it steps back by itself when
    \\# deadlines are missed. The margin is the least safety time kept (ms).
    \\late_render = false
    \\late_render_margin_ms = 2.0
    \\# Desktop application IDs; empty keeps Files and $TERMINAL or RediTerm.
    \\default_file_manager = ""
    \\default_terminal = ""
    \\dock_enabled = false # compact launcher alongside the taskbar
    \\dock_position = "bottom" # top, bottom, left or right
    \\dock_height = 68 # thickness in logical px; 48-96, icons and spacing resize together
    \\dock_hover_zoom = 1.05 # 1.0-1.5; 1.0 disables icon enlargement on hover
    \\dock_auto_hide = false # show the dock only when the pointer reaches its edge; false reserves its space
    \\# dock_opacity = 0.8 # 0.0-1.0 background alpha. Unset keeps the theme's own
    \\dock_active_highlight = false # draw a rectangle behind the focused app's icon
    \\dock_show_trash = true # a Trash icon at the dock's far end; opens the trash in Files
    \\dock_hidden_shortcuts = [] # applications, files, terminal, settings
    \\dock_pinned_apps = [] # desktop entry IDs pinned by dragging them from the start menu
    \\# Taskbar sections, ordered within each section; prefix with - to hide an item.
    \\taskbar_position = "bottom" # top, bottom, left or right
    \\# taskbar_icons_only = false # hide titles from window buttons
    \\taskbar_auto_hide = false # show the taskbar only when the pointer reaches its edge; false reserves its space
    \\desktop_mode_cube = true # rotate the desktop when switching modes from the taskbar
    \\taskbar_alignment = "center" # left, center or right; visible below 100% length
    \\taskbar_items = ["left:start", "left:windows", "right:capture", "right:tray", "~right:transfers", "right:battery", "~right:wifi", "~right:wired", "-right:desktop_mode", "~right:input_source", "right:volume", "right:clock", "-right:power", "right:notifications"]
    \\# A ~ prefix (~right:wifi, ~right:wired) shows the item only while a wireless adapter
    \\# exists, or a cable is connected, and ~right:input_source while there is more than
    \\# one keyboard layout or input method; a plain or - entry always shows or hides it.
    \\# Hiding capture (-right:capture) removes the recording/sharing indicator; not recommended.
    \\focus_follows_mouse   = false
    \\clipboard_history     = false  # reads copies into session memory, including possible secrets, and can consume one-time pastes
    \\mini_map_enabled     = true
    \\mini_map_position    = "bottom_right" # bottom_left, bottom_center, bottom_right
    \\mini_map_hide_ms     = 1500  # idle delay before hiding, 500-10000 ms
    \\desktop_icons_fixed   = true   # keep desktop icons fixed on screen
    \\desktop_switch_ms     = 220    # Super+arrow desktop slide, 100-3000 ms
    \\zoom_steps            = [1.0, 0.85, 0.70, 0.55, 0.40]
    \\camera_zoom_min       = 0.60   # whole canvas fits at this zoom
    \\canvas_edge_scroll_speed = "normal" # slow, normal or fast
    \\canvas_scroll_grid = true
    \\focus_zoom            = "boost" # Window switching: keep, boost, or camera
    \\# Default tile gap: 0 px in canvas, 8 px in workspaces. Uncomment to override.
    \\# window_gap          = 8      # px around and between tiled windows
    \\snap_to_edges         = true   # drag a window to a screen edge to tile or maximize it
    \\drag_feedback         = true   # softly lift a window while dragging it
    \\drag_scale            = 1.002  # drag lift multiplier, 1.000-1.100
    \\dodge_file_drags      = true   # a file manager slides aside while you drag a file out of it
    \\files_single_click_open = true # Files: one click on an icon opens the file or folder
    \\files_audio_player    = true # Files: play audio files in the built-in player, with a play button on each row
    \\files_folders_first   = true # Files: folders before files, unless changed for a folder in Files
    \\files_auto_folder_sizes = true # Files: calculate sizes for visible folders on local drives
    \\screenshot_save_to_disk = true # Save interactive screenshots to disk as well as copying them
    \\dialog_button_order   = "trailing" # dialogs: "trailing" puts the main action last (Cancel, OK), "leading" first (OK, Cancel)
    \\window_controls       = "buttons" # "buttons": minimize, maximize, close in the titlebar; "border": a control band round each window (click an edge to tile, maximize or minimize, drag it to move)
    \\# window_grid         = true    # Super+click on a window opens a 3x3 grid: tile, maximize, minimize, close (unset: on with window_controls = "border")
    \\window_grid_flick     = true    # in the window grid, leaving the grid through a cell runs it
    \\switcher_style        = "linear" # linear, circular or cover_flow; circular stacks windows from the same app, cover_flow follows the taskbar in scrolling mode
    \\switcher_opacity      = 1.0   # 0.0-1.0, background only; previews stay opaque
    \\switcher_circle_bg    = false # circular style only: paint a disc behind it, using window chrome's opacity/darkness
    \\taskbar_previews      = true  # hovering or focusing a taskbar window shows a live preview projected from it
    \\popup_projection      = true  # taskbar popups (calendar, volume, network, battery, transfers) grow out of their item in a beam of light
    \\start_projection      = true  # the start menu grows out of the start button the same way
    \\preview_size          = "balanced" # compact, balanced, detailed or quarter_max
    \\projection_surface_opacity = 0.82 # 0.55-0.92, background of a projected surface; text stays opaque
    \\projection_beams      = true  # emitter smoke; the outline remains when false
    \\projection_beam_intensity  = 1.0  # 0.08-1.0
    \\projection_haze       = 1.0   # 0.0-1.0, smoke in the beam; only while popup_material_enabled
    \\projection_drift_speed = 0.75 # 0.2-2.0, how fast the smoke drifts (beam and popup smoke)
    \\projection_duration_ms = 225  # 140-360, opening time; reduced motion skips it
    \\projection_sheen      = true  # a subtle change in smoke illumination
    \\projection_blur       = 18    # 0-32 logical px backdrop blur behind a projected surface
    \\projection_opening    = "scan_in" # grow out of the trigger, or scan_in: revealed from the trigger's side by a scan line
    \\projection_outline_trace = true # loop a light dot along the themed rim while the surface is open
    \\text_field_focus_trace = true # loop a light dot around the focused text field
    \\button_underglow_enabled = false # glow below hovered and keyboard-focused shared buttons
    \\button_underglow_style = "theme_accent" # theme_accent | rainbow | warm | cool | soft_white
    \\projection_widget_focus = true # the beam also projects the control under the pointer on a projected surface
    \\popup_material_enabled = false # shader backgrounds behind the Start menu and taskbar popups' controls
    \\taskbar_material_enabled = false # independent static taskbar material
    \\taskbar_material = "clear" # frosted or clear
    \\taskbar_material_intensity = 0.65 # 0.0-1.0
    \\popup_material        = "smoke" # smoke, frosted (translucent glass over the blurred backdrop) or clear (no background)
    \\popup_material_intensity = 0.65 # 0.0-1.0
    \\popup_material_animated = true # let the material drift; reduced motion keeps it still
    \\ghost_trails = false
    \\window_cloth = false
    \\liquid_collisions = false
    \\underwater = false
    \\crt_power_on = false
    \\crt_shutdown = false
    \\open_smoke = false
    \\close_smoke = false
    \\smoke_color = "foreground" # foreground, background, accent, danger or black
    \\move_smoke = false
    \\move_smoke_color = "black" # same choices as smoke_color
    \\smoke_body_size = 0.50 # fraction of the frame at speed, 0.25-1
    \\smoke_follow_ms = 95 # larger values give more lag, 25-300
    \\smoke_trail_ms = 680 # wake lifetime, 150-1500
    \\smoke_reform_ms = 500 # time to reform at rest, 150-1500
    \\inactive_opacity      = 1.0   # 0.0-1.0, 1.0 = no change
    \\# terminal_opacity   = 0.9   # 0.0-1.0 terminal background (RediTerm, Foot, kitty, Alacritty, Ghostty, WezTerm); new windows only. Unset keeps their own
    \\inactive_dim          = true  # windows that are not the focus lose a little brightness and color
    \\inactive_dim_amount   = 0.08  # 0.0-0.5, how much they lose (fullscreen windows never dim)
    \\border_radius         = 10    # window corner radius
    \\xwayland              = true  # X11 apps via Xwayland; false keeps native-only
    \\xwayland_native_scaling = false # sharp X11 apps on fractional scales (requires restart)
    \\xwayland_scale = 0 # global render factor: 0 = automatic, 1.0-4.0 = explicit (requires restart)
    \\dark_mode             = false # apps and web pages prefer dark (live; via the Settings portal)
    \\follow_app_colors     = false # keep GTK/Qt application colors in sync with the main theme
    \\placeholder_delay_ms  = 0     # show splash only if app hasn't appeared after N ms (0 disables)
    \\# wallpaper = ""               # empty = RediWM's; a file in ~/.local/share/rediwm/wallpapers, or a path
    \\automatic_sounds      = false # play the sound theme's sounds for desktop events (Settings > Audio)
    \\lid_close             = "display_off" # closing the laptop lid: display_off (built-in screen off while another display is on), lock, suspend, power_off, ignore
    \\lock_on_suspend       = true  # lock before the system sleeps (menu, lid, idle or another program)
    \\
    \\# ───────────────────────────────────────────────
    \\# Region & Language — this user's RediWM session only, not system defaults
    \\# ───────────────────────────────────────────────
    \\[region]
    \\timezone = ""              # empty inherits login; e.g. Pacific/Auckland
    \\language = ""              # installed locale for new apps; e.g. en_NZ.utf8
    \\formats = ""               # installed locale for regional date/number/currency formats
    \\clock_24h = false           # taskbar, calendar and lock screen
    \\clock_show_seconds = false # taskbar clock only
    \\clock_show_day = true      # taskbar date, in regional format
    \\clock_date_position = "below" # "below" or "beside" on horizontal taskbars
    \\first_day_of_week = "sunday" # any lowercase weekday name
    \\
    \\# ───────────────────────────────────────────────
    \\# Animations — springs by default; hot-reload keeps in-flight velocity
    \\# ───────────────────────────────────────────────
    \\# Optional soft flame and glow effects while moving, resizing and
    \\# minimizing windows. No effect resources or
    \\# animation wakeups while disabled. Respects animations/reduced motion.
    \\# Settings → Appearance → Effects switches each one on and off.
    \\# [effects.window_move]
    \\# enabled = false
    \\# preset = "soft_flame"
    \\# Minimizing follows window_move unless configured separately:
    \\# [effects.window_minimize]
    \\# enabled = true
    \\# preset = "soft_flame"
    \\# Resizing also follows window_move unless configured separately:
    \\# [effects.window_resize]
    \\# enabled = true
    \\# preset = "soft_flame"
    \\# [effects.presets.soft_flame]
    \\# type = "flame_ribbon"
    \\# color = "#ff1820"          # overrides the shell accent
    \\# core_color = "#ffe0c0"     # overrides a lighter shade of color
    \\# opacity = 0.9
    \\# width_px = 56
    \\# max_length_px = 420
    \\# lifetime_ms = 3000        # 50–10000; linger after movement
    \\# turbulence = 0.3
    \\# quality = "balanced"       # low | balanced | high
    \\#
    \\# [animations]
    \\# enabled = true
    \\# speed = 1.0                 # 0 = jump to the target; 0.5 = half speed
    \\# reduced_motion = "auto"     # auto | on | off — auto follows enable-animations
    \\#
    \\# [animations.panel_slide]
    \\# spring = { damping_ratio = 1.0, stiffness = 900 }
    \\#
    \\# [animations.wheel_scroll]    # mouse-wheel glide in shell panels; off = true to step
    \\# spring = { damping_ratio = 1.0, stiffness = 800 }
    \\#
    \\# [animations.dock_hover]      # dock icon zoom; damping_ratio 1.0 = no bounce
    \\# spring = { damping_ratio = 0.5, stiffness = 600 }
    \\#
    \\# [animations.taskbar_press]
    \\# duration_ms = 90
    \\# ease = "out_cubic"
    \\#
    \\# [animations.camera_pan]
    \\# duration_ms = 160
    \\# ease = "out_cubic"
    \\# decay_rate = 0.998
    \\#
    \\# [animations.session_reveal]  # the desktop's fade in from black at login
    \\# duration_ms = 420             # off = true shows it at once
    \\# ease = "in_out_sine"
    \\
    \\# ───────────────────────────────────────────────
    \\# Authentication
    \\# ───────────────────────────────────────────────
    \\# Native authentication agent (real login sessions only).
    \\[polkit]
    \\enable = true
    \\helper_socket = "/run/polkit/agent-helper.socket"
    \\# Reload affects new requests; accepted requests finish with their old settings.
    \\
    \\# ───────────────────────────────────────────────
    \\# Idle policy
    \\# ───────────────────────────────────────────────
    \\[idle]
    \\# enabled = true             # default: true for login mode, false for nested/headless
    \\blank_after_seconds = 600   # 0 disables display blanking
    \\suspend_after_seconds = 0   # 0 disables automatic suspend
    \\
    \\# ───────────────────────────────────────────────
    \\# Night light and color temperature
    \\# On by default: a soft warm tint, all day. Set enabled = false to turn
    \\# it off, or switch schedule to "fixed"/"sun" to only warm up at night.
    \\# ───────────────────────────────────────────────
    \\[night_light]
    \\enabled = true
    \\schedule = "always"         # "always" | "fixed" | "sun"
    \\temperature = 5000          # K, 1700–10000; used for "always" and as the night target for "fixed"/"sun"
    \\#
    \\# schedule = "fixed"
    \\# day_temperature = 6500      # K by day; 6500 = neutral
    \\# start = "21:00"             # warming begins
    \\# end = "07:00"               # cooling begins
    \\# transition_minutes = 30     # ramp length, 0–180
    \\#
    \\# schedule = "sun"
    \\# latitude = 51.51            # −90 to 90
    \\# longitude = -0.13           # −180 to 180
    \\
    \\# Output overrides, matched by name (see this
    \\# compositor's own output list). Omit coordinates to keep automatic
    \\# left-to-right placement. scale defaults to "auto" (EDID density on DRM).
    \\# Numeric scale accepts 1–3; REDIWM_SCALE overrides all outputs.
    \\# Scale and placement changes apply live.
    \\# Uncomment to put a second monitor to the left of the primary, at a
    \\# negative x - the only way to give an output a negative origin:
    \\# [[outputs]]
    \\# name = "DP-1"
    \\# scale = "auto"
    \\# width = 1920               # optional display mode, saved by Displays
    \\# height = 1080
    \\# refresh_mhz = 60000        # 60 Hz; omit to use highest at this size
    \\# x = 0
    \\# y = 0
    \\# enabled = true             # set false to keep this monitor disabled
    \\# primary = true             # preferred fallback output
    \\# transform = "normal"       # normal, 90, 180, 270, or flipped variants
    \\# adaptive_sync = "auto"     # variable refresh: "auto" while a game fills it, "off", "always"
    \\# hdr = "off"                # "on": HDR10 where the display supports it (experimental)
    \\# sdr_white = 203            # SDR brightness on an HDR output, in nits (80 to 1000)
    \\# scroll_direction = "auto"  # scrolling strips: "auto" (the longer side), "horizontal", "vertical"
    \\#
    \\# [[outputs]]
    \\# name = "DP-2"
    \\# x = -1920
    \\# y = 0
    \\# primary = false
    \\# transform = "normal"
    \\# night_light = false         # color-critical monitor: never tinted
    \\# gamma = 1.0                 # 0.5–2.0; applies with or without night light
    \\
    \\# ───────────────────────────────────────────────
    \\# Startup applications
    \\# ───────────────────────────────────────────────
    \\# [[autostart]]
    \\# cmd = "nm-applet"           # one entry per program
    \\
    \\[desktop]
    \\enabled = true                # desktop icons and wallpaper from ~/Desktop
    \\show_home = true
    \\show_trash = true
    \\show_mounted_volumes = true
    \\
    \\[services]
    \\secret_service_enabled = true # Start RediWM Secret Service when available
    \\secret_service_login_unlock = false # Opt in to matching-password vault unlock at a supported login
    \\
    \\[storage]
    \\automount_removable = false
    \\
    \\# [notifications]
    \\# daemon = "dunst"            # optional external daemon; restart required
    \\# game_dnd = true             # no toasts over a fullscreen or borderless game (critical still show)
    \\
    \\# [ipc]
    \\# automation = true           # IPC synthetic input and screen capture; restart required
    \\
    \\# ───────────────────────────────────────────────
    \\# Window rules
    \\# ───────────────────────────────────────────────
    \\# Ordered rules match windows by identity and set initial placement, size,
    \\# decorations or live properties. For each property the last matching rule wins.
    \\# Patterns are case-sensitive globs (* matches any sequence, ? matches one UTF-8 char).
    \\#
    \\# [[window_rules]]
    \\# app_id = "org.telegram.desktop"
    \\# exclude_title = "Media viewer"
    \\# output = "DP-2"
    \\# center = true
    \\# width = 900
    \\# height = 700
    \\#
    \\# Firefox picture-in-picture windows are Always on Top, floating and
    \\# unfocused on open by a built-in rule; a rule here that matches them wins.
    \\# Chromium-based browsers need one of their own:
    \\#
    \\# [[window_rules]]
    \\# title = "Picture in picture"
    \\# always_on_top = true
    \\# floating = true
    \\# focus = false
    \\
    \\# ───────────────────────────────────────────────
    \\# Keybindings
    \\# Format: "modifiers+key" = "action [args]"
    \\# Modifiers: super/mod, ctrl, alt, shift
    \\# ───────────────────────────────────────────────
    \\# Managed shortcuts can persist without a key in [shortcut_commands].
    \\# [shortcut_commands]
    \\# editor = "rediwm-editor \"Notes for today.txt\""
    \\# In [keybinds] or [keybinds.workspace], assign "custom_command editor".
    \\# Whitespace separates arguments outside quotes. A backslash escapes the
    \\# next character outside single quotes. An unquoted leading ~ or ~/ uses
    \\# HOME when set. $NAME and ${NAME} expand outside single quotes, without
    \\# splitting the result. Unset variables expand to empty.
    \\# These commands run directly. Use sh -c to request shell syntax.
    \\# Legacy spawn bindings continue to use shell command lines.
    \\[keybinds]
    \\# Laptop controls (also available while menus or the lock screen are open)
    \\"XF86AudioRaiseVolume" = "volume_up"
    \\"XF86AudioLowerVolume" = "volume_down"
    \\"XF86AudioMute" = "volume_mute"
    \\"XF86AudioMicMute" = "mic_mute"
    \\"XF86MonBrightnessUp" = "brightness_up"
    \\"XF86MonBrightnessDown" = "brightness_down"
    \\
    \\# Application launch
    \\"super+t"           = "spawn default-terminal"
    \\"super+b"           = "spawn firefox"
    \\"super+e"           = "spawn default-file-manager"
    \\"super+space"       = "toggle_start_menu"
    \\"super+v"           = "toggle_clipboard"
    \\"ctrl+period"       = "toggle_emoji"
    \\"super+shift+space" = "input_source_next"
    \\
    \\# Window management
    \\"super+q"           = "close_window"
    \\"Alt+F4"            = "close_window"
    \\"super+g"           = "open_window_grid"
    \\"Menu"              = "open_window_grid"
    \\"super+d"           = "show_desktop"
    \\"super+f"           = "toggle_fullscreen"
    \\"super+m"           = "toggle_maximize"
    \\# Canvas <-> last tiled mode; the workspace preset keeps this key too
    \\"super+shift+w"     = "toggle_desktop_mode"
    \\# Halves and quarters; dragging a window to a screen edge snaps it too
    \\"super+shift+left"  = "tile_left"
    \\"super+shift+right" = "tile_right"
    \\"super+shift+up"    = "tile_up"
    \\"super+shift+down"  = "tile_down"
    \\
    \\# ZUI spatial
    \\"super+1"           = "set_depth 0"
    \\"super+2"           = "set_depth 1"
    \\"super+3"           = "set_depth 2"
    \\"super+4"           = "set_depth 3"
    \\"super+5"           = "set_depth 4"
    \\"super+equal"       = "zoom_in"
    \\"super+minus"       = "zoom_out"
    \\"super+0"           = "zoom_reset"
    \\
    \\# Camera
    \\"super+a"           = "toggle_overview"
    \\"super+p"           = "toggle_panorama"
    \\"super+shift+equal" = "camera_zoom_in"
    \\"super+shift+minus" = "camera_zoom_out"
    \\"super+shift+0"     = "camera_zoom_reset"
    \\
    \\# Focus and screen-sized canvas panning
    \\"alt+tab"           = "focus_next"
    \\"alt+shift+tab"     = "focus_prev"
    \\"ctrl+tab"          = "focus_next"
    \\"ctrl+shift+tab"    = "focus_prev"
    \\"super+left"        = "pan_left"
    \\"super+right"       = "pan_right"
    \\"super+up"          = "pan_up"
    \\"super+down"        = "pan_down"
    \\
    \\"super+ctrl+left" = "focus_left"
    \\"super+ctrl+right" = "focus_right"
    \\"super+ctrl+up" = "focus_up"
    \\"super+ctrl+down" = "focus_down"
    \\# Session
    \\"super+l"           = "lock_screen"
    \\"ctrl+alt+l"        = "lock_screen"
    \\"super+shift+e"     = "quit"
    \\"ctrl+alt+delete"   = "open_system_monitor"
    \\# Take shortcuts back from a VM or remote desktop that captured the keyboard
    \\"super+escape"      = "restore_shortcuts"
    \\
    \\# Screenshots
    \\"ctrl+shift+s"      = "screenshot_region"
    \\"ctrl+shift+r"      = "record_screen"
    \\"super+print"       = "screenshot_output"
    \\"print"             = "screenshot_output"
    \\
    \\# Canvas bookmarks
++ "\n" ++ canvasLayoutBindings() ++
    \\
    \\# Undo last spatial action (move, resize, zoom, pan, or focus)
    \\"super+z"           = "undo"
    \\
    \\# ───────────────────────────────────────────────
    \\# Sandboxed app allowances (security-context-v1)
    \\# ───────────────────────────────────────────────
    \\# Sandboxed clients (such as Flatpaks) connected through a security context
    \\# see a restricted set of Wayland globals and are denied IPC access by default.
    \\# Capabilities can be granted per app ID. On reload, Wayland global grants
    \\# apply to new connections (globals an app already bound stay bound until it
    \\# reconnects); IPC allowances take effect immediately.
    \\#
    \\# [[sandbox_allow]]
    \\# app_id = "com.obsproject.Studio"   # exact match on the security-context app id
    \\# engine = "org.flatpak"             # optional; default matches any engine
    \\# allow  = ["capture"]               # groups: capture, windows, clipboard, input,
    \\#                                    # input_method, outputs, lock, layer_shell,
    \\#                                    # idle, ipc, automation
;
