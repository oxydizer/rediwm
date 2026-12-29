# Input

* **Shortcut actions**: `config/shortcut_actions.zig` owns the serialized
  action vocabulary and typed semantic routes for both dispatchers. Admission
  (including physical keys, lock, grabs, inhibitors and device state),
  backend support and real service results still belong to each dispatcher.
  Clint's configured seat-code adapter and its separate hardware/source/profile
  dispatch must not report success for routes without real implementations.
  `keybinds.zig` remains the public parser and action-type alias.

* **Lone Super** (start_tap.zig): the shared receipt reducer owns symbolic
  eligibility and the one-shot owner/code lease. Classic and Clint keep
  backend-specific physical-key receipts, focus/lock/grab admission, and
  cancel on intervening input. Never substitute the client-delivered key
  list for physical held keys; Clint checks distinct devices before
  libinput collapses duplicates. A matching genuine release is delivered
  to its ordinary recipient before opening or closing Start. Win+Space
  remains a normal configured launcher shortcut. Tests: reducer unit tests,
  tests/native_scene/seat.zig, Classic tests/start_menu.py, and
  installed nested tests/native_scene/desktop.py.

* **Per-device pointer settings:** `Pointer` owns its stable identity and a
  monotonic live token. Settings resolves the token on every callback; no UI
  state may retain a device pointer. `persistentId` rejects missing/ambiguous
  identities. Hotplug and reload both call `applyPointerDevice`, resolving
  `[[input_device]]` overrides over `[input]` defaults. Do not reapply bare
  global pointer values later. Identity collisions reset those peers to
  defaults and stay ambiguous for their remaining connection lifetimes.
  `tests/input_persistence.py` uses a noninstalled backend fixture; physical
  touchpad/mouse scroll feel and libinput DWT pairing still need manual checks.
  Libinput 1.33 adds Click Lock, tap button mapping (LRN), and tap-and-drag
  finger limits. The wrappers omit unavailable symbols with header checks
  and check the selected device's capabilities before applying the setting.
  Click Lock defaults off; both tap choices inherit the device defaults.
  The same per-device save/reset transaction covers them, including rollback.
  Test with 1.33.1 or later; the fixture also supports older libinput headers.
  Real hardware must qualify holding and releasing a locked button and
  changing tap mappings while the touchpad is active.

