# IME focus synchronization (issue #339)

Drafted 2026-12-16 for the `fix/ime-focus-synchronization` branch.
Status: Stage 0 audit complete; the defect below is confirmed at the code
level, the failing regression test is not yet in the tree.

## Reported behavior

A Fcitx5 user reports intermittent input failure after switching
applications: typing stops until a Shift press (their configured input
trigger) restores it. Other desktop environments do not show it.
Reporter details (version, apps, native/XWayland, switch mechanism) are
requested in issue #339 and still pending.

## Established facts

Verified against wlroots 0.20.2 (`types/wlr_text_input_v3.c`), the relay
(`src/input/text_input.zig`), Fcitx5 master (`waylandimserverv2.cpp`) and
the existing test suites.

* wlroots emits `events.enable` only on a **false→true transition** of
  `current_enabled` at commit time. A client that sends `enable`+`commit`
  while already enabled gets `events.commit` instead.
* `send_enter`/`send_leave` set and clear `focused_surface` but **never
  reset `current_enabled` or `pending_enabled`**. Enabled state survives
  any number of leave/enter cycles.
* `commit` is accepted **without a focused surface** (wlroots only logs).
  A late enable therefore transitions state without focus; the relay's
  `activate()` correctly rejects it (surface check), but the transition
  is consumed: the later re-enter cannot produce another `enable`.
* The relay activates a v3 endpoint from exactly one place:
  `TextInput.enabled()` → `relay.activate()`. `committed()` only calls
  `sendState()` **when the endpoint is already active**. `syncFocus()`
  deactivates on focus-away and sends enter on focus-back, but **never
  re-activates a still-enabled endpoint**.
* The v1 path re-activates in `syncFocus` (`newly_entered or
  self.active == null`). The v3 path has no equivalent. This asymmetry
  is the defect: the focused application is left without an active IME
  endpoint.
* text-input-v3 is double-buffered and the spec states that
  enable/disable are "not expected to be paired" and that the
  compositor "must be able to handle consecutive series of the same
  request". A client that re-enters still enabled is protocol-legal.
* On `deactivate`+`done`, Fcitx5 destroys its keyboard grab and (unless
  configured persistent) its virtual keyboard, and focus-out its input
  context; the grab and focus only return on the next `activate`+`done`.
  A relay that sends `deactivate` without a matching `activate` therefore
  disconnects the IME from all further keystrokes, not just from
  composition. The reporter's Shift press is Fcitx5's configured
  trigger key; toggling its internal state is what restores an input
  context — it does not touch any compositor state.
