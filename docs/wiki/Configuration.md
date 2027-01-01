# Configuration

The file is `$XDG_CONFIG_HOME/rediwm/config.toml`. `REDIWM_CONFIG` overrides
the path. It's written with commented defaults on first run and reloads when
you save. A parse error keeps the previous config. You can also reload with
`rediwm-msg reload`, and check status with `rediwm-msg config`.

## Experimental owned renderers

To try either owned renderer inside an existing Wayland session, use a
built checkout. The parent compositor must accept DMA-BUFs.

```sh
WLR_BACKENDS=wayland WLR_RENDERER=owned-vulkan REDIWM_SCALE=1 ./zig-out/bin/rediwm
WLR_BACKENDS=wayland WLR_RENDERER=owned-gles2 REDIWM_SCALE=1 ./zig-out/bin/rediwm
```

The override applies to one launch. Check the renderer with
`rediwm-msg runtime`. The saved GLES2 and Vulkan settings still select
the stock wlroots renderers. On hybrid-GPU systems use
`WLR_RENDER_DRM_DEVICE` to select the intended render node.
See [renderer qualification](../../TESTING.md#rediwm-vulkan-renderer).

## Sections

`[theme]`, `[input]`, `[input_method]`, `[compositor]`, `[region]`, `[animations.*]`,
`[idle]`, `[night_light]`, `[notifications]`, `[desktop]`, `[polkit]`, `[ipc]`,
`[keybinds]`, `[[outputs]]`, `[[autostart]]`, `[[window_rules]]`,
`[[notification_rules]]`, `[[sandbox_allow]]`.

## It's not full TOML

The parser reads a **line-based subset**. Don't run it through a generic TOML
formatter. The rules:

- One `key = value` per line. Arrays on one line too.
- Strings use double quotes and are taken verbatim. No escape processing, so
  `\n`, `\"` and `\u` mean exactly those characters.
- No single-quoted strings, no multiline strings or arrays, no inline tables,
  no arbitrary dotted keys, no dates.
- `#` starts a comment outside double quotes.

```toml
app_id = ["firefox", "chromium"]   # fine
```

## Theme

Colors, text sizes, corner radii and control styling belong in `[theme]`.
See the [complete theme reference](Theme.md) for every supported key and its
built-in default. Appearance preserves these overrides when it saves.

## Region & Language

Settings → Region & Language lets you choose a personal language, regional
formats and time zone. Empty choices inherit the login environment; system
defaults are unchanged. RediWM's interface currently uses English.

Personal clock and calendar preferences apply immediately and are saved in
`[region]`:

```toml
[region]
clock_24h = false
clock_show_seconds = false
clock_show_day = true
clock_date_position = "below"
first_day_of_week = "sunday"
```

`clock_24h` applies to the taskbar, calendar and built-in lock screen.
`clock_show_seconds` adds seconds to the taskbar time. `clock_show_day` shows
the date using the selected regional format (`formats`, or the inherited
locale). `clock_date_position` defaults to `"below"`; `"beside"` puts the date
after the time on horizontal taskbars. Side taskbars keep the stacked layout
where it fits. Hiding the date centers the time vertically. These three
options apply only to the taskbar clock.
`first_day_of_week` accepts any lowercase weekday name, and changes both the
weekday headings and date positions in the taskbar calendar. Existing configs
keep 12-hour time and Sunday first until changed.

## Keyboard layouts and input methods

Settings → Input → **Input Sources** adds (from a searchable list of every XKB
layout), reorders and removes keyboard layouts. They are saved as the usual
comma lists, in order:

```toml
[input]
xkb_layout = "us,de,jp"
xkb_variant = ",nodeadkeys,"   # by position
xkb_labels = ",,JP"            # optional indicator texts by position
```

XKB, X11 and Xwayland allow four layouts; later ones are ignored. The taskbar's
input source item shows the active one by its language code (EN, DE, JA) or the
label you set, and appears automatically once there is more than one source
(`~right:input_source` in `taskbar_items`; Settings can show it always or
never). Click it for the list, scroll over it to step through, or press
Super+Shift+Space (`input_source_next` / `input_source_prev`). Settings can
also turn on XKB's own switch keys (Alt+Shift, Ctrl+Shift, Caps Lock, both
Shifts), which edit `xkb_options` and switch layouts only. The lock screen
shows a layout button while there are several, and the shortcut works there.

