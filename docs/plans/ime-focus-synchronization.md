# IME focus synchronization (issue #339)

Drafted 2026-12-16 for the `fix/ime-focus-synchronization` branch.
Status: both defects below are confirmed, fixed and covered by
`tests/ime_refocus.py` (each segment fails with its fix reverted);
qualification includes a real Fcitx5 5.1.25 run.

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

Two defects, both confirmed with a deterministic failing regression and
against a real Fcitx5.

### 1. The relay never re-activates a still-enabled endpoint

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

### 2. An IME keyboard teardown drops the next focus change

Found by the real-Fcitx5 qualification: Fcitx5 destroys its virtual
keyboard when the compositor deactivates it, after its echoed keys made
that keyboard the seat's. wlroots clears the seat keyboard on device
destruction, and `Keyboard.enter` then silently dropped every focus
change until some other keyboard produced an event. After such a
deactivation, clicking or Alt+Tabbing into another window does not move
keyboard focus at all — the reporter's "the focused cursor does not
follow". Restoring the seat keyboard has to happen at the use site
(`Keyboard.enter`): wlroots' own clearing listener runs after
RediWM's device-destroy listener, so a restore in `handleDestroy` is
too early and never fires.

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
IME peer; switch focus by a real mouse click (`move_cursor` +
`click` through the hit-test path), Alt+Tab (`focus_next` keybind, like
`switcher_ime.py`) and the `focus_window` IPC action; include a rapid
switch (switch back before the first peer's replies settle) and IM
disconnect/reconnect. Record the transition table from `GetTextInput`
and the IM peer's activate/deactivate log at each step. Peer command
acks are printed after a roundtrip, so they are deterministic barriers
for the compositor having processed a command's requests.

### Stage 2 — regression test

`tests/ime_refocus.py`: the focused peer enables text input; focus
moves to a second peer and back; the test asserts the IM peer receives
a final `activate` for the re-focused peer and that a subsequent
`commit-text` reaches it. Segments cover a mouse-click refocus (real
pointer input through the hit-test path; `focus_window` covers the IPC
focus action elsewhere), Alt+Tab, a rapid switch through an enabled
input with a cross-app delivery guard, method reconnect, an IM
virtual-keyboard teardown followed by focus changes, and a client with
two enabled text-input objects recovering its most recently enabled
one. Each segment fails with its fix reverted.

### Stage 3 — fix

Two changes, one per defect:

* Defect 1, mirroring labwc's derivation in the existing relay: in
  `syncFocus()`, after sending enter, when `self.active == null`, select
  a v3 endpoint of the focused client with
  `focused_surface == surface and current_enabled` and activate it.
  Selection follows the most recently enabled endpoint (each enable
  transition stamps a generation), matching the enable-signal path
  where the last enable wins — registration order is not activation
  order. `activate()` already re-checks `blocked()`, the focused surface
  and the method, so lock/auth isolation and stale-reply rejection are
  unchanged.
* Defect 2, at the use site: `Keyboard.enter` restores a surviving
  keyboard (physical first, other virtual next, the IM's echo keyboards
  last) when wlroots cleared the seat keyboard, instead of dropping the
  focus change.

No re-activation when an endpoint is already active (the relay stays
the single authority; no unconditional activation on focus changes,
no timers, no synthetic events, no parallel focus tracking).

Client-visible difference: an already-enabled text-input regains the
IME immediately on focus-back instead of never, and focus changes
survive an input method's keyboard teardown.

### Stage 4 — qualification

`zig build test` (923 passed, 0 failed); Debug and ReleaseSafe builds;
`tests/ime_refocus.py`, `tests/terminal_ime.py` via `tests/terminal.py`
(failing on pristine HEAD at unrelated window-close/tab-transfer checks
in this environment — adjudicated by running the suite on a HEAD
worktree, which fails the same checks), `tests/text_input_v1.py`,
`tests/switcher_ime.py`, `tests/files_ime.py`, `tests/input_sources.py`,
`tests/dead_keys.py`, `tests/input_protocols.py`. Real Fcitx5 5.1.25
with pinyin: connect/activate/grab, grab→virtual-keyboard round trip,
still-enabled refocus (activation, grab and delivery), pinyin
composition into the v3 client, and method replacement — all pass.
Renderer qualification: input-path only, exercised on the default
headless pipeline.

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
