# Always on Top and browser picture-in-picture

Branch: `feat/always-on-top`. Revised 2026-12-09 to the owner's reduced scope;
evidence is in `docs/reviews/always-on-top-architecture-audit.md`.

## Scope

In: compositor-owned Always on Top state; a checked **Always on Top** row in
the compositor window menu and in the application menu of native rediwm apps
(Files, Editor); automatic Always on Top, floating and no activation for
recognized browser PiP windows; stacking above fullscreen windows and games.

Out (withdrawn by the owner): titlebar wheel and middle-click gestures,
accent glyphs and any titlebar rendering change, new shortcuts, new menus,
new public IPC commands or CLI options, Canvas zoom changes, unrelated
refactoring.

## Behaviour

Order, highest first: lock and secure surfaces; shell overlays and menus
(taskbar, overlay, IME and lock trees above `World.tree`); Always on Top
windows; fullscreen windows; ordinary windows; desktop. Layer-shell and
layout-specific order stay as they are.

* Raising an ordinary window never covers an Always on Top window; Always on
  Top windows raise among themselves.
* Changing the state does not activate, move, resize, float or unfloat the
  window. Turning it on raises the window and its dialogs to the top.
  Turning it off, by menu or by a rule, puts the window and the dialogs that
  were pinned only through it right under the active window, so the active
  window stays the top ordinary window (focusing an already focused window
  does not raise it). A dialog Always on Top itself stays pinned. If the
  active window is pinned, part of the group, hidden or on another
  workspace, the window stays on top of the ordinary windows.
* Hidden windows stay hidden: the state changes order only.
* A window is stacked with the pinned class when it or one of its owners is
  Always on Top, so dialogs stay above their owners.
* Focus and MRU order are separate and unchanged.

## State

`Toplevel.always_on_top_override: ?bool` (the menu choice, for the window's
lifetime) and `LiveRules.always_on_top: ?bool` (rules, built-ins first).
Effective = override, else rule, else false. An explicit false override
survives later metadata. `window_stacking.set` is the one mutation path: it
records the override, reconciles order, syncs Xwayland, publishes to the
window's titlebar-tabs object and emits `window_changed`.

## Stacking

`src/window_stacking.zig`:

* `pinned(top)`: the stacking class (self or an owner effective).
* `floor(top)`: for an unpinned window, the first pinned frame in
  `World.tree`. `Toplevel.raise` uses the lower of it and the scrolling floor.
* `settle(top)`, `reconcile(server)`: restore the invariant (all pinned
  frames after all unpinned ones, relative order kept) after map, state or
  class changes and overview exit.
* `scroll_tiling.Layer` gains a top `pinned` layer so per-workspace
  restacking agrees.

## Menus

* Compositor menu: `Action.always_on_top` before Close, for any real window
  target (not placeholders), painted checked from the effective state.
* Native apps: `rediwm_titlebar_tabs_v1` version 5 adds the
  `always_on_top(enabled)` event (sent when the strip attaches to its window
  and on every change) and the `set_always_on_top(enabled)` request, honoured
  only while that window has keyboard focus and the session is unlocked.
  `ui/client_tabs.zig` mirrors the last value; Files and Editor show the
  row, checked, only when the compositor reported a value.

## Browser PiP

Built-in rules, before user rules (any user rule overrides them):
`always_on_top = true`, `floating = true`, `focus = false` for

* Wayland: app ID `firefox*`, `org.mozilla.firefox`, `floorp`, title
  `Picture-in-Picture`;
* X11: class `firefox*` or `floorp`, instance `Toolkit`, title
  `Picture-in-Picture`.

The title is late on Wayland, so map re-checks the built-ins' `focus`.
Chromium-family PiP is not recognized: on Wayland it has no app ID, and only
the title is known on X11. README gives a user rule. Localized Firefox titles
are not matched.

New rule key: `always_on_top = true|false` (live).

## Input during games

A locked pointer keeps pointer focus on its surface across synthetic pointer
refreshes, so a PiP raised under the hidden cursor cannot release the game's
lock. Real motion and confinement are unchanged.

## Qualification

Sandbox: `zig ast-check` and unit tests where they build. Owner's machine:
`zig build`, `zig build test`, `tests/taskbar_peek.py`,
`tests/window_rules.py`, `tests/scrolling.py`, `tests/overview.py`, and the
manual checks in the PR (real Firefox PiP on Wayland and X11, a fullscreen
game with mouse-look, scanout log before, during and after PiP).