* Reference implementations re-derive activation instead of relying on
  transitions: labwc's `update_active_text_input()` selects any endpoint
  with `focused_surface && current_enabled` at every focus change,
  enable, disable, commit, destroy and method connect; sway 1.12 added
  the same hardening ("text_input: Ignore enable requests from
  unfocused windows" and kin).
* `tests/terminal_ime.py` documents the precondition in a comment:
  "Focus loss disables the input. Without that, the input method is
  never activated again when the window comes back." All existing v3
  coverage exercises clients that disable on focus loss. No test covers
  a client that stays enabled across leave/enter.

## Root cause

`syncFocus()` deactivates the previous endpoint on every focus change,
but activation on focus-back depends entirely on the client producing a
fresh false→true `current_enabled` transition. A client that re-enters
with its text-input still enabled (protocol-legal; several toolkits tie
enable to their own window-activation state rather than to
text-input enter) yields only `events.commit`, which the relay ignores
while inactive. The IM receives `deactivate` and never `activate`,
Fcitx5 drops its grab, and typing is dead until the user's trigger key
restores Fcitx5's internal input context.

Secondary gaps in the same code path, fixed by the same design:

* `activate()` silently drops activation when blocked or when the
  endpoint's surface does not match keyboard focus, and nothing retries
  it at the next transition.
* A late enable consumed while unfocused (see "Established facts")
  leaves the endpoint enabled without a pending transition; only
  re-derivation on the next focus change can recover it.

## Coverage map

| Suite | Covers | Gap for this defect |
|---|---|---|
| `tests/terminal_ime.py` | preedit/commit via a real IM peer, focus loss/gain, per-tab activation, stale-reply drop | the app always disables on focus loss |
| `tests/text_input_v1.py` | v1 fields, v1/v3 coexistence, IME reconnect, lock isolation, serial staleness | v3 refocus tested only through `modern.send("enable")` after a disable |
| `tests/switcher_ime.py` | modifier echo to the grab during Alt+Tab dismissal | no activation-state assertions on refocus |
| `tests/input_sources.py` | fake Fcitx D-Bus source switching | orthogonal (sources, not the relay) |

Diagnostics: IPC `GetTextInput` already reports method connected/active,
keyboard grab, focused window, endpoint enabled/pending, caret rectangle
and popup state without ever exposing text — sufficient for Stage 1.

## Implementation stages

### Stage 1 — reproduction and diagnostics

Extend `tests/input_protocol_client.c` with a mode that keeps the v3
text-input enabled across `leave` (no `disable`+`commit` on leave),
matching the protocol's non-paired enable/disable allowance. Use the
`input_protocols.py` Session harness with two app peers plus the fake
IME peer; switch focus by mouse (`focus_window`/`move_cursor`), Alt+Tab
(`focus_next` keybind, like `switcher_ime.py`) and workspace switch;
include a rapid switch (switch back before the first peer's replies
settle) and IM disconnect/reconnect. Record the transition table from
`GetTextInput` and the IM peer's activate/deactivate log at each step.
No production code changes.

### Stage 2 — regression test

`tests/ime_refocus.py`: the focused peer enables text input; focus
moves to a second peer and back; the test asserts the IM peer receives
a final `activate` for the re-focused peer and that a subsequent
`commit-text` reaches it. Must fail on master and pass after the fix.
Rapid-switch variants assert the same invariant without asserting
event counts (ordering between peers is scheduler-dependent).

### Stage 3 — fix

Mirror labwc's derivation, smallest change to the existing relay:

* In `syncFocus()`, after sending enter, when `self.active == null`,
  select a v3 endpoint of the focused client with
  `focused_surface == surface and current_enabled` and activate it.
  Selection prefers the endpoint already active (same surface), then
  the most recently created one of the focused client. `activate()`
  already re-checks `blocked()`, the focused surface and the method,
  so lock/auth isolation and stale-reply rejection are unchanged.
* No re-activation when an endpoint is already active (the relay stays
  the single authority; no unconditional activation on focus changes,
  no timers, no synthetic events, no parallel focus tracking).

Client-visible difference: an already-enabled text-input regains the
IME immediately on focus-back instead of never.

### Stage 4 — qualification

`zig build test`; `tests/ime_refocus.py`, `tests/terminal_ime.py`,
`tests/text_input_v1.py`, `tests/switcher_ime.py`,
`tests/files_ime.py`, `tests/input_sources.py`, `tests/dead_keys.py`;
Debug and ReleaseSafe builds; GLES2 and Vulkan. Final manual
qualification with a real Fcitx5 installation: two native Wayland
text-input clients, both switch mechanisms, IME-enabled ↔ ordinary app
switches, composition mid-switch, `fcitx5 -r` reconnect, and the lock
screen remaining isolated. Confirm the regression test fails before
and passes after the fix.

## Invariant compliance

* Only the focused, enabled endpoint is selected (surface equality in
  the derivation, plus `activate()`'s existing checks).
* Delayed replies keep their serial guard (`methodCommit`'s
  `current_serial != done_serial` drop) — untouched.
* The IM's virtual keyboard still bypasses the grab (`keyboardGrab`).
* Lock/auth: `blocked()` gates both `syncFocus`'s surface choice and
  `activate()`.
* Candidate popups: `updatePopups` runs from the same paths as today;
  popup visibility requires the active endpoint, so the fix restores
  popups together with activation.
* Diagnostics remain metadata-only.
