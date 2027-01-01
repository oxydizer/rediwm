# Theme reference

Put these keys in `[theme]` in `$XDG_CONFIG_HOME/rediwm/config.toml`.
`REDIWM_CONFIG` selects another config file; `REDIWM_THEME` overlays another
file's `[theme]` section. Omitted keys use the built-in defaults below, and
Appearance saves custom tokens along with its sliders and selectors.

## Window Chrome

In **Settings → Appearance → Window Chrome**, choose **Top** for a horizontal
titlebar or **Left** or **Right** for a vertical one. This works with any
theme on windows decorated by RediWM.

**Tab position** applies to apps that publish tabs, such as Files. **Auto**
keeps tabs with the titlebar. **Top** keeps them above the content. **Side**
uses the same edge as a vertical titlebar or the right edge with a horizontal
titlebar. Use the button at the bottom of a tab rail to show or hide labels.
Windows without side tabs, including Settings, have no expansion button.
If the rail fills up, an up or down arrow appears wherever more tabs are
available. Click it to select the nearest hidden tab. The active tab uses
the same shell accent as a horizontal tab.

**Window stack position** chooses the left or right edge for parked windows,
independently of the dock and titlebar. Click the double arrow to park a
window. Its app icon appears at the top of the stack entry, and the arrows
reverse to bring the window back. Changing the edge moves the whole stack.

The defaults in `[theme]` are `chrome_position = "top"` (also `"left"` or
`"right"`), `tab_position = "follow"` (also `"top"` or `"side"`), and
`stack_position = "left"` (also `"right"`).

## Theme packs and the picker

The picker offers RediWM Dark, RediWM Light and Redi Blue. Redi Blue uses deep
navy surfaces, blue selection fills and brighter azure focus outlines. Window
edges have a subtle hover glow, and the close button turns RediWM red on hover.
Title bars are 82% opaque, and text selections use a 30% blue tint. Light uses
75% window chrome opacity and teal selection accents.

Monolith, Redi-Mocha (Catppuccin Mocha palette, mauve accents,
`wallpaper-mocha.png`) and Gold are installed but hidden from the picker (`picker_hidden` in
`src/config/theme_pack.zig`). A config with `base = "monolith"`, `"redi-mocha"` or `"gold"`
loads as before, keeps its overrides, and still shows as selected; switching
away removes it from the list. `chamfer-blue` (`assets/themes/chamfer-blue.toml`)
is likewise not offered. Gold's clock is bold, not italic.

Only RediWM Dark and RediWM Light are compiled into the binaries. Every other
theme is a pack installed in `share/rediwm/themes/<id>/theme.toml` (for a
package, `/usr/share/rediwm/themes`), found like any other pack: the user's
`$XDG_DATA_HOME/rediwm/themes` first, then legacy `~/.config/rediwm/themes`,
`share/` next to the binary (so a nested session from `zig-out` finds them),
each `$XDG_DATA_DIRS`, and last the two embedded themes. A pack that names
one of RediWM's own wallpapers without carrying a copy (Redi Blue, Arctic
Blue) gets it from `share/rediwm/wallpapers`.

If the `base` a config names is missing or broken, RediWM uses RediWM Light
when `[compositor] dark_mode = false` is set and RediWM Dark otherwise, and
Appearance says which theme is missing. The config keeps its `base` until a
theme setting is changed (that saves the change on the fallback), so
reinstalling the pack brings the theme back.

`start_button_logo_color` optionally tints the bundled R logo (Light uses a dark
tint); custom start-button icons keep their own colors.

**Taskbar theme** (Appearance, under Theme) takes the same presets plus "Same as
theme" and recolors only the taskbar; every other surface stays on the main
theme. It is saved as a `[taskbar_theme]` section that reads only these keys:
`clock_bold`, `clock_italic`, `taskbar_bg`, `taskbar_surface`, `taskbar_hover`,
`taskbar_border`, `taskbar_outline`, `border_soft`, `surface_hover`,
`window_fg`, `window_dim`, `danger`, `window_close_hover`,
`start_button_hover`, `start_button_indicator`, `start_button_logo_color` and
the `battery_*` colors. Other keys are ignored, so a whole theme file's body can
be pasted under the header; keys it omits take the built-in defaults, not the
main theme's. An empty section is the built-in colors; no section means the
taskbar follows `[theme]`. Sizes, gaps and radii always come from `[theme]`.

**Bold clock text** and **Italic clock text** (Appearance → Taskbar) style both
time and date, save into the taskbar theme (or the main theme when the taskbar
follows it), and default to false.

