# Using RediWM

## Keys

| Keys | Action |
| --- | --- |
| Super+Space | centered app launcher |
| Super+V | clipboard history (when enabled) |
| Ctrl+. | emoji picker |
| Super+Shift+Space | next keyboard layout or input method |
| Super+T / E / B | terminal / Files / browser |
| Super+Q, Super+F, Super+M | close, fullscreen, maximize |
| Super+D | show the desktop, or bring the windows back |
| Super+Shift+arrows | tile halves and quarters |
| Super+click, Super+G, Menu | window grid (Super+click: with Border controls, or `window_grid = true`) |
| Super+Shift+W | switch between your last stacking and tiled modes |
| Super+arrows | slide to the neighboring desktop |
| Super+Ctrl+arrows | focus the window in that direction |
| Alt+Tab | window switcher |
| Super+1..5, Super+=/-/0 | window zoom |
| Super+Shift+=/-/0 | desktop zoom |
| Super+A | canvas window overview |
| Super+L | lock |
| Ctrl+Shift+S | open the screenshot and video capture picker |
| Print | take a full-screen screenshot |
| Ctrl+Shift+R | choose a region or monitor to record, or stop recording |
| Super+Z | undo the last window move or resize |
| Super+Shift+E | quit |
| Super+Escape | take shortcuts back from a VM or remote desktop |

Everything lives under `[keybinds]` in the config. Set a binding to `"noop"`
to turn it off.

Choose **Classic** in Settings → Desktop for a fixed desktop with overlapping
windows. Classic and Canvas share window positions. Classic brings windows
that are out of reach onto a display and uses a fixed 100% scale.
Super+Shift+W (`toggle_desktop_mode`) saves the choice as `desktop_mode`.
Returning from a tiled mode restores the stacking layout. Returning to Tiling
or Scrolling restores the tiled layout.
Existing configs with their own `[keybinds]` get it unless the key is taken.
The taskbar's **Desktop mode** item (off by default; turn it on in Settings →
Appearance) shows the current mode. Left-click it to switch modes, or
right-click it to choose **Classic**, **Canvas**, **Tiling** or **Scrolling** from a menu. A checkmark
shows which mode is active.

### Emoji picker

Press **Ctrl+.** to open the themed emoji picker in any focused application.
Search by English emoji name or browse by category. Use **Tab** or the
arrow keys to select an emoji, **Enter** or left-click to insert it, and
**Esc** or **Ctrl+.** to close the picker. The left and right arrows move the
search caret until you navigate to the grid with Tab or the up/down arrows.
Right-click an emoji to select it without inserting it, then choose
**Add favorite** to keep it in Favorites. Use **Skin tones** to include
tone variants. Recent and favorite emoji remain in session memory.

The picker inserts into a focused RediWM shell text field directly.
For other applications it places the chosen emoji on the clipboard and
sends the application's usual paste shortcut (Ctrl+Shift+V for RediTerm).
Choose Copy to use an application's own paste command if needed. No paste
is sent if keyboard focus changed after the picker opened. The picker is
not available on the lock screen or in an authentication dialog. It respects
shortcut inhibitors. The shortcut can be changed in Settings → Keyboard
Shortcuts (Emoji Picker).

For full-color emoji, install a color emoji font such as
Noto Color Emoji (`noto-fonts-emoji` on Arch Linux).

### Clipboard history

Clipboard history is **off by default**. Enable it in **Settings → Desktop**
or set `clipboard_history = true` under `[compositor]`. RediWM will read
new copies automatically. It skips recognized sensitivity hints, but can
retain unmarked secrets and consume one-time offers before you paste.
Turning history off clears all entries, including pins.

Press **Super+V** to open the clipboard. Type to filter, move with the arrow
keys and press **Enter** or click a row to paste. **Ctrl+C** puts the item on
the clipboard without pasting. **Esc** or **Super+V** closes the panel.

Paste sends **Ctrl+V** to the focused application or **Ctrl+Shift+V** to
RediTerm. If an application expects another shortcut, use **Ctrl+C**, close
the panel and paste with the application’s own shortcut.

**P** pins or unpins the selected row. Use **Ctrl+P** while typing in the
search field, or **Ctrl+F** to start a search with the letter P. **Delete**
removes a history entry and leaves the current clipboard unchanged. Click
the Pinned or Recent heading to collapse that section.