* **Text input/IME** (`text_input.zig`, `text_input_v1.zig`): `syncFocus` is the only enter path.
  A v1 field names its seat and surface in `activate`. Its setters work
  without `commit_state`; when supplied, its serial belongs on v1 edits.
  The v2 method's done serial independently rejects stale replies.
  Activation is derived, not event-driven: wlroots only emits
  `enable` on a false→true `current_enabled` transition and leave never
  resets enabled state, so a still-enabled input re-entering a focus
  change yields no transition — `syncFocus` activates the focused,
  enabled v3 endpoint itself when nothing is active, and a client with
  several enabled inputs recovers its most recently enabled one (an
  enable-order stamp; registration order is not activation order) (#339).
  IM grabs replace client delivery only (bindings, hardware keys and
  shell/lock UI win); an IM's own virtual keyboard bypasses its grab.
  While an overlay owns new input, modifier updates and the release of keys
  the grab already received still reach it, and the IM's virtual keyboard
  never counts as a physical modifier source (it only echoes forwarded
  state). Lock/auth reject virtual input. IPC `GetTextInput` never returns
  text. Candidate popups follow the client's committed cursor rectangle:
  wlroots' `active_features` only snapshots the enabling commit, so a
  rectangle sent later (Chromium's order) needs `cursor_rectangle_seen`.
  An IM tears its own virtual keyboard down on deactivate (Fcitx5), and
  wlroots clears the seat keyboard with it: `Keyboard.enter` restores a
  surviving keyboard (physical first, other virtual next, IM echo last)
  instead of dropping the focus change (#339).
* **IMEs in shell fields** (`shell_text_input.zig`): a field the compositor
  draws is the relay's `.shell` endpoint. `sync` derives its owner before each
  press and each frame, so a panel needs no hook; a stored `Field` is only
  compared, never dereferenced. The client behind the start menu gets no
  `leave`, only `deactivate`, and `syncFocus` re-derives it when the panel
  goes. A new panel with text fields adds its cases there and calls `offer`
  in `keyboard/process.zig` after its binding checks. Never add a secret, a
  number editor or a key recorder. Super is never offered. A method repeats
  the keys it holds, so its echo never arms the shell's repeat. Only `edit`
  with committed text changes a field. `Preedit.interrupted` marks one whose
  composition a press ended: `sync` resets the method, and `deliver` refuses
  what it sent before that.
  `tests/shell_ime.py`.
* **Layouts:** layout-zero fallback is for binding lookup only; text uses the
  active XKB state.
* **Input sources** (`input_sources.zig`, `input_sources/`): the config's
  layouts (XKB groups, at most four) plus Fcitx5's methods, read and switched
  over D-Bus, never written. The active group is global: switching sets it on
  every keyboard with the config keymap; a keyboard that switches itself (a
  `grp:` toggle, `layouts.observe`) moves it and the others follow from an
  idle callback, never inside their own modifiers signal. Fcitx has no
  current-method signal: any signal from its unique name re-asks
  `CurrentInputMethod`. The lock types with layouts only (`cycleLayouts`).
  `tests/input_sources.py` uses a fake Fcitx on a private session bus.
* **Shell key repeat:** one `shell_repeat` per keyboard; a new shell target
  needs a `ShellTarget` case, a freeable panel calls `forgetShellTarget`.
  Return, Escape, Tab and modifier chords never repeat.
* **Pointer constraints** (`pointer_constraints.zig`): every client motion
  path calls `clientMotion` then `sync`. Active only with pointer and keyboard
  focus; new compositor input modes go in `motionReachesClient` or
  `candidate`. `sendDeactivated` destroys oneshots synchronously: clear
  `active` first.
* **Pointer warp** (`pointer_warp.zig`, wp_pointer_warp_v1; Wine's
  SetCursorPos): honored only while the target's surface tree has pointer
  focus and `motionReachesClient`, with a seat serial for that client, inside
  the surface; never through a lock, only within a confinement. It skips
  `clientMotion` on purpose (a warp is no relative delta) but runs
  `processCursorMotion`, the frame and `sync` like `warpCursor`.
* **The switcher owns the pointer** while it is up: opening it clears pointer
  focus and shows the arrow (a client's hidden or text cursor would otherwise
  stay, since no motion reaches it), unless a press or grab is in progress.
  User-driven ends go through `Switcher.close`, which refreshes pointer
  focus without changing keyboard focus. Forced teardowns call `cancel` alone.
* **Shortcuts inhibit** gates only the switcher, screenshot shortcuts and
  final dispatch; hardware keys, VT switching, System Monitor and open panels
  still win. System Monitor dismisses transient input owners and revokes the
  focused client's inhibitor; lock/auth and shortcut capture keep priority.
* **Drag dodge** (`drag_dodge.zig`) slides a file manager aside through
  `Toplevel.setDodge`, a presentation-only offset added in
  `applyVisualTransform`. Never fold it into `x`/`y`/`move_x` (it would grow
  the canvas, reach IPC and saved layouts, and outlive the drag). Anything
  that stops showing a window must `clearDodge` it (`detachInput` does).
* **Strip gestures** (`scroll_motion.zig`): on a scrolling workspace a
  three-finger swipe (whatever is under the pointer, unless shortcuts are
  inhibited) and two fingers over empty strip move its view; the world's frame
  tick places the windows. While fingers are down a reveal leaves the view
  alone, so every path that ends a gesture must reach `scroll_motion.end`; a
  finger scroll that goes quiet for 400 ms ends itself, since its stop event
  can be routed elsewhere. Super+Shift+wheel and Super+horizontal wheel step
  columns; plain Super+wheel still cycles workspaces.
* **Canvas gestures** (`gestures.zig`, `zone_gesture.zig`): a three-finger
  swipe pans the Canvas or the Canvas zone where it began, including over
  windowed client surfaces. A fullscreen window suppresses swipes and
  pointer-edge panning on its output (`Output.hasFullscreenWindow`).
  Swipes also respect shortcut inhibitors and grabs, and read
  `[input] canvas_three_finger_pan` (on by default) at swipe begin.
* **Drag tab hover** (`drag_tab_hover.zig`): a pointer drag resting
  `delay_ms` on a tab a client published sends that tab's `select`, as a
  click does, so a drop can land in another tab's view. Deadline-only timer;
  it keeps the window by id and re-checks the drag and tab when it fires.
* **Drag taskbar hover** (`drag_taskbar_hover.zig`): on a scrolling
  workspace, a pointer drag resting `delay_ms` on a taskbar chip scrolls the
  strip to that window (`scroll_tiling.reveal`). View only: no focus (the
  drag's keyboard grab swallows it), and never a workspace switch, restore
  or anything else that would cancel the drag.
* **Touch/tablet** use their own protocol only when
  `directInputReachesClients()`; otherwise they emulate the pointer (send your
  own `pointerNotifyFrame`). Touchscreens resolve a stored `[[input_device]]`
  output first, then backend `output_name`, then the built-in panel or full
  layout. An unavailable explicit target suspends delivery, not idle wake.
  Use live tokens for Settings callbacks and reject ambiguous persistent ids.
  A collision remaps all peers; ambiguity lasts until disconnection.
  `touch.remap()` compares value-only coordinate snapshots (live output id,
  bounds, transform, scale and suspension); unchanged mappings preserve active
  points. Never retain an output pointer across events. Raw touch ids are
  device-scoped; client ids are seat-wide. Settings and IPC share the atomic
  persistence path. `tests/touch_mapping.py` uses a noninstalled fake backend;
  physical touchscreen qualification remains separate.
* **Wheel debounce** (`wheel_debounce.zig`) runs in `cursorAxis`, before
  `processAxis`, on detented `.wheel` events only. IPC `scroll` and
  automation sequences (`virtual.zig`) enter `processAxis` as `.continuous`
  and never reach it, so cover it with unit tests.
* **Lid:** native power policy takes logind’s lid inhibitor and owns lid actions.
  Docked panels leave the layout; undocked panels blank without removing the
  last output. Never also request undocked sleep without the inhibitor.
* **Hyprcursor** (`hypr_cursor.zig`, `src/hyprcursor/`): shell cursors and
  `requestSetShape` try the packed theme, then the Xcursor companion, then the
  default cursor. `cursor_theme` stays the companion for Xwayland, child
  `XCURSOR_THEME` and missing shapes. Animation is one event-loop timer,
  disarmed while the cursor is held, hidden or client-owned. Decode stays off
  pointer motion.
* **IPC `scroll`** sends its `dy` as the Wayland axis value, uninverted:
  positive scrolls down (`ipc/handlers_input.zig`); only real libinput devices
  follow natural scrolling.

* **Strict disable while typing (native KMS only):** independent opt-in
  `[input] strict_disable_while_typing = true` or the native Settings toggle.
  This is additional to libinput DWT, not a replacement or a copy of its
  private keyboard-pairing policy. On the same libinput seat, actual udev
  `ID_INPUT_KEYBOARD=1` devices with non-virtual kernel paths activate it;
  only actual `ID_INPUT_TOUCHPAD=1` physical pointers are filtered (never
  pointing sticks, mice or virtual keyboards). Any held non-modifier
  keyboard key and 500 ms from its release suppress pointer motion, scrolling
  and new button presses. Existing forwarded button releases and scroll stops
  always complete. Suppressed presses stay suppressed through their matching
  release even if the window expires or Settings disables the option.
  No additional timer or idle wake, key log, compositor-wide pointer disable,
  or new synthetic presses. Disconnected devices discard their
  own held-key state and settle previously forwarded pointer sequences.
  Classic wlroots and nested input retain the standard libinput behavior.
  Run `zig build -Dnative-desktop=pixman test-native-strict-dwt` in Debug
  and ReleaseSafe, and build the real KMS native desktop. Physical check:
  enable Strict disable while typing, type ordinary text while brushing or
  clicking the touchpad, hold a non-modifier key longer than 500 ms, release
  and wait 500 ms, and check resumed motion. Check a mouse during typing,
  hold/release a touchpad click across typing, and lift a touchpad scroll
  during typing. Virtual input cannot qualify the physical device policy.

* **Clint relative pointer diagnostics (#855):** set
  `REDIWM_NATIVE_RELATIVE_TRACE=1` in the native compositor's launch
  environment *before login* for one reproduction. From an appropriate
  local VT after logging out of the prior desktop, the equivalent manual
  session launch is
  `REDIWM_NATIVE_RELATIVE_TRACE=1 rediwm-native-session --xwayland-gl --seat-card /dev/dri/card1`
  (use the actual card for that host). Do not start a second compositor
  on the same seat. The ordinary login must inherit the flag from the
  display manager, not from a terminal opened after login. Confirm the
  `clint-relative-trace enabled=1` line in
  `${XDG_STATE_HOME:-$HOME/.local/state}/rediwm-native/session.log`.
  Launch Warframe and briefly reproduce the jumping camera, then exit the
  game. Extract only diagnostic lines:
  `grep -E '^clint-relative(-trace|-summary| )' "${XDG_STATE_HOME:-$HOME/.local/state}/rediwm-native/session.log" > ~/clint-relative-pointer.log`.
  A normal compositor exit includes the final counter summary; capture the
  file before the next login restarts its log. Remove the flag before
  benchmarking or returning to ordinary use. No diagnostic timer is armed.
  The trace has separate detail caps for open/constrained input and wire
  packets, absolute input and client motions, enters/leaves, and constraints.
  Match source and wire by `time_us`; the raw fixed values in wire rows
  have units of 1/256. The `sent` count is the number of relative-pointer
  objects to which the production code sent the event, not a receipt from
  Wine. A zero surface scale means the client never requested fractional
  scale; output scale is reported separately. Surface tokens are anonymous
  compositor map IDs, not app titles. The verified physical touchpad flag
  uses the existing strict-DWT device inventory. The trace records no key
  codes, text, client strings or device names, and skips locked desktop
  input. Detailed logging may affect latency; it is not a performance test.
  A matching source/wire sample does not prove the game processed it.