## Checking a theme: the widget factory

`rediwm-widget-factory` shows every shared control in every state at once
(default, hover, pressed, focused, disabled, selected) with the current theme,
page by page: buttons, text fields, choice controls, sliders and steppers,
list rows and scroll areas, swatches and status badges. The first column takes
real input. The Relief page draws each relief-bearing control raised, inset and
flat, so a theme's `*_relief` keys and `relief_light_angle` can be judged side
by side. It follows live theme reloads. It is not listed in the launcher; run it
by name. Ctrl+Page Down/Up changes page.

## Making a theme: the theme editor

`rediwm-theme-editor` edits a pack's `[theme]` tokens and saves packs RediWM
reads. The scheme row picks a pack, saves it, saves it under a new name or
deletes it (your own packs only), and undoes or redoes changes. Built-in and
system packs open as a copy: Save asks for a name, and the new pack goes to
`$XDG_DATA_HOME/rediwm/themes/<id>/theme.toml` (with the original's wallpapers
and icons, `[taskbar_theme]`, `[layout]` and `[assets]`). Nothing is written
under `/usr/share`.

- **Material:** Flat or Neumorphic, the light direction (`relief_light_angle`;
  also a knob above the preview, lit as the theme would light it: turn it),
  depth, softness and shadow colors (**Derive from surface** suits them to the
  theme's surface), then the finishing touches and the window shadow. Flat only
  sets `relief_depth = 0`, so switching back restores every item's shape; the
  first switch to Neumorphic gives unshaped items a raised or inset shape.
- **Item:** one part of the desktop at a time (title bar, taskbar, controls,
  terminal colors…) with its main tokens; **More…** shows the rest of the
  group.
- **All tokens:** every token, searchable by key or label.
- **Colors:** type a hex value, or click a color's swatch for the picker:
  drag in the square and along the hue and opacity strips, type a hex value
  in its field (`#rgb` to `#rrggbbaa`), click "before" to go back, or one of
  the theme's own colors below. Escape or a click outside
  closes it.
- **TOML:** the pack as RediWM writes it. Edit it and Apply; an error names its
  line. Comments are not kept. Ctrl+C copies the selection, or the whole pack.

The right side shows the widget factory's page for what you edit, drawn with
the draft, in its fonts. Closing with unsaved changes asks first. **Preview session** starts a nested RediWM in a window of its own,
with the draft as its theme and the widget factory, Files and Settings open; it
follows each change and never touches your running desktop or your settings.
Shortcuts: Ctrl+S save, Ctrl+Z undo, Ctrl+Shift+Z redo, Ctrl+Page Down/Up tabs.

## GTK and Qt app colors

**Follow RediWM application colors** (Settings → Appearance) keeps compatible
applications in sync with the main theme. It is off by default and is saved as
`[compositor] follow_app_colors = true`. Following continues with Settings closed
and applies the current palette at login. Turning it off stops future exports
and leaves the last applied colors in place. The taskbar override is not used.

In **Brave and Chrome**, select **Use GTK** (or **Use Qt**) in the browser's Appearance settings;
in **Firefox**, enable **System theme — auto**; in **Falkon**, select its native
**Linux** theme. RediWM uses the standard toolkit settings, so it does not create
or edit browser profiles or require any of these browsers to be installed.
Browsers keep their own layout, and some colors may be derived from the palette.
An application with a custom theme can override the system colors.

**Dark mode** stays independent of following: apps keep the palette, and web
pages follow Dark mode. Chromium browsers (Brave, Chrome) in GTK or Qt mode take
only some colors from the toolkit and draw the rest (print preview, dropdown
lists, settings pages, menu shortcuts) from their own light or dark scheme, so
toolkit colors of the other darkness gave white-on-white text. They therefore
get colors matching Dark mode: the palette itself when its darkness agrees,
otherwise a muted version of it with the same tint and accent (light gray, L*
80 window and 88 toolbar, with dark text; or dark gray with light text).
Chromium's own pages stay its near-white or dark scheme. Its tab strip (its
frame) is kept 14 L* darker than its toolbar, which is also the active tab
(Chrome's own themes keep about 10), going no darker than black; beside a
near-black toolbar it is lighter instead. In GTK mode a switch shows at once:
each theme's `gtk.css` holds the light colors and `gtk-dark.css` the dark ones,
and Chromium asks GTK for the dark variant under a dark preference. In Qt mode
Brave reads Qt colors only when it starts, so restart it after changing Dark
mode or the theme.

GTK following installs two reusable themes, `RediWM-a` and `RediWM-b`, under
`$XDG_DATA_HOME/themes` (else `~/.local/share/themes`). Changes select the next
theme only after its files are ready. RediWM updates `gtk-theme-name` in GTK3/4
`settings.ini`, publishes `org.gnome.desktop.interface` / `gtk-theme` through
the Settings portal, and uses **gsettings** to notify native Wayland clients.
The previous GSettings value is kept in
`$XDG_CONFIG_HOME/rediwm/gtk-theme.gsettings-backup`. The themes' base stylesheet
is Adwaita light or dark to match the palette, whatever `dark_mode` says.
GTK3's user `gtk.css` outranks every theme, and other palette generators
(matugen/DMS, KDE's `colors.css`) define colors there. Following replaces
RediWM's old snapshot import with a marked block of aliases at the end of that
file (`@define-color window_bg_color @rediwm_window_bg_color;` …); they win
over earlier definitions and resolve against whichever `RediWM-*` theme is
loaded, so running apps still change live. Other user CSS is kept. GTK4's
`gtk.css` gets no aliases (libadwaita loads no named theme). Restart apps once
when migrating from a snapshot.
Without a working GSettings helper/session bus, RediWM exports a snapshot and
Settings reports that GTK apps need restarting after changes. X11 clients
without a settings manager and sandboxed apps without access to the generated
theme may also need additional setup; libadwaita or custom app styles may differ.

Qt following updates whichever of **qt5ct** and **qt6ct** are installed and
notifies their palette watchers. Missing Qt tools do not prevent GTK following.
New RediWM launches use the palette plugin; already-running Qt apps may need
one restart, and apps launched outside RediWM may need a new login. No polling
or background exporter remains active while the palette is unchanged.

**Apply GTK colors** and **Apply Qt colors** (Settings → Appearance, below the
theme selectors) export the main theme's app backgrounds, toolbar, sidebar, text
and shell accent; the taskbar override is not used. Exports are snapshots: apply
again after changing a theme, then restart the apps. These manual buttons are
shown only while automatic following is off.

**GTK:** written to `gtk-3.0/rediwm-colors.css` and `gtk-4.0/rediwm-colors.css`
under `$XDG_CONFIG_HOME` (else `~/.config`), with a marked import added at the
*end* of each `gtk.css` so it wins over other generators (matugen, DMS); the rest
of the file is kept, and an older block that sits first is moved. GTK3 gets
common widget overrides, GTK4 also the CSS variables recent libadwaita uses. No
theme package is patched and the dark-mode preference is never flipped.

**Qt:** needs **qt5ct** (Qt 5) or **qt6ct** (Qt 6). The toolkit configs select
native `colors/rediwm.conf` palettes and the **RediWM** style; other
preferences are kept. The RediWM style is Fusion except for title bars, which
Chromium's Qt mode (Brave, Chrome) samples as its whole frame while its toolbar
and active tab take the Button color. Fusion fills an active title bar with the
accent; the RediWM style uses the window color moved that 14 L* away from
Button, in both active and inactive bars. Inside a Chromium browser (which loads
`libqt5_shim.so` or `libqt6_shim.so`) the style replaces the palette with the
`[Chromium]` group RediWM writes into the scheme while following. It is built
per Qt major when that Qt's development files and `moc` are present
(`-Dqt-style`, default: when found), installed as
`lib/rediwm/qt<N>/styles/librediwm-style.so`, and found through
`QT_PLUGIN_PATH`; a Qt major without it gets Fusion. Launches get an empty
`QT_STYLE_OVERRIDE`, so an inherited override (e.g. kvantum) no longer applies.
RediWM launches get the platform theme at once; sign in
again for apps activated by D-Bus or launched elsewhere. The opt-in is recorded
in `rediwm/app-colors.conf`. KDE apps such as Dolphin read `kdeglobals`, so the
export also rewrites its `[Colors:*]` groups (Window, View, Button, Selection,
Tooltip, Complementary, Header), keeps other keys, and saves the first copy as
`kdeglobals.rediwm-backup`. That file is shared with any Plasma session.
Bundled Qt runtimes, sandboxed apps and apps with their own styles may need
their own configuration.

**Backups and undo:** the first existing config is backed up beside the original
as `<filename>.rediwm-backup`, and later applications keep that first backup. A
symlinked `gtk.css` or Qt config (e.g. from another theming tool) is replaced by
a regular file with its current contents plus the RediWM block; the target is not
modified. A symlinked config *folder* is refused and reported in Settings. To
undo following, turn it off, restore the backed-up GTK `settings.ini` files
(or remove their `gtk-theme-name` entry if there was no previous file), and
restore the saved GSettings theme value. The generated themes can then be removed.
To undo GTK snapshots or following's aliases, remove the marked blocks from both `gtk.css` files (or restore
the backups). To undo Qt, restore the qt5ct/qt6ct and `kdeglobals` backups (or
delete configs the export created if none exists), remove
`rediwm/app-colors.conf`, and sign in again.

## Token syntax

Colors accept `"#rrggbb"`, `"#rrggbbaa"` or `"rgba(r,g,b,a)"` (RGB 0–255, alpha
0–1). Numbers must be finite and nonnegative; sizes are logical pixels. Window
placement, animation timing, cursor theme and size, blur, inactive opacity and
frame radius have settings in the other config sections.

```toml
[theme]
shell_accent = "#86bfff"
toggle_track = "rgba(120,140,170,0.25)"
slider_track_height = 6
app_text_size = 14
pdf_search_match = "rgba(100,180,255,0.4)"
```

## Behavior

**Accent and focus.** Shell surfaces use `window_fg` and `window_dim`. Their
accent follows `start_menu_selected_marker` unless `shell_accent`,
`shell_on_accent` or `shell_border_focus` override it (and the control/field
focus rings). Text fields, carets and selections have optional overrides that
otherwise follow the accent of the surface showing them. Settings controls use
`settings_radius`.

**Files.** The New, Sort and Filter buttons share the secondary-button palette:
`surface` (background), `surface_hover` (hover) and `border_soft` (border), with
`window_fg` text and icons. Active Filter and view-mode buttons use
`shell_accent` (else `start_menu_selected_marker`), tinted by
`button_selected_alpha`. Dialog bodies and context menus use `app_toolbar` as
their background. Files follows edits while running.

**Reload.** The compositor reloads the theme when the config changes. Files and
Images follow saved colors and sizes; PDF and Editor load them at start.

**Radius.** The frame radius is the numeric `radius_lg`; the legacy
`[compositor].border_radius` applies only when the theme omits it. Appearance's
Radius presets write every numeric radius token: Default restores the built-in
radii, Square sets them to zero, Sharp caps them at 4 px, Round uses 1.3 times the defaults.
Maximized windows follow the selected window radius; true fullscreen remains square. Individual
radii stay editable and the presets leave `taskbar_radius` alone. Cursor styling
is `[input].cursor_theme` and `cursor_size`; animation belongs in `[animations]`.

**Round window controls.** `chrome_round_buttons = true` makes window controls
circular and title bar tabs pill-shaped (tab close, new-tab and overflow follow).
Default `false`; reloads live; sizes and hit targets are unchanged.

**Window shape.** `window_shape` replaces the rounded rectangle of
server-decorated windows with a polygon of up to 16 `"x y"` points separated by
commas. A coordinate is logical px from the left/top edge, a negative one (`-0`
included) px from the right/bottom edge, and `N%` a fraction of the window, so an
outline fits any size. For example
`window_shape = "0 14, 14 0, -160 0, -148 3, -14 3, -0 17, -0 -14, -14 -0, 14 -0, 0 -14"`
cuts the corners and steps the top edge down for its last 160 px. Ring, shadow,
glass and pointer picking follow the outline. An unparseable outline is refused
at load; one that crosses itself at a window's size (narrower than its notches)
falls back to the configured rounded rectangle, as do maximized windows. True fullscreen remains square.
`window_top_band` (color) and `window_top_band_height` (px, 0 = none) paint a
strip along the top of the titlebar, clipped by the shape. Titlebar icon, title,
controls and the tab strip's right end keep in from slanted or cut ends over the
rows they occupy. The outline's GL programs are built the first time a theme
asks for one, so themes without `window_shape` or `taskbar_shape` never pay for
them.

**Taskbar shape.** `taskbar_shape` does the same against the bar's own box (`-0`
is its right or bottom edge) and replaces `taskbar_radius`; for example
`"0 -0, 14 0, 300 0, 312 6, -14 6, -0 -0"` is a raised left section, a 6 px step
down and a slanted right tip. Items keep clear of slanted ends but not of a
notch in the middle; the notch is transparent, clicks in it reach what is below,
and glass follows the outline. The bar is painted once per layout change.

