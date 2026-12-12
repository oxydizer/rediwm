# Plan: taskbar popup proximity glow

Status: A0–A6 complete and PR-prepared on `feat/taskbar-popup-hover-glow`.
Implementation qualified at `6c3c24c9` (merge of master `26a4c0c4` into
`b0e23c59`); the commits after it are documentation and this record.
Debug `zig build` and `zig build test --summary all` pass (112/112 steps;
the intermittent `files.git_ops`/`files.app_git` flake under load is
documented on the board and passes on re-run and in ReleaseSafe).
ReleaseSafe `zig build` and `zig build test -Doptimize=ReleaseSafe
--summary all` pass (112/112 steps, 531/532 tests, 1 skipped). Popup
integration suites with `REDIWM_TEST_RENDERER=gles2` at the candidate:
battery, transfers, tray (1× and 1.5×), power menu, start menu PASS, and
the calendar popup's own assertions pass; `wifi_popup`, `volume_popup`,
`notifications` and the calendar suite's control-center locale section
fail with identical assertions on clean master at both `a6dee57d` and
`26a4c0c4` (same suites run there to verify) — pre-existing failures
outside this work, not regressions. Visual evidence:
`Mel34/rediwm` branch `popup-glow-evidence` (`~/Projects/glow-evidence`
locally), pairs pixel-diff verified to differ only at the parked
control's edge band and the clock's time digits. Board registration:
PETAR-02 (Mel34/rediwm-coordination).

## Goal

Every eligible control of every taskbar popup implements the same shared
interactive-surface glow contract that the volume popup, start menu, power
menu and notification toasts already follow: a theme-driven edge light
(`border_glow` colour, `border_glow_reach`, `border_glow_length`,
`border_glow_depth`, gated by `button_hover_glow_enabled`) that follows the
pointer continuously, lights multiple nearby controls at once, clears when the
pointer leaves, and never repaints when it cannot change a pixel.