While Fcitx 5 runs (`[input_method] env = "fcitx"` and an `[[autostart]]`
for `fcitx5 -d`), the input methods of its current group follow the layouts
in the list (its `keyboard-*` entries are left out: layouts are RediWM's).
RediWM switches between them and follows switches made in Fcitx, but never
changes Fcitx's own configuration; use `fcitx5-configtool` (Settings has a
button) to add or remove methods. Input methods also work in RediWM's own
fields: the start menu, launcher and clipboard search, Settings, desktop
rename, sticky notes and Open With. They never reach the lock screen, password
fields or the shortcut recorder.

## Handy `[compositor]` keys

Settings → Appearance includes **Dock position**, **Dock size** and **Dock hover zoom**.
Choose top, bottom, left or right; side docks stack upright icons vertically.
`dock_position = "bottom"` is the default. `dock_height` controls thickness
(height for top/bottom, width for left/right) from 48 to 96 logical pixels.
`dock_hover_zoom = 1.05` is the default; choose 1.0 to disable enlargement,
or up to 1.5. The setting applies immediately and follows the animation and
reduced-motion preferences. A hovered icon springs slightly past its zoom and
settles back, and dips just under its resting size when the pointer leaves; tune
the bounce with `[animations.dock_hover]` (`damping_ratio = 1.0` removes it).

A dock keeps maximized, tiled and newly placed windows out of its strip, beside
the taskbar's. **Auto-hide dock** (`dock_auto_hide = true`) lets windows use that
space instead: the dock hides, and appears when the pointer reaches the screen
edge it is on (and stays while the pointer is on it or its menu is open). Moving
or resizing a window, or holding a button for an app, never reveals it.

Appearance also sets the dock's look. **Dock opacity** (`dock_opacity`, 0.0 to
1.0) replaces the alpha of the dock's background, whatever color the theme gives
it; unset, the theme's own applies. **Dock corner radius** is the theme's
`dock_radius` (logical pixels, 1 to 48 in the slider); while that is 0 the dock
uses the windows' corner radius, and Appearance's **Radius** choice resets it
to follow them again. **Highlight active app** (`dock_active_highlight`, off by
default) draws a rectangle behind the focused application's icon; the running
pill under each icon shows either way. A dock icon's tooltip, the window title,
appears after the pointer has rested on it for 1.5 seconds.

Hover enlargement keeps each icon's edge nearest the screen fixed: a bottom
dock's icons grow upward, a top dock's downward, and side docks' toward the desktop.

Pinned apps (`dock_pinned_apps`) can be rearranged by dragging a pinned icon
along the dock; the order is saved. Applications, Files, Terminal, Settings and
running apps that are not pinned keep their places.

**Show Trash** (`dock_show_trash`, on by default) puts a Trash icon at the
dock's far end (right, or bottom on a side dock), past a divider; clicking it
opens the trash in the default file manager. Right-click it to remove it, which
turns the switch off.

A window launched from a dock icon (a pinned app, Files or Terminal) grows out
of that icon into its place. Its timing is `[animations.window_launch]`; with
animations off or reduced motion it opens like any other window.

The taskbar has **Left**, **Center**, and **Right** sections in Appearance.
Start and the window list default to the left, and application tray
icons plus Battery, Wi-Fi, Ethernet, Volume, and Clock to the right. Drag an item's row
anywhere into any section to reorder or move it (Escape cancels); an empty
section shows where to drop. Up/Down on a focused row handle moves it one step,
into the next section at a section's end. Visibility toggles keep its place.
The center group stays centered on the display when it fits, and shifts or
narrows the window list to avoid the side groups.