**Lock.** The lock background always paints opaque even if `lock_bg` has alpha;
`lock_wallpaper_opacity` sets its wallpaper overlay. Image pixels, PDF content,
application icons and fixed layout/hit-test geometry keep their own dimensions.

## Defaults

Every key below is optional. Entries marked `unset` follow another token.

### Colors

```text
# Windows and text
window_bg = "rgba(7.6,9,11,0.80)"  window_fg = "rgba(245,245,245,1)"
window_dim = "rgba(214,214,214,1)"  window_border = "rgba(255,255,255,0.09)"
window_border_hover = "rgba(255,255,255,0.13)"  window_divider = "rgba(255,255,255,0.045)"
window_close_hover = "rgba(237,27,46,1)"  window_close_fg = "rgba(255,255,255,1)"
text_secondary = "rgba(214,214,214,1)"
# Base palette and fields
bg = "rgba(9,11,24,1)"  fg = "rgba(245,245,245,1)"  dim = "rgba(214,214,214,1)"
faint = "rgba(160,160,160,1)"  accent = "rgba(94,234,212,1)"  accent_2 = "rgba(167,139,250,1)"
accent_3 = "rgba(244,114,182,1)"  surface = "rgba(255,255,255,0.05)"
surface_hover = "rgba(255,255,255,0.08)"  border = "rgba(255,255,255,0.09)"
border_soft = "rgba(255,255,255,0.06)"  border_hover = "rgba(255,255,255,0.22)"
border_focus = "rgba(94,234,212,0.4)"  border_glow_enabled = true
border_glow = "rgba(237,27,46,0.6)"  danger = "rgba(248,113,113,1)"  glass = "rgba(15,19,38,0.56)"
success = unset  # finished work (a done transfer's check); unset is green
glass_strong = "rgba(12,15,30,0.74)"  on_accent = "rgba(8,33,28,1)"  caret = unset
selection = unset  selection_fg = unset  field_bg = "rgba(21,26,31,1)"
field_border = "rgba(63,70,77,1)"  field_border_focus = unset  shadow = "rgba(0,0,0,0.35)"
shell_accent = unset  shell_on_accent = unset  shell_border_focus = unset
# Controls
scrollbar_thumb = "rgba(89,98,110,1)"  scrollbar_thumb_active = unset  scrollbar_glow = 1.0
toggle_track = "rgba(255,255,255,0.12)"  control_thumb = "rgba(255,255,255,1)"
slider_track = "rgba(255,255,255,0.08)"  pill_bg = "rgba(255,255,255,0.05)"
swatch_border = "rgba(255,255,255,0.1)"  swatch_border_selected = "rgba(255,255,255,0.6)"
settings_card_bg = "rgba(255,255,255,0.025)"  dialog_backdrop = "rgba(0,0,0,0.18)"
relief_dark = "rgba(0,0,0,0.35)"  relief_light = "rgba(255,255,255,0.1)"
# Taskbar, start menu, battery
taskbar_bg = "rgba(24,28,34,0.96)"  taskbar_surface = "rgba(255,255,255,0.025)"
taskbar_hover = "rgba(255,255,255,0.05)"  taskbar_border = "rgba(255,255,255,0.07)"
taskbar_outline = unset  start_menu_bg = "rgba(29,34,41,0.98)"
start_menu_border = "rgba(255,255,255,0.12)"  start_menu_search_bg = "rgba(21,26,31,1)"
start_menu_selected_bg = "rgba(255,255,255,0.045)"
start_menu_selected_border = "rgba(237,27,46,0.35)"
start_menu_selected_marker = "rgba(237,27,46,1)"  start_button_hover = "rgba(255,255,255,0.035)"
start_button_indicator = "rgba(255,255,255,0.5)"  battery_bg = "rgba(5,10,10,0.28)"
battery_full = "rgba(32,226,157,1)"  battery_low = "rgba(250,204,65,1)"
battery_critical = "rgba(245,75,85,1)"  battery_shimmer = "rgba(110,255,200,1)"
# Overlays and lock
## switcher colors are optional overrides; omit a key to inherit the shell palette.
switcher_bg = "rgba(9,10,14,1)"  switcher_border = "rgba(153,51,66,0.65)"
switcher_item_bg = "rgba(23,26,31,1)"  switcher_item_border = "rgba(255,255,255,0.13)"
switcher_fg = "rgba(240,242,247,1)"  switcher_dim = "rgba(153,158,168,1)"
switcher_icon_bg = "rgba(26,28,33,1)"  switcher_selected_border = "rgba(255,31,51,1)"
calendar_border = "rgba(255,255,255,0.16)"  osd_border = "rgba(255,255,255,0.12)"
# Omit screenshot_border (or use "inherit") to follow the shell accent. An explicit color overrides it.
screenshot_shade = "rgba(0,0,0,0.36)"  screenshot_border = "inherit"
screenshot_fg = "rgba(255,255,255,1)"  screenshot_label_bg = "rgba(10,13,15,0.95)"
screenshot_label_border = "rgba(255,255,255,0.2)"  polkit_backdrop = "rgba(0,0,0,0.55)"
power_menu_backdrop = "rgba(0,0,0,0.45)"  lock_bg = "rgba(4,5,7,1)"  lock_fg = "rgba(247,247,250,1)"
lock_dim = "rgba(168,173,186,1)"  lock_divider = "rgba(76,82,92,0.6)"
lock_session_fg = "rgba(219,222,230,1)"
# Desktop and apps
desktop_fg = "rgba(238,241,251,1)"  desktop_text_shadow = "rgba(0,0,0,0.22)"
desktop_hover = "rgba(255,255,255,0.06)"  desktop_selected = "rgba(237,27,46,0.12)"
desktop_selection = "rgba(237,27,46,0.15)"  desktop_selection_border = "rgba(237,27,46,1)"
desktop_drop_border = "rgba(237,27,46,0.8)"  desktop_dialog_bg = "rgba(9,11,24,0.98)"
desktop_icon_start = "rgba(64,166,168,1)"
desktop_icon_end = "rgba(89,79,158,1)"  file_broken = "rgba(239,68,68,1)"
file_folder_back = "rgba(163,171,181,1)"  file_folder_front = "rgba(184,191,201,1)"
file_document = "rgba(148,163,184,1)"  file_document_lines = "rgba(203,213,225,1)"
file_spinner = "rgba(166,173,184,1)"  image_checker_dark = "rgba(33,36,38,1)"
image_checker_light = "rgba(43,46,48,1)"  image_crop_shade = "rgba(0,0,0,0.58)"
image_crop_border = "rgba(255,255,255,1)"  image_crop_grid = "rgba(255,255,255,0.4)"
image_dialog_backdrop = "rgba(0,0,0,0.65)"  pdf_page_shadow = "rgba(0,0,0,0.35)"
pdf_page_border = "rgba(0,0,0,0.15)"  pdf_loading = "rgba(153,153,153,1)"
pdf_search_match = "rgba(255,230,0,0.4)"  pdf_search_match_active = "rgba(255,153,0,0.65)"
pdf_thumbnail_bg = "rgba(242,245,250,1)"  pdf_thumbnail_shadow = "rgba(0,0,0,0.3)"
pdf_search_shadow = "rgba(0,0,0,0.4)"  pdf_dialog_backdrop = "rgba(0,0,0,0.6)"
status_connected = "rgba(51,219.3,114.75,1)"  display_tile_border = "rgba(255,255,255,0.16)"
app_bg = "rgba(24,28,34,1)"  app_toolbar = "rgba(29,34,41,1)"  app_sidebar = "rgba(27,33,40,1)"
app_bar = "rgba(35,42,51,1)"  app_item = "rgba(34,40,46,1)"  app_item_hover = "rgba(37,43,50,1)"
app_item_border = "rgba(45,51,58,1)"  app_item_selected = "rgba(78,37,46,1)"
app_nav_selected = "rgba(91,36,46,1)"  app_divider = "rgba(55,63,72,1)"
app_icon = "rgba(214,214,214,1)"
```

