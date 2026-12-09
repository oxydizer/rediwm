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

The title is late on Wayland, so map asks all rules again for `focus` only
(`window_rules.mapFocus`): the first-commit value if there is one, else
built-ins then user rules for the identity at map, user rules winning. Other
open-time properties keep their first-commit values. A PiP window renamed
only after it mapped (and took focus) is not undone: see AOT-05 below.
Chromium-family PiP is not recognized: on Wayland it has no app ID, and only
the title is known on X11. README gives a user rule. Localized Firefox titles
are not matched.

New rule key: `always_on_top = true|false` (live).

## Input during games

A locked pointer keeps pointer focus on its surface across synthetic pointer
refreshes, so a PiP raised under the hidden cursor cannot release the game's
lock. Real motion and confinement are unchanged.

## Qualification

Sandbox: `zig ast-check` and the list-model and rule unit tests, run alone
with Zig 0.17.1. Owner's machine: everything else.

Passed on the owner's machine at `7ecbfb2d`: Debug build and unit tests,
i18n, `tests/taskbar_peek.py` (stacking and unpin), `tests/overview.py`,
`tests/pointer_constraints.py`, `tests/direct_scanout.py`, 13 selected
`tests/scrolling.py` cases. Known failures on master too: scrolling
`mode_memory`; a workspace assertion in `tests/wlr_protocols.py`. Xwayland
runtime qualification is tracked separately (oxydizer/rediwm#234) and is not
a gate for this PR.

Regressions added after the independent audit (AOT-03 to AOT-08):

* unit: `chooseAnchor` eligibility (`window_stacking.zig`), `mapFocus`
  precedence (`config/window_rules.zig`);
* `tests/pointer_constraints.py`: an Always on Top window opening, moving
  and zooming under a locked cursor keeps keyboard and pointer focus and the
  lock with the game, relative motion flows, shell escape and unlock work;
* `tests/always_on_top_protocol.py`: titlebar tabs v5 requests from the
  focused window, refused background requests, compositor-side changes,
  the answer to an unchanged request, version 4 clients.

Final review hardening (PR #235):

* the Editor menu is one row table (`editor/app.zig` `menu_rows`) read by
  painting, hit testing, height and dispatch; `editor/menu_tests.zig`
  checks they agree with and without the Always on Top row;
* stacking unit tests: interleaved partition (pinned A, ordinary B, pinned
  C, ordinary D become B, D, A, C), idempotence, and the no-anchor fallback
  keeping the rule;
* `tests/scrolling.py always-on-top` (`tests/scrolling_always_on_top.py`):
  a pinned floating window over the strip through focus changes, maximize
  and fullscreen, then unpinned from the menu it is an ordinary floating
  window again (above the strip, under a focused fullscreen window).

Still manual: Files and Editor menus; native Firefox PiP over a fullscreen
application, game focus, pointer lock and relative motion with PiP; direct
scan-out suspended and recovered on hardware.

### AOT-05: PiP named after it mapped

Characterize with native Wayland Firefox before changing anything. With
`WAYLAND_DEBUG=1 firefox 2> ff.log` and the compositor at debug log level,
open a PiP over a focused window and record the order of
`xdg_toplevel.set_title("Picture-in-Picture")`, the first `wl_surface.commit`
with a buffer (map), and the compositor's focus change for the new window
(`rediwm-msg windows`, `is_focused`). If the title comes before the map, the
current `mapFocus` path covers it. If it comes after, the PiP takes focus on
map; propose a correction then, with that event log.