History keeps up to 50 items and 32 MiB of content in memory. Pins survive
new copies, and all entries expire when RediWM exits. Text and file lists
can be up to 1 MiB each and PNG images up to 16 MiB. Search checks the
first 8 KiB of each entry. Restoring a cut file list copies the files. The primary selection used for middle-click stays
separate.

To change the shortcut, look
for **Clipboard History** in **Settings → Keyboard Shortcuts** or bind
`toggle_clipboard` in the config.

### Hybrid zones

In **Settings → Desktop → Hybrid zones**, choose **Top / bottom** or **Left / right**.
The split belongs to the selected workspace. Enabling it from Classic or Canvas
enters the tiled desktop so that the arrangement can travel with its workspace.
Zone A starts as a scrolling strip at 70% zoom. Zone B starts with split tiles
at 100% and holds the windows already on the workspace.

Click a zone header to send new windows there. Select **Classic**, **Canvas**,
**Tiling**, **Scrolling**, or **Master–stack** in the header. A narrow header
has a button that cycles through the modes. On the smallest headers, click the
zone letter to cycle. Master–stack places one window on
the left and arranges the others vertically on the right. Classic allows
overlapping windows, and Canvas also lets you pan with the usual canvas controls.

Click the cog to the left of a zone’s zoom controls to open its wallpaper settings.
Choose a PNG, JPEG or WebP image for that zone. Zone B shows the desktop
wallpaper by default. **Use desktop wallpaper** clears either zone’s override.
Wallpaper choices are saved with the workspace.

Use the **−** and **+** buttons to zoom either zone from 50% to 150%.
The header stays at desktop scale. Drag the divider to resize both zones, or
drag a window by its titlebar across the divider to move it. Maximize fills the
window’s zone. Fullscreen occupies the monitor. Pick **Single** in Settings
to put the windows back together. Workspace saves include the split, zooms,
canvas positions and window assignments.

### Scrolling

Switching to Scrolling arranges open windows along the strip, including
windows that were snapped, maximized, fullscreen or manually floated.
Workspace layout overrides and floating app and window rules still apply.
Returning from Canvas also restores the strip's floating choices.
New windows open in a column to the right of the focused column.
Each display shows its own workspace. Moving focus along one strip
scrolls that display, and its windows and menus stop at the display edge.
Floating windows stay in place.
Settings → Desktop lets you change the initial column width, centering, and
the layout of individual workspaces.

### Floating windows