For example, `taskbar_items = ["left:start", "left:windows", "right:capture", "right:tray",
"~right:transfers", "right:battery", "~right:wifi", "~right:wired", "-right:desktop_mode", "~right:input_source",
"right:volume", "right:clock", "-right:power"]` is the default. The keyboard layout item
(`input_source`) is described under "Keyboard layouts and input methods"; older
lists gain it before Volume, automatic. The desktop mode item (`desktop_mode`)
switches between the last stacking and tiled modes like Super+Shift+W and shows the current
mode; it is off by default, and older lists gain it hidden before the keyboard
layout. Transfers (`transfers`) is automatic: it shows while Files copies, moves,
extracts or deletes, and while finished ones wait to be cleared; older lists gain
it before the battery. Its ring fills with their combined progress, and turns to
pause bars when all are paused. Its panel pauses, resumes and cancels each one
(canceling takes a second press), sends a conflict to Files to answer, and
opens where a transfer went.
Wi-Fi and Ethernet are automatic (the `~` prefix): Wi-Fi shows only when the
machine has a wireless adapter, and Ethernet only while a cable is connected;
Wi-Fi opens the network menu, Ethernet opens Settings → Network. Turning an item
on or off in Appearance is an explicit choice that overrides this, and `wifi` or
`-wifi` in the list does the same. Older lists with `network` keep working: it
is the Wi-Fi item (shown means automatic), and Ethernet is added after it.
Power is off by default on the right; enable it in Appearance to open the same
power menu as the Start menu’s power icon.
Screen capture is enabled by default at the start of the right section and
shows **Stop sharing** while recording or sharing. Move or hide it independently
in Appearance → Taskbar sections. Use `"-right:capture"` to hide it for recordings;
capture continues normally. Hiding it is not recommended because recording and
sharing can continue without a visible indicator or stop button; Settings shows
a warning while it is hidden. Existing lists gain this item enabled on the right.
Use `"-right:clock"` to hide the clock. Existing four-item status lists still
load, preserving their order and visibility alongside Start and the window list.
A theme pack can set the same list in its `[layout]` section
(see `docs/themes.md`); a `taskbar_items` of your own here takes precedence over
the theme's until you choose a theme again. The bar's gap from the screen edge,
length, corner radius and outline are `[theme]` tokens (`docs/wiki/Theme.md`).
Appearance's **Bold clock text** and **Italic clock text** switches style both
time and date (`clock_bold` and `clock_italic` in `[theme]`, or
`[taskbar_theme]` when a separate taskbar theme is selected).