Notes: `accent_2`, `accent_3`, `glass_strong` and `border_focus` are
compatibility keys kept by the reader and saver; painters use the specific
tokens. `scrollbar_thumb_active` overrides the hover/drag color (unset: the
surface accent). `border_glow` alpha 0 turns the highlight off. `scrollbar_glow`
is the strength of the thumb's light (`0` = flat thumb, no highlight stripe).
`relief_dark` and `relief_light` are the neumorphic shadows cast away from and
toward the light.

### Sizes and styling

Numeric tokens accept 0–4096 unless constrained below; `*_alpha`, `*_opacity`
and `dialog_glyph_lift` accept 0–1. `""` for a shape means the rounded
rectangle; `0` for `start_menu_width` and `start_menu_max_height` means
automatic.

```text
# Base
font_size = 13.0  radius = 5.0  radius_md = 7.0  radius_lg = 10.0  title_size = 13.5
chrome_height = 46.0  chrome_control_gap = 4.0  window_shape = ""  window_top_band = "rgba(0,0,0,0)"
window_top_band_height = 0.0  window_close_hover_alpha = 0.85  shadow_size = 24.0
shadow_offset_y = 8.0  shadow_follows_light = false  relief_depth = 0.0  relief_softness = 0.0  relief_light_angle = 135.0
border_glow_length = 72.0  border_glow_reach = 56.0  border_glow_depth = 3.0
# Taskbar, clock, start menu
taskbar_shape = ""  taskbar_title_size = 12.5  taskbar_size = 44.0  taskbar_edge_gap = 0.0
taskbar_length = 100.0  taskbar_radius = 0.0  taskbar_outline_width = 1.0  clock_bold = false
clock_italic = false  chip_gap = 4.0  chip_width = 220.0  start_button_gap = 4.0
start_button_icon_size = 42.0  start_menu_width = 0  start_menu_max_height = 0
start_menu_radius = 14.0  start_menu_left_pad = 2.0  start_menu_bottom_pad = 6.0
start_menu_icon_left_pad = 2.0  start_menu_icon_bottom_pad = 6.0  start_button_radius = 6
# Controls
button_font_size = 12.5  button_disabled_alpha = 0.5  button_hover_brightness = 1.08
button_selected_alpha = 0.6  button_selected_hover_alpha = 0.7  caret_width = 1.5
scrollbar_width = 8.0  scrollbar_radius = 3  scrollbar_rest_width = 0.75
scrollbar_active_width = 1.125  selection_alpha = 0.35  field_radius = 8.0  settings_radius = 8
settings_sidebar_radius = 10  settings_card_radius = 9  settings_title_size = 17
settings_description_size = 12  checkbox_radius = 4  toggle_radius = 5  toggle_thumb_radius = 4
slider_track_height = 5.5  slider_settings_track_height = 11  slider_thumb_size = 12
slider_settings_thumb_height = 20  slider_thumb_radius = 4  slider_track_grow = 0.25
slider_track_tint_alpha = 0.45  slider_fill_alpha = 0.6  pill_active_alpha = 0.16
pill_border_active_alpha = 0.55  segmented_selected_alpha = 0.15  swatch_radius = 6
swatch_glow_alpha = 0.8  dialog_badge_radius = 16  dialog_badge_alpha = 0.18
dialog_glyph_lift = 0.3  dialog_title_size = 26  dialog_subtitle_size = 15  dialog_inset_radius = 12
# Overlays and apps
switcher_radius = 24  switcher_item_radius = 12  switcher_icon_radius = 10
switcher_selection_radius = 15  switcher_title_size = 15  switcher_app_size = 12
calendar_radius = 9  calendar_opacity = 0.98  osd_radius = 10  osd_opacity = 0.97
lock_wallpaper_opacity = 0.24  image_checker_size = 12  mini_map_bg_opacity = 0.91
mini_map_grid_alpha = 0.065  mini_map_border_alpha = 0.12  mini_map_window_alpha = 0.55
mini_map_marker_alpha = 0.12  mini_map_marker_border_alpha = 0.85  mini_map_radius = 4
app_text_size = 13  app_heading_size = 12  app_status_size = 11.5  desktop_text_size = 11.5
```

