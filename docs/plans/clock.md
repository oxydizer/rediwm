# Clock for RediWM

**Implemented on `feat/clock` · 12 December 2026**

The four pages below are available in `rediwm-clock`. The [test guide](../../TESTING.md)
covers the reference clocks and private desktop checks. The optional chime
uses the compositor bell. It follows the saved Do Not Disturb setting, while
temporary changes through IPC affect notification banners only. If the
background process crashes, an open Clock reconnects automatically. With the
window closed, relaunch Clock to recover pending alerts within this session.

## Original design

Build `rediwm-clock` as a native, resizable Wayland app. Open **World Clock**
first so users can compare places at a glance. Keep **Alarms**, **Timer** and
**Stopwatch** in the same sidebar. Launch from the app menu and leave the
[taskbar clock](../../src/taskbar/pointer.zig) opening its current calendar.

The screenshot shows World Clock. The other three screens and their behaviour
on close are proposals. Ship one working page at a time, adding each sidebar
item when its page is ready.

## 1. World Clock

Use the proportions in `Screenshot-1797044963-289374515-1.png`. At the
reference size, the window is about 860 × 720 including decorations, with a
190 px sidebar, 20 px content inset and six rows about 86 px high separated
by 8 px gaps. Treat these as visual targets at scale 1. Let the theme, font
metrics and available space determine the layout.

```text
 Clock                                                   ─    □    ×
──────────────────┬──────────────────────────────────────────────────
                  │ World Clock                 [ Search… ]  [ + Add ]
 › World Clock    │ Track time across your locations
   Alarms         │
   Timer          │  (dial)  San Francisco       UTC−08:00    06:50  …
   Stopwatch      │          United States (PST)           Fri, Dec 12
                  │
                  │  (dial)  Sydney              UTC+11:00    01:50  …
                  │          Australia (AEDT)            [Sat, Dec 13]
```

* Use standard window decorations. Pair sidebar labels with globe, bell,
  hourglass and stopwatch icons. Highlight the active row with a rounded
  selection. Keep the sidebar and search header in place as the cards scroll.
* Give each rounded card a thin border and a 72–76 px analogue dial with
  fine ticks, contrasting hands and an accent hub. Set the city above the
  country and zone abbreviation. Align UTC offsets, large digital times,
  dates and overflow buttons across rows. Reserve digit widths so the
  columns stay still when 09:59 becomes 10:00.
* Draw both hands and digits from the same local time, including the hour
  hand's progress through the hour. Give dates that differ from the user's
  local calendar day an accent pill. Keep the weekday and date readable
  without colour, including when the city is a day behind.
* Use the dark theme and red accent for visual review. Follow the active
  theme in use. On narrow windows put search and Add below the heading,
  fold the offset into the secondary line and shrink or drop the dial before
  sacrificing the time or menu. If needed, collapse the sidebar to
  icons with tooltips. Keep keyboard focus visible and the list vertical.

### Adding and managing places

1. Start with the user's local time on first launch. Allow an intentionally
   empty list after the last removal and offer **Add a city**. The six cities
   below are a review fixture.
2. Label the field “Add a city, country, or time zone…”. Ctrl+F or **Add**
   with no selection focuses it. Search offline as the user types. List
   matching places with country and IANA zone to distinguish names. Arrow
   keys move the selection. Enter or **Add** saves it. Escape closes the
   results. Show a clear no-match state.
3. Scroll to the new card. Adding the same place again focuses its existing
   card. Two cities sharing a zone can coexist. Offer **Move up**, **Move
   down** and **Remove** through the overflow menu, with Undo for removal.
   Preserve order, selection and scroll position when switching pages.