| Key | Default | Notes |
| --- | --- | --- |
| `allow_tearing` | `false` | lets focused fullscreen clients request async presentation |
| `late_render` | `false` | start each frame of a stream (dragging, scrolling, animation) as late as the display allows so input made just before a refresh still reaches it: roughly one refresh period less latency for continuous input, none for a single event. Needs a display that reports presentation times (DRM); VRR, tearing and nested sessions keep the normal path, and repeated missed deadlines pause it for a while |
| `late_render_margin_ms` | `2.0` | 0.5 to 8, the least safety time kept before the refresh; it grows by itself after a miss |
| `default_file_manager`, `default_terminal` | `""` | Desktop IDs. When empty, RediWM uses Files and resolves the terminal from `$TERMINAL` or defaults to RediTerm. |
| `taskbar_position` | `"bottom"` | `top`, `bottom`, `left` or `right` |
| `taskbar_icons_only` | `false` | Window buttons show icons without titles |
| `desktop_mode_cube` | `true` | Rotate between desktop modes over the wallpaper when using the taskbar button or its menu. Reduced motion skips the turn. |
| `taskbar_auto_hide` | `false` | `true` hides the taskbar until the pointer reaches its edge, and frees its strip for windows; `false` reserves it |
| `dock_position` | `"bottom"` | `top`, `bottom`, `left` or `right`; inside the usable area beside the taskbar |
| `dock_auto_hide` | `false` | `true` hides the dock until the pointer reaches its edge, and frees its strip for windows; `false` reserves it |
| `dock_opacity` | unset | 0.0 to 1.0, the dock background's alpha; unset keeps the theme's |
| `dock_active_highlight` | `false` | `true` draws a rectangle behind the focused app's dock icon |
| `dock_show_trash` | `true` | a Trash icon at the dock's far end that opens the trash in the default file manager |
| `taskbar_items` | Start and window list left, tray/status items right, Power hidden | ordered `section:item` entries; prefix with `-` to hide an item. A side taskbar shows `left`, `center` and `right` as Top, Center and Bottom. |
| `focus_follows_mouse` | `false` | |
| `mini_map_enabled` | `true` | also the position bar of a scrolling strip |
| `mini_map_position` | `"bottom_right"` | `bottom_left`, `bottom_center`, `bottom_right` |
| `mini_map_hide_ms` | `1500` | 500 to 10000; also how long the strip's position bar stays after it settles |
| `desktop_icons_fixed` | `true` | |
| `desktop_switch_ms` | `220` | Super+arrow slide, 100 to 3000 |
| `zoom_steps` | `[1.0, 0.85, 0.70, 0.55, 0.40]` | |
| `canvas_scroll_grid` | `true` | Show a faint 200 × 200 grid anchored to the Canvas. It fades out after panning stops. |
| `canvas_edge_scroll_speed` | `"normal"` | Pointer at a Canvas edge: `slow` (1040), `normal` (2080) or `fast` (4160 logical pixels per second). |
| `camera_zoom_min` | `0.60` | Canvas fit zoom, in steps of 0.01 up to 1.00. Each canvas dimension is the output layout dimension divided by this scale. Older configs with only `canvas_columns` and `canvas_rows` use the reciprocal of the larger screen count, rounded to a whole percent. |
| `focus_zoom` | `"boost"` | `keep`, `boost`, `camera` |
| `desktop_mode` | `"canvas"` | `classic` (stacking on a fixed desktop), `canvas` (stacking with pan and zoom), `tiling` (split tiles), or `scrolling` (columns on a strip with per-display `scroll_direction`). Existing configs can still use `workspaces` for `tiling`. |
| `scroll_column_width` | `0.5` | fraction of the viewport used for a new column, from 0.05 to 1 |
| `scroll_column_widths` | `[0.333, 0.5, 0.667, 1.0]` | width presets for Super+W, up to eight fractions from 0.05 to 1 |
| `scroll_center` | `"on_overflow"` | `never`, `on_overflow` (center a column wider than the viewport), or `always` |
| `window_gap` | `0` on Canvas, `8` in tiled modes | px between snapped windows, split tiles and columns |
| `snap_to_edges` | `true` | |
| `dodge_file_drags` | `true` | file manager slides aside while you drag a file out |
| `drag_feedback` | `true` | softly lift a window during a move drag; suppressed by reduced motion |
| `drag_scale` | `1.002` | drag lift multiplier, `1.000`–`1.100`; adjustable in Appearance |
| `open_smoke` | `false` | A plume rises from the bottom of the display and resolves into the window. CRT power-on takes priority. |
| `close_smoke` | `false` | The window breaks up from the top and sweeps down off the display. CRT shutdown takes priority. |
| `smoke_color` | `"foreground"` | Opening and closing tint. Choose `foreground`, `background`, `accent`, `danger` or `black`. Black uses the theme’s `smoke_black` color, which defaults to opaque black. |
| `move_smoke` | `false` | Fast drags turn the window into smoke. The surface reforms when you slow down or stop, even while held. Restoring a maximized window gathers smoke from its previous bounds. |
| `move_smoke_color` | `"black"` | Sets the drag smoke color independently of the close effect. Accepts the same values as `smoke_color`. |
| `smoke_body_size` | `0.50` | Fraction of the original width and height at full speed (0.25–1). |
| `smoke_follow_ms` | `95` | Body response time (25–300 ms). Higher values give more lag on turns. |
| `smoke_trail_ms` | `680` | Lifetime of each section of the wake (150–1500 ms). |
| `smoke_reform_ms` | `500` | Time to restore the image after motion subsides (150–1500 ms). |
| `underwater` | `false` | Moving a window sends ripples across the wallpaper from all four edges. Works with or without drag smoke. |
| `files_single_click_open` | `true` | Files opens files and folders with one click on their icon in list or icons view |
| `files_audio_player` | `true` | Files shows a play button on MP3, FLAC and WAV files and plays them in the background player (`rediwm-player`); a default application chosen in Open With takes precedence |
| `dialog_button_order` | `"trailing"` | Order of dialog buttons in the compositor and RediWM apps: `trailing` puts the main action last (Cancel, OK), `leading` puts it first (OK, Cancel). Escape, Enter and what each button does never change. Qt apps follow it while RediWM colors them (qt5ct/qt6ct `buttonbox_layout`); with `leading`, GTK 3 dialogs that support it swap after the app restarts (`gtk-alternative-button-order`); GTK 4 apps always use `trailing` |
| `switcher_style` | `"linear"` | `linear` keeps the horizontal Alt+Tab strip; `circular` arranges app previews around a circle and stacks windows from the same app; `cover_flow` shows windows as turned cards in a row, in taskbar order on a scrolling desktop |
| `switcher_opacity`, `inactive_opacity` | `1.0` | |
| `taskbar_previews` | `true` | Hovering a taskbar window shows a live preview projected from its chip; click it to focus or restore the window |
| `popup_projection`, `start_projection` | `true` | Taskbar popups (calendar, volume, network, battery, transfers) and the start menu grow out of their item in a beam of light instead of sliding in |
| `preview_size` | `"balanced"` | `compact`, `balanced`, `detailed` or `quarter_max` |
| `projection_surface_opacity` | `0.82` | 0.55–0.92, background of a projected surface; text stays opaque |
| `projection_beam_intensity`, `projection_haze` | `1.0` | 0.08–1.0 and 0.0–1.0 |
| `projection_drift_speed` | `0.75` | 0.2–2.0, how fast the smoke in the beam drifts |
| `projection_duration_ms` | `225` | 140–360; reduced motion skips the animation |
| `projection_sheen` | `true` | A slow optical sheen across the beam and rim |
| `projection_blur` | `18` | 0–32 logical px backdrop blur behind a projected surface |
| `projection_opening` | `"scan_in"` | `scan_in` reveals the surface at full size behind a scan line that runs out from the trigger; `grow` scales it up out of the trigger |
| `projection_motion` | `"periodic"` | Beam passes after opening: `off`, `open_close` (one pass as it settles), `periodic` (now and then) or `always` (continuously); never with reduced motion |
| `projection_motion_style` | `"scan"` | `scan` sweeps a line across the surface, `trace` runs a spot of light around its outline, `both` does both |
| `projection_motion_period` | `5` | 1–20 seconds between passes; Appearance offers 2, 5 and 10 |
| `switcher_circle_bg` | `false` | `circular` style only: paint a disc behind the switcher, colored by the window chrome's own opacity (`chrome_opacity`) and darkness (`chrome_darkness`) settings |
| `terminal_opacity` | unset | 0.0 to 1.0, background alpha of terminals RediWM launches: RediTerm, Foot, kitty, Alacritty, Ghostty and WezTerm (new windows only; text stays opaque). Konsole, GNOME Terminal and other VTE terminals take it only from their own profiles. Unset keeps the opacity of your own terminal configuration. Adjustable in Appearance |
| `inactive_dim` | `true` | windows that are not the focus lose a little brightness and color; fullscreen windows never dim. Settings, Appearance has the switch |
| `inactive_dim_amount` | `0.08` | 0.0 to 0.5, the fraction of brightness and of color an unfocused window loses |
| `border_radius` | `10` | Legacy frame radius; `[theme].radius_lg` takes precedence. |
| `xwayland` | `true` | `false` means native only |
| `xwayland_native_scaling` | `false` | Advanced legacy policy: `true` rounds the highest active display scale up to an integer when the global factor is automatic. |
| `xwayland_scale` | `0` | Automatic follows the primary display exactly; 1.0–4.0 explicitly fixes the global factor and overrides the legacy policy. Relog to apply. |
| `dark_mode` | `false` | live, goes through the Settings portal |
| `placeholder_delay_ms` | `0` | splash only if the app is this slow to show, 0 disables |
| `wallpaper` | unset | file in `~/.local/share/rediwm/wallpapers`, or a path |
| `lid_close` | `"display_off"` | `display_off`, `lock`, `suspend`, `power_off`, `ignore` |
| `lock_on_suspend` | `true` | |
| `sound_theme`, `sound_enabled`, `sound_disabled_events` | `"freedesktop"`, `true`, `[]` | The [sound theme](https://specifications.freedesktop.org/sound-theme/latest/) for desktop events, `play_sound` and the Wayland system bell; whether anything plays at all; and events to leave out, by the names `get_sounds` lists. Set `sound_disabled_events = ["bell"]` to mute the bell alone. |
| `automatic_sounds` | `false` | Play sounds for logging in and out, the charger and a low battery, devices plugged in and out, volume changes and new notifications. Do not disturb and the lock screen keep them silent. The bell and `play_sound` do not need it. |

Drag lift uses a gentle spring around the grab point and returns smoothly on
release. Its timing can be adjusted with `[animations.window_drag]`.

The `circular` switcher's hub appears first and the windows grow out of it
when it opens, and collapse back into the hub the same way when it closes;
timing is `[animations.switcher_open]` and `[animations.switcher_close]`. Like
every other animation, Appearance's **Animations** switch and **Reduced
motion** make both instant.

## Outputs

```toml
[[outputs]]
name = "DP-2"
x = -1920              # negative origin is only possible here
y = 0
scale = "auto"         # "auto" or 1 to 3
width = 1920           # optional mode
height = 1080
refresh_mhz = 60000    # omit for the highest at this size
enabled = true
primary = false
transform = "normal"   # normal, 90, 180, 270, flipped variants
adaptive_sync = "auto" # variable refresh: "auto" while a game fills it, "off", "always"
night_light = false    # never tint this monitor
gamma = 1.0            # 0.5 to 2.0
hdr = "off"            # "on": HDR10 where the display supports it
sdr_white = 203        # SDR brightness on an HDR output, nits (80 to 1000)
scroll_direction = "auto" # scrolling strips: "auto", "horizontal", "vertical"
```

`scroll_direction` sets which way a scrolling workspace runs on that display.
`auto` follows the display's longer side after rotation: sideways on a
landscape display, up and down on a portrait one. A workspace takes the
direction of the display showing it, and keeps its columns and their widths
when that changes.

Omit coordinates for automatic left-to-right placement. Scale and placement
apply live. `REDIWM_SCALE` overrides every output. Changes from Settings,
`wlr-randr`, kanshi or `rediwm-msg output-config` are all saved here.

HDR is experimental. Physical display qualification remains open. [Hardware checklist](../../TESTING.md#on-a-physical-hdr10-display)

On a display whose EDID and driver take HDR10,
`hdr = "on"` sends an HDR10 signal (PQ, BT.2020, 10 bits): the desktop and
every app are drawn in linear light and SDR content is shown at `sdr_white`
cd/m², capped at the peak the display's EDID suggests. Night light still works
(in the conversion, not the gamma table); apps that set gamma ramps (gammastep,
wlsunset) are refused on that output, and the cursor is drawn by the
compositor. If the driver refuses the signal in a mode, the output stays SDR
until the mode or the setting changes. Screenshots, grim, screen sharing and
recorders get the output as SDR. Wayland clients can submit PQ/BT.2020
content at absolute luminance. SDR outputs roll off its highlights. An app
crossing displays receives the preferred description of the output showing
most of its surface. X11 and untagged buffers use the desktop white level.
On headless and nested outputs
`hdr = "on"` only blends in linear light, still sent as SDR; on other displays
it does nothing. Translucent edges and glass look slightly different in linear
light. `rediwm-msg outputs` shows `hdr`, `hdr_supported`, `hdr_linear`,
`hdr_active` (the signal is on), `hdr_refused` and `sdr_white`. Settings
offers the switch only on displays that take HDR10.

### Login screen

With `rediwm-dm`, the login screen follows the selected account’s last
working resolution, refresh rate and scale on each monitor. Set them in
**Settings → Displays**. The desktop saves them automatically after a
successful display commit. Log in once with the updated desktop to create
the snapshot. Changing accounts can change the display mode.

The monitor and connector must match, and the mode must still be supported.
Otherwise the login screen uses `greeter.toml` or the display’s preferred
mode and automatic scale. The login screen keeps its own display layout
and enabled outputs.

HDR10 follows the account only where the desktop successfully enabled it
on that monitor at that resolution and refresh rate. An older HDR-only
snapshot still controls HDR, leaving the mode and scale to the greeter.
Without a valid snapshot the login screen uses its own HDR configuration.

## Power and battery

Settings → Power & Battery (Power without a system battery) saves source-specific
preferences. Missing screen-off, sleep and lid values inherit `[idle]` and
`[compositor]`; existing configurations retain their settings. Desktops use
`power.plugged_in`. Automatic source actions default to enabled on DRM sessions,
disabled in nested/headless sessions, and never run in the greeter.

```toml
[power]
# enabled = true                 # override the session default
# lock_on_suspend = true         # otherwise inherit compositor.lock_on_suspend
docked = "follow"                # follow or keep_awake (built-in screen off)
low_battery_percent = 10         # 0 disables the warning
power_saver_percent = 0          # opt in, e.g. 15
critical_percent = 0             # opt in, e.g. 5
critical_action = "notify"       # notify, sleep, power_off
charge_limit = 0                 # leave unchanged; otherwise 50–100

[power.plugged_in]
mode = "unchanged"               # unchanged, power_saver, balanced, performance
brightness = 0                   # leave unchanged; otherwise 1–100
keyboard_brightness = -1          # leave unchanged; 0 turns off, 1–100 sets level
# blank_after_seconds = 900       # 0 = Never
# suspend_after_seconds = 0
# lid_close = "display_off"       # display_off, lock, suspend, power_off, ignore

[power.on_battery]
mode = "power_saver"
brightness = 45
keyboard_brightness = 0
dim_after_seconds = 120           # 0 disables dimming
dim_brightness = 30
blank_after_seconds = 300
suspend_after_seconds = 900
lid_close = "suspend"
```

Source actions run at login and on a confirmed plug/unplug transition. Manual
brightness and mode changes last until the next source change; editing the
active source applies only changed preferences. Fully charged and not-charging
batteries still count as plugged in when external power is online. Missing
readings retain the last source. Peripheral batteries do not enable this page's
battery controls. Screen-off and sleep deadlines are independent.

Low-battery Power Saver triggers once per discharge episode, with five percentage
points of recovery hysteresis. Recovery restores the prior/configured mode only
while the automatic change still owns it. Critical actions are opt-in, trigger
once per episode, and respect system authorization and sleep inhibitors.

In a verified Linux login session, RediWM reads the display and keyboard
backlights from sysfs and requests changes through logind. It prefers firmware
display controls, then platform controls, then raw controls. Keyboard lighting
uses only LEDs whose names end in `::kbd_backlight`. Display brightness stays
at or above one hardware step. Keyboard lighting can turn off.

Install `brightnessctl` for direct starts or systems without support for
logind brightness changes. If logind denies permission or a write times out,
RediWM does not retry that write through the helper.

Charging limits appear only when firmware exposes `charge_control_end_threshold`; changing
them requires existing write permission. RediWM never elevates for sysfs writes.
A start threshold at or above the requested end threshold is rejected. The UI
shows the firmware's readback, including any hardware rounding. Charging limits
are applied at login or when edited, not continually enforced.

## Idle and night light

```toml
[idle]
blank_after_seconds = 600    # 0 disables
suspend_after_seconds = 0    # 0 disables

[night_light]
enabled = true
schedule = "always"          # "always", "fixed" or "sun"
temperature = 5000           # 1700 to 10000 K
# fixed: day_temperature, start, end, transition_minutes (0 to 180)
# sun:   latitude, longitude
```

Night light is on by default as a soft warm tint all day.

## Window rules

Matched by glob. For each property the last matching rule wins.

```toml
[[window_rules]]
app_id = ["firefox", "chromium"]
title = "*Picture-in-Picture*"
opacity = 0.9
skip_taskbar = true
focus = false
```

- **Matchers:** `app_id`, `title`, `tag`, `x11_class`, `x11_instance`,
  `backend`, `dialog`, and `exclude_*` versions.
- **Properties:** `output`, `x`, `y`, `center`, `width`, `height`, `maximized`,
  `fullscreen`, `focus`, `depth`, `opacity`, `decorations`, `skip_taskbar`,
  `floating`, `always_on_top`.

`always_on_top = true` keeps a window above all other windows, fullscreen
ones included. **Always on Top** in a window's menu sets it for that window
until it closes, over any rule and across config reloads; a window opened
again follows the rules. Built-in rules make Firefox picture-in-picture
windows (Firefox, its Flatpak, Floorp; the app ID together with the English
title `Picture-in-Picture`, hyphenated) Always on Top, floating and unfocused
on open; a rule of yours that matches them wins, and a localized Firefox
title is not matched. Chromium-based browsers title theirs
`Picture in picture` (spaces) and give it no app ID on Wayland, so they need
a title rule such as `title = "Picture in picture"`.

To debug a rule, ask the compositor:

```sh
rediwm-msg window-rules 12                       # what matched this window
rediwm-msg match-window-rules --app-id foo       # dry run
```

`tag` comes from the client (xdg-toplevel-tag), so it's metadata, not trusted
identity.

## Floating windows

In Tiling and Scrolling, a window floats when, in this order (the first
that applies wins):

1. you floated or tiled that window (Super+Ctrl+V or **Float**/**Tile** in its
   window menu);
2. it is a dialog or a fixed-size window;
3. a `[[window_rules]]` rule sets `floating`;
4. you chose **Always float this app** or **Always tile this app** for its
   app (window menu, or `always_float_app` / `always_tile_app`);
5. its app ID matches a glob in `[compositor] floating_apps`.

```toml
[compositor]
floating_apps = ["pavucontrol", "*.Calculator"]

[keybinds]
"Super+Shift+v" = "always_float_app"   # the default
"Super+Alt+v" = "forget_app_floating"
```

Saved app choices are not a list of names. Each app ID is stored as
HMAC-SHA256 under a random key of yours, in `$XDG_STATE_HOME/rediwm/app_float`
next to the key in `app_key` (both 0600). Settings never lists them.
**Forget choice for this app** in a window's menu removes one; deleting
`app_key` forgets them all.

## `[ipc]`

```toml
[ipc]
automation = true   # synthetic input and screen capture. Restart required
```

Read once at startup. Details on [IPC](IPC.md).

## `[polkit]`

```toml
[polkit]
enable = true
helper_socket = "/run/polkit/agent-helper.socket"
```

## `[[autostart]]`

```toml
[[autostart]]
cmd = "nm-applet"    # one entry per program
```

## `[[sandbox_allow]]`

See [Protocols and Sandboxing](Protocols-and-Sandboxing.md).