Super+Ctrl+V floats the focused window or puts it back in the layout. The same
choice is in the window menu: click the app icon at the left of a titlebar,
or right-click the window's taskbar button (the way in for apps that draw
their own titlebar). The menu can also save a choice for the whole app:
**Always float this app** (Super+Shift+V) or **Always tile this app**, and
**Forget choice for this app** removes it. A short notice confirms each one.
Window rules still beat a saved choice; see
[Floating windows](Configuration.md#floating-windows).

On a portrait or rotated display the strip runs up and down instead: each
column becomes a full-width row, and Up/Down take the role of Left/Right in
the shortcuts below. Settings → Displays → **Scrolling direction** chooses
Automatic (the display's longer side), Horizontal or Vertical for each display.

If a display disconnects, its workspaces are available on a remaining display.
Reconnecting it returns its strip and restores each display's workspace selection.

| Shortcut | Action in a scrolling workspace |
| --- | --- |
| Super+Left / Right | Focus the previous or next column; a maximized or fullscreen window keeps its place in that order |
| Super+Up / Down | Focus another window in the column |
| Super+Shift+arrows | Reorder columns or windows within a column |
| Super+Ctrl+arrows | Adjust column width or window height in 32 px steps |
| Super+W | Cycle the focused column through the width presets |
| Super+[ / ] | Join the adjacent column or leave a shared column on that side |
| Super+Ctrl+V | Float the focused window or return it to the strip |

With a touchpad or mouse:

- A **three-finger swipe** along the strip scrolls it with your fingers,
  wherever the pointer is. Past either end it gives a little and springs
  back. When you lift your fingers it settles on the nearest column edge,
  carrying on if you flicked, and focus moves to a column it shows.
- **Two fingers** scroll the strip over empty space (the gaps between
  columns); over a window they scroll the window, as everywhere else.
- **Super+Shift+wheel** or **Super+horizontal wheel** steps focus through
  the columns. Super+wheel still changes workspace.
- **Super+right-drag** resizes: near a column's side it sets the column's
  width, near its top or bottom the window's height within the column.
  Escape puts it back, and Super+Z undoes it.
- **Super+drag** moves a window. Near a column's side it gets a column of its
  own there; over the middle it joins that column above or below the window
  under the pointer. Hold it near the end of the display to scroll the strip.

While a strip moves, a thin bar along the display's edge shows which stretch
of it is on screen (it follows the mini-map setting). **Super+A** zooms the
display out over its whole strip: click a window, or pick one with the arrow
keys and Enter, and the strip goes there; Escape leaves it as it was. Columns
opening or closing push their neighbors aside smoothly.

## Mouse

- **Alt+drag** moves a window, **Alt+right-drag** resizes.
- **Super+Alt+mouse** or a middle-button drag pans the desktop.
- **Super+Alt+scroll** zooms the desktop, **Alt+scroll** over a window zooms
  just that window. Scrolling on a titlebar does the same.
- Drag a window to a screen edge to tile or maximize it (`snap_to_edges`).

## The canvas

Swipe with three fingers on the touchpad to pan in any direction, including
over windows. **Three-finger Canvas pan** is on by default in Settings → Input.
It uses **Pan speed** and also works in Canvas zones. A fullscreen window
pauses three-finger panning and mouse edge scrolling on its display.

Set **Minimum canvas zoom** in Settings → Desktop. At 60%, a 1920×1080 display
fits a 3200×1800 canvas. Zoom to 100% to work at normal size. Rest the pointer
on an outer screen edge to pan in that direction. Accent-colored chevrons follow
the pointer as you pan. At the limit, a striped band in the theme accent fades
out over 700 ms. With reduced motion, the band stays still until you leave
the edge. Holding the left mouse button lets you drag or select there. In the Canvas section of Desktop
settings, **Edge scroll speed** offers Slow, Normal (default), and Fast.
Desktop zoom scales
all windows together around the pointer, up to 100%, and doesn't change their
world positions. Desktop icons and the taskbar stay fixed on screen by default.
The mini map shows where you are and hides itself after a moment.

Zooming the canvas frames the active display with four accent-colored corner
marks. A ruler above the bottom edge shows the live zoom percentage and marks
each configured zoom step. Both fade after the zoom settles.

Press **Super+A** to spread the canvas windows into separate live previews on
the monitor under the pointer. Four windows form a 2×2 grid; five form two
centered above three. Previews preserve aspect ratios and fill the screen with
only narrow gaps between them. Offscreen and minimized windows are included; hidden tabs
are excluded.

Hovering a preview enlarges it by about 10% and lifts it above its neighbors;
scrolling up over it zooms it further around the pointer, and scrolling down
returns it to the hover size.

Click a preview, or select one with the arrow keys and press Enter, to visit it.
Selecting a minimized window restores it. Escape, Super+A again, or clicking
empty space returns to the previous view and leaves minimized windows minimized.
The spread changes only presentation: window positions, sizes and saved depths
stay intact. This overview applies to canvas mode.

With `focus_zoom` enabled, accepting a window applies its normal focus boost or
camera depth. Canceling still restores the original view.

The action is `toggle_overview`. Its default Super+A binding is added to existing
canvas configs unless that key is already assigned. Set `"super+a" = "noop"`
under `[keybinds]` to disable it, or change it in Settings → Keyboard Shortcuts.

## Window switcher

Alt+Tab cycles windows; Alt+Shift+Tab cycles backward. Release Alt to focus
the selected window, or press Escape to cancel.

Choose **Settings → Appearance → Motion & feedback → Window switcher → Circular**,
or set this in your configuration:

```toml
[compositor]
switcher_style = "circular"
```

Windows from the same app share a stack around the circle, with a badge in the
center showing how many; stepping onto that app's stack fans it open. The
selected window's title appears in the center. Previews fan around the hub
with their top edge at the outer rim; tall windows are cropped at the bottom.
Up to three cards per app and eight apps per page are visible. Tab and
Shift+Tab move between apps, so a quick Alt+Tab always returns to the previous
app; while the switcher is open, the key above Tab (Shift for backward) or
Up/Down steps through the selected app's windows, most recently used first.
With only one app open, Tab steps through its windows. Small outputs and renderers without polygon support
use the horizontal strip. Set `switcher_style = "linear"` to use the default
horizontal strip.

### Cover flow

Choose **Cover flow** in the same setting, or `switcher_style = "cover_flow"`.
Windows stand as live cards in a row on a glossy floor: the selected one faces
you, and its neighbors turn their inner sides away, three to a side, each with
a fading reflection. Card edges are antialiased at every angle. Tab and
Shift+Tab, or ← and → while Alt is held, move along the row; click a card to
pick it.

On a scrolling desktop the row is the taskbar's: the same windows in the order
of its chips, including chips you have dragged, and it starts on the focused
window, so Tab moves to the chip on its right. Elsewhere the row is most
recently used first, like the strip. Outputs smaller than 480×360 use the strip.

## Window switching zoom

Settings > Appearance, or `[compositor] focus_zoom`. Controls what Alt+Tab,
directional focus and taskbar clicks do to the camera.

| Mode | What happens |
| --- | --- |
| `boost` (default) | the selected floating window goes to 100% on-screen size, then goes back when you switch away. Saved zoom and position are untouched |
| `keep` | just pans |
| `camera` | zooms toward the window’s native size within the canvas zoom limits |

Reveals ease over 320 ms. Animation speed and reduced motion apply. You can
override the pan with `[animations.camera_reveal]`.

## Title bar tabs

RediWM's own apps, such as Files, the Editor and the Terminal, show their
tabs in the title bar. The app owns the tabs; RediWM only draws them. Windows
of other apps are never grouped into tabs.

- The **+** button asks the app for a new tab. Each tab has its own close
  button, and a middle click on a tab also closes it.
- Arrow buttons or scrolling over the strip switch tabs. Alt+scroll still
  zooms the window.
- Drag a tab to reorder it, out of the window to open it in a window of its
  own, or onto another window of the same app to move it there.

### Tab groups

Windows of different RediWM apps can share one frame, for example Files,
Editor and Terminal tabs side by side. The group counts as one window in the
taskbar, the switcher, the dock and the Start menu.

- Drag a tab onto another app's tab strip to add it to that window. Drag a
  window by its titlebar (or Super+drag) onto a strip to add all its tabs.
- Drag a window's only tab out onto no strip to take it out of the group.
- Clicks, the wheel and Ctrl+Tab past the last tab of one app move on to the
  next app in the group.
- Closing the group closes each app in turn. If an app asks about unsaved
  work, answering its prompt stops there and the rest stay open.
- Groups are not kept across restarts. From IPC, use `tab_group_join` and
  `tab_group_leave` ([IPC commands](IPC-Commands.md)).

## Border controls and the window grid

Set **Settings → Appearance → Window Chrome → Window controls** to **Border**,
or `window_controls = "border"` in `[compositor]`, and the titlebar buttons
give way to a thin control band round each window:

| Part of the band | Click |
| --- | --- |
| Top edge | maximize, or restore |
| Left or right edge | tile to that half |
| Corner | tile to that quarter |
| Bottom edge | minimize |

Drag the band to move a floating window. A tiled window’s border handles clicks, not window moves. RediWM-decorated windows keep a Close button; supported GTK apps draw their own Close button.
Un-maximizing a window returns it to its tile. In scrolling mode, half and
quarter snaps move a floating window into the strip; a window you set to
float keeps its quarter snaps, and a second click on the same corner restores
its frame. A segment that would not change anything shows a faint tint
instead of the accent. In Scrolling mode, hover an inactive window’s rim to use its controls without taking keyboard focus. Facing rims can swap neighboring windows or columns; corner controls can also stack windows. Drag the divider between scrolling tiles to resize both together. Press Escape during the drag to restore the previous sizes.

**The window grid** opens with Super+click on a window (on by default with
Border controls; set `window_grid = true` to use it with buttons too), or with
Super+G or the Menu key at the pointer. Its nine cells tile, maximize,
minimize and close. The center cell, **More**, opens a second grid: Always on
Top, Fullscreen, Close, previous and next workspace, Float or Tile, Always
float this app, and Undo. Hovering a cell outlines where the window will land.
Click a cell, press its keypad digit (7 is top left, 1 is bottom left), or move the pointer out of the
grid through a cell (`window_grid_flick`). Right-click, Escape or returning to the center
cancels.

## Settings

Start menu cog. It's a normal window covering display modes, scale, night
light, input, audio, appearance, shortcuts and the desktop canvas. Changes are
written to the config and your comments stay intact.

### App Secrets

On Clint, open Settings → Keys & Certificates → App Secrets. **Change vault
password** is available when RediWM's own initialized Secret Service vault is
running. It opens the protected password prompt, not an editor in Settings.
Enter the current vault password, the new password and its confirmation. You
can also use Ctrl+Alt+Shift+P. If the new vault password matches the login
password, the optional login unlock can open it at the next password login.

### Event sound themes

Open Settings → Audio → Event sounds, then select Enterprise LCARS, Glass
Marbles, Machined Steel ASMR, or Walnut & Felt. All four are bundled with RediWM
and include all current event sounds. The supplied themes declare a CC0 license;
each pack includes its license and provenance. You can keep using a system theme
such as freedesktop, or choose a different installed theme. Extra cues in the
bundled themes do not play automatically unless RediWM supports the event.

## Locking

- The lock screen covers every output. Escape clears the field and never
  unlocks.
- Volume and brightness work behind the lock: the hardware keys, or the
  sliders at the bottom of the screen (click the speaker to mute). A slider
  appears only if there's a sound output or a backlight to control. The login
  screen has no sliders.
- It engages before the system sleeps and waits until it's on screen first
  (`lock_on_suspend`, on by default). `loginctl lock-session` works too.
- RediWM doesn't lock on idle by itself. Run swayidle from `[[autostart]]`:
  `swayidle -w timeout 300 'swaylock -f'`.
- Lock-screen UI can't be driven by virtual input.

## Touchscreens

In Settings → Input, select a connected touchscreen and its display. Automatic
mapping uses the backend association, then the built-in panel when applicable,
otherwise the desktop layout. An explicit assignment persists across restarts.
If its display is unavailable, touch delivery pauses until it returns.

To inspect or change an assignment from the command line:

```sh
rediwm-msg touchscreens
rediwm-msg touch-mapping <touchscreen-id> DP-1
rediwm-msg touch-mapping <touchscreen-id> auto
```

Replace the placeholder with the stable id reported by `touchscreens` and use
an available display name from `rediwm-msg outputs`. Devices without an
unambiguous stable identity cannot store assignments. The equivalent TOML
record is:

```toml
[[input_device]]
id = "<touchscreen-id>"
output = "DP-1"
```

Omit `output` to restore automatic mapping. The Settings and IPC commands save
changes to the configuration automatically.

## Games, VMs, X11

- Games get pointer lock and relative motion.
- Xwayland's Automatic scale follows the primary display's exact scale at X server startup. For example, a 125% desktop on a 1920×1200 display has a 1536×960 logical area; X11 games can still render 1920×1200 physical pixels.
- On Clint, a fullscreen game with an exact-size, opaque, compatible DMA-BUF may go directly to the display without composition. Popups, overlays, capture, incompatible layouts or transformations can require composition. Matching the factor helps eligibility but does not guarantee scanout.
- Xwayland uses one global rendering factor. On mixed-DPI displays, Automatic follows the effective primary; moving a window does not rescale the X server. Changes to the desired factor require logging out and back in when Xwayland is already active.
- Advanced overrides in `[compositor]`: `xwayland_scale = 1.25` fixes the factor regardless of display scale; `xwayland_scale = 1.0` restores unscaled X11; `xwayland_scale = 0` with `xwayland_native_scaling = true` keeps the legacy integer oversampling policy (ceil of the highest active scale). The default `xwayland_native_scaling = false` matches the primary. Settings → Displays offers explicit factors in 0.05× steps.
- Known limits from wlroots 0.20: X11 to Wayland drag and drop doesn't start,
  and X11 pointer input on a second output doesn't arrive.