No new glow implementation and no new configuration setting: the popups below
reuse `ui.widgets.button.sampleProximity` (via
`ui.interaction_surface.sampleButtonProximity`), the visibility gate
`ui.widgets.button.proximityGlowVisible(theme.global)`, and the painters
`ui.widgets.button.paintProximityGlowAt` (Renderer hosts) /
`ui.cairo.drawProximityGlow` (the tray's Cairo menu).

## Shared mechanism (existing, reused verbatim)

* Sampling: `sampleButtonProximity(rect, x, y, clip, reach)` collapses every
  position beyond `border_glow_reach` to one inactive sample
  (`distance = inf`), so distant motion compares equal and cannot request a
  repaint. Coordinates come back local to the control rect.
* Gating: `proximityGlowVisible(theme.global)`. `theme.shellPalette()` copies
  `global` without touching any glow key, so gating on `global` matches what
  the popups paint with. When the gate is off, sampling stores the pointer but
  never requests repaints; painting no-ops.
* Painting (Renderer): `paintProximityGlowAt` paints inside the control box
  only, honours `renderer.effectiveClip()`, and reads `renderer.scale`, so
  fractional output scale and popup `factor` scaling are already handled and
  covered by `button_glow_tests.zig` (bit-identical at scales 1/1.25/1.5/2 and
  0.6/0.08 strength).
* Painting (widget painters): controls painted through `ui.paint.paint` get
  the glow for free once their sample is stored — `.row` through the tree pass
  (`paint.zig`'s `paintInteractiveProximity`, after the row fill, before the
  popup draws its text), `.button` through `ButtonData.proximity_*`. This is
  how the window menu's rows and close buttons are handled.
* Painting (Cairo): `ui.cairo.drawProximityGlow` layers the same painter
  behind the tray menu's rows.

### Hand-laid popup pattern (new, one shape everywhere)

Manual popups rebuild their hit arrays on every paint, so glow state is
re-derived from current geometry at paint time, never cached across relayouts:

1. The popup stores the pointer in logical popup coordinates
   (`pointer: ?[2]f32`), updated by `pointerMotion` and cleared by
   `pointerLeave`. Keyboard input never touches it — no synthetic glow.
2. Each hit/control gains `glow: ProximitySample = inactive`. At its paint
   site (where the control's rect is known) the popup samples against the
   stored pointer, the live clip and `theme.global.border_glow_reach`, and
   paints immediately, in the same interleaved position every widget uses:
   above the control background, below its text and icons.
3. `pointerMotion` resamples the *last painted* hit rects and compares against
   the stored samples: equal ⇒ no repaint (covers stationary pointer, motion
   outside reach); different ⇒ one full repaint, which resamples against
   fresh geometry (covers scrolling, expansion, async list updates).
4. `pointerLeave` clears the pointer and repaints once if any sample was lit.
5. Disabled controls are never sampled or painted. Samples live in the popup
   or menu struct: popups that are destroyed on close cannot carry stale
   state; long-lived structs (window menu, tray) reset on close.

## Coverage matrix (control level)

| Popup | Control | Eligible | Glow surface | Path |
|---|---|---|---|---|
| Battery | Power-profile rows ×3 | yes (skip when `!supports(profile)`) | row box (inset 4 with card bg) | `battery_popup.zig` |
| Battery | Power & Battery settings | yes | button box (20,474,328,36) | `battery_popup.zig` |
| Battery | Health/capacity/cycles cards, ring, labels | no — informational | | |
| Calendar | Previous month (268–308 × 112–152) | yes | glyph box, radius 6 | `calendar.zig` |
| Calendar | Next month (310–350 × 112–152) | yes | glyph box, radius 6 | `calendar.zig` |
| Calendar | Return-to-current-month header (y < 100) | yes | header band inset (8..360 × 8..96), radius 8 | `calendar.zig` |
| Calendar | Weekday header, date cells, today marker | no — noninteractive dates | | |
| Window menu | Action rows (Float/Tile/Always-on-top/Close/Force-close/Unpin/Remove…) | yes | row widget box | `taskbar/window_menu.zig` |
| Window menu | Desktop-mode rows | yes | row widget box | `taskbar/window_menu.zig` |
| Window menu | Input-source rows + "Input settings…" | yes | row widget box | `taskbar/window_menu.zig` |
| Window menu | Window-list rows + per-window close buttons | yes | row / button widget box | `taskbar/window_menu.zig` |
| Window menu | Paging chevrons | no — wheel-driven, not hit-testable | | |
| Window menu | Separator lines, vanished-window empty rows | no | | |
| Tray menu | Rows (enabled), Back row, submenu openers, checked rows | yes (skip `!enabled`) | `Page.rowBox` + shadow margin | `tray.zig` + `context_menu.zig` |
| Tray menu | Separator lines | no | | |
| Wi-Fi | Radio toggle | yes (skip disabled state) | unpadded toggle box | `network/popup.zig` |
| Wi-Fi | Network rows | yes | row card box | `network/popup.zig` |
| Wi-Fi | Join Hidden Network | yes | button box | `network/popup.zig` |
| Wi-Fi | SSID field, password field, reveal eye | yes (one surface) | the eye sits inside the field box; the field's glow covers it, matching the tree's single-surface secret input | `network/popup.zig` |
| Wi-Fi | Security select + option buttons | yes (skip `!canUse()` select) | button boxes | `network/popup.zig` |
| Wi-Fi | Auto-join checkbox | yes (skip `!canUse()`) | checkbox square only (tree parity) | `network/popup.zig` |
| Wi-Fi | Join / Cancel | yes (Join skip `!canUse()`) | footer slot rects | `network/popup.zig` |
| Wi-Fi | Network Settings | yes | button box | `network/popup.zig` |
| Wi-Fi | Status/empty/searching labels, sonar, scrollbar, connected-row info form | no | | |
| Transfers | Pause/Resume all | yes | button box | `transfers/popup.zig` |
| Transfers | Live rows, seeding rows, done rows (with `.done_row` hit) | yes | row boxes | `transfers/popup_rows.zig` |
| Transfers | Pause/resume/cancel/resolve/choose/stop-seeding | yes (only while the row paints them) | button boxes | `transfers/popup_rows.zig` |
| Transfers | Destination button (drawer) | yes | button box | `transfers/popup_rows.zig` |
| Transfers | Dismiss X (done rows) | yes | chrome button box | `transfers/popup_rows.zig` |
| Transfers | Open Files, Clear finished | yes | button boxes | `transfers/popup.zig` |
| Transfers | Speed graph, empty state, stats text, rows without hits | no | | |
| Volume | whole tree (selects, sliders, rows, buttons, scroll groove) | already integrated | | `volume_popup.zig` |
| Start menu / Launcher | whole tree | already integrated | | `start_menu/*` |
| Power menu | five tiles (tree rows) | already integrated | | `power_menu.zig` |
| Toasts | close + action buttons (tree) | already integrated | | `notifications/toast.zig` |
| Window previews | none — live client thumbnails, no per-control input, whole panel is one click target | exempt | | `taskbar/preview.zig` |
| Control center, Settings windows | separate app windows, not taskbar popups | out of scope | | |
| Desktop right-click menu | desktop canvas surface, not a taskbar popup | out of scope | | `desktop/menu.zig` |

Activation-path traces completing the initial audit: the wired-network tray
item opens the control center's Network page (no popup); the input-source tray
item opens the window menu in sources mode (covered above); there is no
Bluetooth tray item or Bluetooth taskbar popup (control center page only).

## Defects found (fixed by this work)

* `src/input/motion.zig` groups `.calendar, .battery_popup, .volume_popup`
  into one hit case with no popup-specific motion: battery and calendar
  receive no pointer motion or leave at all. The case is split and leave
  blocks are added, mirroring the power menu's pattern.
* `network/popup.zig` `motion` and `transfers/popup.zig` `motion` return
  early when the hovered hit index is unchanged; `taskbar/window_menu.zig`
  `motion` returns early when row and close-button hover are unchanged;
  `tray.zig` `menuMotion` returns early when the selected row is unchanged.
  All four are restructured to separate proximity sampling from the
  selection/hover transition.
* No `.wifi_popup`/`.transfers_popup` leave path exists: stale hover keeps the
  row glide animating after the pointer leaves. Leave handling is added
  (clears hover state as well as glow samples).
* Toasts never receive `pointerLeave`: the last glow sample stays painted
  after the pointer leaves the toast. A leave-clear is added in
  `src/input/motion.zig` (A5).
* Long-lived menu structs (`window_menu`, tray) reset glow state on close so
  a reopen starts without stale proximity.

Pre-existing, watched but not changed here: the power menu does not rebuild
its tree on a live theme change (its captured row colours go stale until
reopened); glow gating itself reads `theme.global` live, so the glow respects
theme changes even where other captured colours do not.

## Batches

* **A1 Battery + calendar**: control enumerators shared by motion, paint and
  press; motion + leave routing in `src/input/motion.zig`; glow painted above
  profile-row/card fills, below text; settings button via `ButtonData.proximity_*`.
* **A2 Context menus**: window menu (all four flavors — rows and close
  buttons via their widget boxes, since every row is painted through
  `ui.paint.paint`), tray menu (per-row Cairo glow through an optional
  `context_menu.row` proximity parameter, glide untouched), motion
  restructures, close-time reset, stale-hover fixes.
* **A3 Wi-Fi popup**: per-hit glow samples, scroll-viewport and eased-form
  clips (the glow painter already honours `renderer.clip`), collapsed and
  expanded content, async-update safety by construction (samples re-derived at
  paint).
* **A4 Transfers popup**: same per-hit pattern in `popup.zig` and
  `popup_rows.zig`; row identity stays job-id keyed; drawer and arm states
  repaint with current geometry.
* **A5 Existing integration**: verify volume/start/power coverage (audited as
  complete); fix the toast leave-clear gap; confirm no hand-laid controls
  hide in those trees. **Done**: the audit found exactly one gap — toasts
  never learned the pointer had left, so their last glow sample stayed
  painted; `clearToastHover` now clears it. The volume popup, start menu
  and power menu are fully wired already; the power menu's captured row
  colours going stale across a live theme change is pre-existing and
  outside this work.
* **A6 Qualification**: `git diff --check origin/master...HEAD`, `zig build`,
  `zig build test --summary all` in Debug; popup integration tests with
  `REDIWM_TEST_RENDERER=gles2` (battery, calendar, wifi, transfers, tray,
  window menu, volume, power, start, toasts); before/after screenshots per
  popup. ReleaseSafe deferred to PR preparation per assignment.

## Performance rules honoured by the design

Sampling is a fixed walk over ≤ 288 rects with no allocation; every
out-of-reach sample compares equal to the previous one, so a stationary
pointer or motion outside reach requests no frame; repaints go through the
popups' existing full-buffer `refresh()` at the same cost class as a hover
transition today, coalesced by `scheduleFrame`; no new timers — the tray's
existing `tickMenu` glide stepping is untouched and glow changes piggyback on
input-driven repaints; popups whose `tick` animates (wifi expansion, glide)
already repaint per frame and resample for free. No GPU readbacks; painting is
the existing software `PanelBuffer` pass.

## Tests

Deterministic unit tests beside the code (`*_tests.zig` / in-file, no live
output — the popups' structs already support `output: undefined` tests):
entry into reach, movement within one control, adjacent controls, exit and
clear, disabled controls, global disable (`button_hover_glow_enabled = false`),
zero opacity/geometry keys, fractional scale (painter parity is pinned by
`button_glow_tests.zig`; popup sampling asserts scale-independent logical
distances), scroll clipping, relayout under a stationary pointer, close/reopen
staleness, keyboard-only navigation, no-repaint outside reach, and unchanged
click targets. Pixel-level assertions land in the existing
`REDIWM_TEST_RENDERER=gles2` suites (`tests/battery_popup.py`,
`tests/calendar_popup.py`, `tests/wifi_popup.py`, `tests/transfers_panel.py`,
`tests/tray.py`, `tests/volume_popup.py`) where the pointer-motion harness
already exists.

Two layers cover the tray menu specifically: the synthetic unit test seeds
`menu_glow` entries by hand and checks sampling decisions, while the tray
integration suite's 1.5× run exercises the real thing end to end — rows
record their glow surfaces inside the actual Cairo `paintMenu` pass and
paint through `ui.cairo.drawProximityGlow` at fractional scale, with the
glide, paging and activation all live. The Transfers panel's pixel-level
unit regression (scales 1 and 1.5) likewise paints the whole panel through
its real paint sites, not a synthetic fixture.