Further ranges: `chrome_height` 28–84, `chrome_control_gap` 0–24, `chip_width`
64–400, `taskbar_length` 20–100 (percent), `taskbar_outline_width` 0–8,
`scrollbar_width` 4–24, `scrollbar_rest_width` and `scrollbar_active_width`
0.25–1.125 times the configured width, `image_checker_size` 1–128.

`relief_depth` (0 = off) is how many px buttons and fields cast a dark and a
light shadow from their edge; `relief_softness` (0 = 1.5 × depth) is the fade
length; `relief_light_angle` is degrees counter-clockwise from the right (135 =
upper left). The light reaches every control, not only relief: button edge
lines (`button_edge_shading`), shaded switches and sliders (`toggle_shaded`,
`slider_shaded`) were drawn for a light straight above with relief lit from
135°, and they turn with the angle by the same amount (`ui/light.zig`), so 135
looks as it always has. `shadow_follows_light = true` turns the window shadow
too (`shadow_offset_y` becomes its length); off by default, the shadow falls
straight down whatever the angle. Layouts cap some dimensions to fit; the scrollbar reserves room for
its maximum width, and `slider_*` keys control slider geometry while sharing the
scrollbar feedback.

**Taskbar geometry.** `taskbar_height` aliases `taskbar_size`. A side taskbar uses
`taskbar_width` (220 logical px by default), or `taskbar_icon_width` (44 logical
px) in icons-only mode. Both accept 36–400 px. The length percentage runs
along the chosen screen edge. The bar is flush,
full-width and square by default. `taskbar_edge_gap` (0–64 px; Appearance's
**Taskbar gap from edge**) floats it off its screen edge, `taskbar_length`
shortens it (centered; never narrower than its items need, 420 px) and
`taskbar_radius` rounds it (a pill at half the bar's height). Windows and panels
treat the bar and its gap as reserved space. `taskbar_outline_width` and
`taskbar_outline` (unset: `border_soft`) style the bar's outline: a flush bar
draws it only on the side facing the windows, a floating or rounded one all
round. `taskbar_border` stays the color of the window buttons' and battery's
outlines.

### Component relief

When `relief_depth` > 0, controls can opt into `"flat"` (default), `"raised"` or
`"inset"` relief through these keys, all defaulting to `"flat"`:

```text
button_relief  button_pressed_relief  field_relief  dialog_inset_relief
dialog_frame_relief  settings_card_relief  taskbar_chip_relief
taskbar_chip_active_relief  select_relief  select_popup_relief  checkbox_relief
toggle_track_relief  toggle_thumb_relief  slider_track_relief  slider_thumb_relief
segmented_relief  segmented_selected_relief  stepper_relief  swatch_relief
pill_relief  row_hover_relief  row_selected_relief  scrollbar_track_relief
```

- Raised shadows reach `relief_depth + relief_softness` past a box and are cut
  at clipped containers, so use `inset` for segments, rows, pills and
  `settings_card_relief` (the page scrolls in a clipped container). `dialog_frame_relief`
  raised shadows lie outside the card.
- The standard slider fill overlays the start of the track, so an inset
  `slider_track_relief` can have its left groove shadow covered. The shaded
  slider and toggle paths keep their procedural lighting and add relief on top,
  dropping only what it would double (the toggle's track rim under a non-flat
  track relief, the knob's cast shadow under a non-flat thumb relief). Shadows
  skip the knob and stay inside the track or slider box.
- Taskbar window chips are themed buttons. `taskbar_chip_relief` is their
  `button_relief` and `taskbar_chip_active_relief` (focused chip, and a chip
  while it is clicked) their `button_pressed_relief`: `raised` casts real
  shadows past the chip, `inset` is a groove. Main theme only;
  `[taskbar_theme]` does not carry them. Chips also take the button's selected
  tint (`accent` at `button_selected_alpha`) when focused, and its pointer glow
  (`button_hover_glow_enabled`, `border_glow*`). Their colors stay the
  taskbar's: `taskbar_surface`, `taskbar_hover` and `taskbar_border` play the
  button's `surface`, `surface_hover` and `border_soft`.
- `scrollbar_track_relief`: `flat` draws no track, `inset` cuts a groove for the
  thumb. Pair with `scrollbar_glow = 0` for a flat thumb.
- A theme leaving everything `flat` renders as before.

## Strings

| Key | Default | Meaning |
| --- | --- | --- |
| `font` | `"Manrope"` | Preferred proportional font family |
| `font_rendering` | `"balanced"` | RediSettings → Appearance → Fonts & cursor. `crisp` uses full hinting and whole-pixel placement. `smooth` uses light hinting and fractional placement. `balanced` keeps whole pixels through 13 physical px (where each letter advances by whole pixels, word spaces round up, ligatures are off and glyphs shift up to a quarter pixel for even strokes), uses light hinting and fractional placement between 13 and 18 px, then full hinting with fractional placement from 18 px. |
| `mono_font` | `"JetBrains Mono"` | Preferred monospace font family |
| `start_button_icon` | `""` | Bundled Redi logo; otherwise an absolute image path |

**Settings → Appearance → Start menu:** **Choose file…** picks a PNG or SVG for
the Start button logo and applies it at once; **Reset to default** restores the
bundled R. Both are saved with the theme, and a preview shows the logo as the
taskbar draws it (the R if the file cannot be loaded). **Menu width** (400–900)
and **Menu height** (360–900) set `start_menu_width` and `start_menu_max_height`,
capped to the output. At `0` the menu is sized to the screen: 560 x 600 on
about 1700 x 1070 logical px or more, otherwise 33% wide and 56% high, never
below 400 x 360. **Size to screen** returns to that.

The legacy `desktop_notice_bg` key is accepted for compatibility but has no visual effect. Desktop feedback uses the notification daemon.