4. Save ordered place IDs and zone IDs atomically under
   `$XDG_STATE_HOME/rediwm/clock/` with the normal `~/.local/state` fallback.
   Follow [RediTerm's private atomic writes](../../src/rediterm/preferences.zig).
   Use bounded, versioned data. Surface failed saves and keep unavailable
   places removable if zone data disappears.

### A repeatable visual check

Render the six places in this order at **2025-12-12 14:50 UTC** with London
as the local zone, English labels and 24-hour time. This reproduces the
reference's digital times. Only Sydney should have a highlighted date.

| City | IANA zone | UTC offset | Time | Date |
| --- | --- | ---: | ---: | --- |
| San Francisco | `America/Los_Angeles` | −08:00 | 06:50 | Fri, Dec 12 |
| New York | `America/New_York` | −05:00 | 09:50 | Fri, Dec 12 |
| London | `Europe/London` | +00:00 | 14:50 | Fri, Dec 12 |
| Berlin | `Europe/Berlin` | +01:00 | 15:50 | Fri, Dec 12 |
| Singapore | `Asia/Singapore` | +08:00 | 22:50 | Fri, Dec 12 |
| Sydney | `Australia/Sydney` | +11:00 | 01:50 | Sat, Dec 13 |

Use the installed zone abbreviation, which can be numeric (`+08` for
Singapore here). Switch the local zone to Auckland at the same instant.
The first five dates should now be highlighted as the previous day.
Sydney should lose its highlight. All six times should stay the same.

### Implementation steps

1. **Build the window** following [Calculator](../../src/calculator/client.zig)
   with `src/clock_main.zig`, `src/clock/` and
   [`app_kit.window.run`](../app-kit.md). Use the kit's settings, scaling,
   Compose and IME support. Lay out each box once for painting, hit testing
   and damage. Use [shared UI](../../src/ui/AGENTS.md) rows, field, primary
   button, ghost menu button, `ui.context_menu` and vertical scrolling.
   Add a stateless dial model and painter in `src/ui/widgets/`. Reuse shell
   icons and add the missing hourglass and stopwatch to the shared set.
   Use `app_bg`, `app_sidebar`, `app_item`, `sidebarForeground()`, `window_fg`,
   `shellPalette().accent` and theme heading, text and status sizes.
2. **Share the place catalogue** by extracting the bounded `zone.tab` reader from
   [Region settings](../../src/control_center/sections/region.zig) into a
   shared, compositor-independent module. Preserve its sorted options and UTC.
   Join `iso3166.tab` for countries, show readable city names and add a small
   reviewed alias list. San Francisco needs its own place ID mapped to
   `America/Los_Angeles`. Use `ui.fold.contains` for matching. Keep local time
   and UTC available if the catalogue is missing. Update
   [Nix's zoneinfo path substitution](../../nix/runtime-paths.nix) with the move.
3. **Sample UTC once per refresh** and resolve offsets, daylight saving,
   abbreviations and calendar dates through cached GLib
   `GTimeZone` handles for validated zone IDs. Keep process `TZ` untouched.
   Link `glib-2.0` on Clock and its tests, hand-declare the small ABI and check
   `g_time_zone_new_identifier` availability on supported builds. Reuse
   `ui.value_format.time_format` for 12/24-hour time and
   `app_kit.settings.formatsLocale()` for a private date locale. Expose the
   current regional zone alongside that accessor. On reload or resume,
   refresh the local zone, day comparisons and displayed formats together.
4. **Schedule updates** with the kit's `timeoutMs` and `onLoop`. Set one
   deadline at the next minute boundary for all visible rows. If we add a
   seconds hand later, share one second tick. Use `frameDamage` to repaint
   changed dials and text. Stop World Clock ticks on other pages, an empty
   list or a suspended window. Recompute from the clock after a delay.
5. **Install Clock** alongside Calculator in
   [`build/apps.zig`](../../build/apps.zig)
   and [`build.zig`](../../build.zig). Add `zig build clock`, the default
   install, matching `rediwm-clock` app ID, localised desktop entry and SVG
   icon. Include both assets in `scripts/install-session-root.sh` and
   `scripts/release-verify.sh`. The build already generates the binary list.
   Include new strings in the catalogue and `po/lint-files`.

**The milestone is complete** when a user can launch Clock, reproduce the
six-city view, edit it by keyboard and reopen it with the same order.

## 2. Stopwatch

Centre a large elapsed time above **Start**, **Lap** and **Reset**. Start
becomes Pause, then Resume. Show each lap's split and cumulative time below,
newest first. Keep it running when switching pages or minimising. Confirm
before closing a running stopwatch. Keep laps in memory for this window.

Use `platform.clock.monotonicNs()` plus accumulated elapsed time, so setting
the wall clock cannot change a lap. This measures awake time and pauses
during system sleep. Request frame callbacks only while running and visible.
Check that pausing, switching pages and resuming preserve exact lap totals.

## 3. Timer and background delivery

Start with one countdown. Use shared hour, minute and second steppers, a
[progress ring](../../src/ui/widgets/progress_ring.zig) and a large readout.
Disable Start at zero. Support pause, resume, reset and restart from the
original duration. At zero show **Dismiss** and **Restart** once, even if
the window has been closed.

Build the delivery path here so Alarms can reuse it. The
[app loop](../../src/app_kit/window_loop.zig) ends after the last window
closes. Put scheduling and alert state in one unprivileged session helper
that the window can reconnect to. Store the active deadline in private
session state for crash recovery. Start the helper on demand or at login for
enabled alarms. Keep World Clock and Stopwatch independent of it. Use the
[session lifecycle](../../src/session/services.zig) for shutdown, provide
recovery after helper failure, isolate nested sessions and exclude the greeter.
If scheduling fails, show the error before claiming a timer or alarm is armed.

* Arm the next deadline only. Base durations on elapsed time including sleep
  via [the platform boot clock](../../src/platform/system.zig) where supported.
  Verify suspend accounting on each OS. Recheck on resume and report an
  expired timer once. A countdown ends at logout. Clock never wakes the machine.
* Use [notification actions](../../src/notifications/dbus_handlers.zig) and
  retain missed alerts in Clock when notifications are unavailable or hidden.
  Respect lock and Do Not Disturb. Implement and test a stoppable, optional
  chime separately from the visual notification. Refer to the
  [Calendar reminder plan](calendar.md) for recovery and duplication risks.
* Close the window mid-countdown, reopen from a second launch and restart
  the helper. Verify one countdown, one completion and no idle display ticks.

## 4. Alarms

Use the same cards for the local time, optional label, selected weekdays,
next occurrence, enable switch and edit/delete menu. **Add alarm** opens
a shared dialog with hour and minute steppers, repeat days and Save/Cancel.
Show the next ring date before saving. Offer **Snooze** and **Dismiss**
when due.

Persist alarm definitions, snoozes and the last handled occurrence in the
helper. Restore enabled alarms at login. Recalculate after edits, resume,
regional zone changes and wall-clock jumps. On a skipped local time, use
the first valid minute after the gap. On a repeated time, ring only on the
first occurrence. Disable a one-shot alarm after it fires. Verify both
transitions and ensure a restart or clock rollback cannot repeat an alert.

## Verification

* Put pure model tests alongside the code and connect them to `zig build test`.
  Cover the table above, Kathmandu (+05:45), daylight-saving boundaries,
  12-hour noon and midnight, shared-zone cities, malformed state and live
  settings changes. Inject time in tests only.
* Follow [Calculator's private compositor test](../../tests/calculator.py)
  for `tests/clock.py`. Exercise search, add, reorder, remove, relaunch, focus,
  scrolling and resize. Inspect IPC screenshots after geometry settles at
  scales 1 and 1.5, with light and dark themes and long translated names.
* Follow [TESTING.md](../../TESTING.md) for Debug, ReleaseSafe, unit and
  translation checks. Run `tests/calendar_popup.py` after sharing the zone
  catalogue. For background delivery also run notification, session and
  greeter coverage, including lock, logout, restart and missed alerts.
