# Codex Handoff — Native Taskbar Volume Control Popup

**Repository:** `oxydizer/rediwm`  
**Branch:** `feat/volume-control-popup`  
**Base:** `master`  
**Task:** Implement the user-facing volume mixer popup shown in the accompanying reference screenshot.  
**Parallel work:** The coordinating ChatGPT context continues media-controller work (MPRIS and browser media integration) separately on `feat/media-controller`.

## 1. Goal and ownership

Deliver a usable, native RediWM volume-control popup opened from the taskbar volume tray item. This is the standalone volume-control deliverable; it must not wait for MPRIS or browser integration.

Codex owns this popup implementation on this branch. The parallel media-controller work remains owned by the other context. Do not modify `src/media/*`, MPRIS discovery/playback, browser identification, or media-card integration as part of this task.

Keep the integration boundary narrow. New popup implementation should live in dedicated files (suggested `src/volume_popup.zig` and/or `src/volume_popup/*`). Touch shared `Taskbar.zig`, `Output.zig`, and pointer/event routing only for the minimum lifecycle, anchor, and activation hooks required. Avoid changing media-controller-owned files.

## 2. Reference and visual direction

Use the user-provided screenshot (Gemini mockup) as the visual and interaction reference:
- Compact dark floating panel anchored above the taskbar volume icon, with a small bottom caret pointing at the icon.
- Header: “Volume” and a compact playback/source count/status.
- Output section: output device selector, mute button, horizontal volume slider and percentage.
- Input section: input device selector, mute button, horizontal gain slider and percentage.
- Applications section: scrollable active playback-stream list. Each row has an app icon, app name, optional stream/media subtitle, per-stream mute control and volume slider.
- Footer: Audio Settings action and master output mute/unmute action.
- Empty state when no playback streams exist.

The screenshot was captured with Amber Dusk styling. Its hex colors are illustrative only and MUST NOT be copied into implementation constants.

## 3. Theme and widget requirements

**No hardcoded theme colors.** Resolve every visual state from the active RediWM theme/palette: popup surface, border, dividers, primary/secondary text, accent, slider rail/fill/thumb, hover/pressed states, muted/disabled states, dropdown surfaces and selected rows. The popup must look correct under all installed themes, including light themes and themes with non-amber accents.

Before implementing controls, inspect and reuse existing RediWM primitives:
- Shared popup surface/background/caret/glass helpers in `src/popup_style.zig`.
- Shared UI slider widget/painting and pointer semantics in `src/ui/widgets/slider.zig` and related widget layout/paint/input code.
- Existing dropdown/listbox, button, icon, typography and scrollbar widgets.
- Existing popup lifecycle/interaction patterns in Transfers, Wi-Fi, Calendar and Battery popups.

Reuse existing widgets wherever they fit. Do not build a parallel widget toolkit or copy a web-style design system into Zig. If a needed behavior is not supported by an existing widget, extend the shared widget in a backward-compatible way only when that is genuinely reusable; otherwise keep a small popup-local adapter.

The taskbar popup should follow established RediWM geometry, scale handling, popup anchoring, glass behavior, animation, focus, dismissal, and output lifecycle conventions. Do not hardcode screenshot pixel coordinates; derive position and size from the active output scale, popup dimensions, taskbar item box, and existing popup placement helpers.

## 4. Existing audio backend — use it, do not replace it

The existing backend is `src/audio/pipewire.zig` (libpulse client API, works with PipeWire's PulseAudio compatibility server). It already exposes the core state and operations needed by this popup.

Data structures:
- `SinkInfo`: `index`, `name`, `description`, `volume`, `balance`, `muted`, `is_default`, `channels`, etc.
- `SourceInfo`: `index`, `name`, `description`, `volume`, `muted`, `is_default`, `channels`.
- `SinkInputInfo`: `index`, `name` (application name), `app_id`, `pid`, `volume`, `muted`, `sink_index`, `channels`.

Existing `AudioManager` methods include:
- `lock()` / `unlock()`, `connected()`, `generation` (atomic change counter).
- `refreshSinks()`, `refreshSources()`, `refreshSinkInputs()`.
- `getMasterVolume()`, `isMasterMuted()`, `setMasterVolume()`, `toggleMasterMute()`.
- `getInputVolume()`, `isInputMuted()`, `setInputVolume()`, `toggleInputMute()`.
- `setSinkInputVolume(index, volume)`, `setSinkInputMute(index, muted)`.
- `setDefaultSink(name)`, `setDefaultSource(name)`.

Device lists and their strings are owned/mutated by AudioManager under its PulseAudio threaded-mainloop lock. Any UI snapshot must be copied while holding `lock()`; do not retain pointers/slices into `sinks`, `sources`, or `sink_inputs` after unlocking. Use the manager's generation/wakeup path for updates; do not poll the audio server or block the compositor event loop.

The taskbar already has volume tray integration, cached master-volume/mute state and volume-scroll support. Inspect current `Taskbar.zig`, `src/taskbar/pointer.zig`, `src/taskbar/layout.zig`, `Output.zig`, and `Server.zig` before adding hooks. Do not duplicate existing taskbar volume behavior.

If an operation needed for this popup is genuinely missing from AudioManager, add the smallest safe API and tests in `src/audio/pipewire.zig`. Do not refactor the backend wholesale.

## 5. Functional scope

### Required for this PR
1. Clicking the taskbar volume item toggles the popup, anchored to the actual volume item box.
2. Master output:
   - Select among available sinks; clearly indicate the default.
   - Change the default sink using `setDefaultSink`.
   - Adjust default output volume from 0–100%.
   - Toggle output mute.
   - Slider interaction above zero should unmute if needed (preserve the existing backend's mute/fade semantics).
3. Input:
   - Select among available sources; clearly indicate the default.
   - Change the default source using `setDefaultSource`.
   - Adjust input volume from 0–100%.
   - Toggle microphone mute.
4. Applications:
   - Show active `sink_inputs` with app name, app ID/icon where available, volume and mute state.
   - Per-stream volume and mute use the sink-input index, not PID (one app may own multiple streams and PID may be missing/non-unique).
   - Handle streams appearing/disappearing and device/server reconnection without stale references or crashes.
   - Provide a clear empty state.
   - Media title/subtitle may be shown if already available from a stable existing source, but MPRIS/browser metadata is explicitly not a dependency. Do not add media discovery here.
5. Footer:
   - “Audio Settings” launches the existing sound/audio settings destination if one exists; inspect and reuse it. If there is no established destination, do not invent a command or silently launch an unrelated app; report the gap.
   - Master mute/unmute action.
6. Dynamic taskbar volume icon/state remains consistent with master mute/volume.
7. Correct popup dismissal and interaction priority:
   - Escape closes an open device dropdown first; a subsequent Escape closes the popup.
   - Outside click closes dropdown first when open, otherwise closes popup (unless existing popup conventions dictate a single outside-click close of the entire surface; document and test the chosen behavior).
   - Clicking/dragging inside controls must not trigger outside dismissal.
   - Popup closes safely on output destruction, taskbar item removal/hidden state, compositor shutdown, and relayout invalidation.
8. Keyboard accessibility for sliders and dropdowns; preserve shared widget conventions. Mouse wheel over sliders may adjust volume, with Shift for fine adjustment if compatible with existing widget input handling.

### Explicitly deferred
- Live microphone/input-level meter and live output activity visualization. The current AudioManager does not expose a level-meter stream; do not invent a polling meter or add a real-time audio capture path for this PR.
- MPRIS player cards, transport controls, browser source identification, media metadata/artwork, playback position.
- Per-app source title from browser/MPRIS unless it is already available without introducing a dependency.
- New audio effects/equalizer controls.

## 6. State, threading and lifecycle safety

- All PulseAudio list access and copying must respect the AudioManager lock contract.
- Never call a blocking refresh/query from the compositor event loop if it can wait for PulseAudio callbacks. Use the already-published state and generation/wakeup mechanism; inspect the existing caller patterns.
- Keep UI state on the compositor thread. AudioManager calls are the only path for backend mutations.
- Do not hold pointers to list elements across refreshes. Identify streams by current sink-input index and reconcile rows after each generation change.
- Be defensive when the audio server is disconnected or has no devices: show a coherent unavailable state, disable impossible controls, and recover when the manager reconnects.
- Treat string ownership and allocation failure explicitly. Bound/cap copied display data consistently with neighboring popups; no leaks on popup refresh/close.
- Multiple outputs: follow existing per-output popup ownership patterns and ensure only the correct output owns/anchors the surface.

## 7. Suggested implementation sequence

1. Audit existing popup implementations and widget input/paint paths; write down the reusable components and any true gaps before coding.
2. Add a popup state/lifecycle following existing popup conventions; wire open/close/toggle to the taskbar volume item.
3. Implement a safe audio snapshot/reconciliation layer (owned strings and stable IDs) driven by generation/wakeup.
4. Implement output and input device selection, volume and mute controls.
5. Implement active sink-input rows and per-stream controls.
6. Implement theme-native visual styling, empty/disconnected states, scrolling and dismissal.
7. Add focused unit/integration tests for snapshot ownership, list reconciliation, slider mapping, device changes, stream churn, mute/unmute, dismissal, and lifecycle.
8. Run targeted tests, full tests, ReleaseSafe tests, production builds, and `git diff --check`. Do not report success unless commands actually ran and completed successfully.

## 8. Acceptance criteria

- The volume tray icon opens a polished popup visually consistent with sibling RediWM popups.
- All colors and interaction states adapt to the active theme; no Amber Dusk-specific constants.
- Existing shared widgets are reused wherever possible; no duplicate widget framework.
- Output/input device selection, volume and mute work against the existing AudioManager.
- Active application streams can be independently muted and adjusted.
- UI remains correct across stream/device churn, PulseAudio/PipeWire reconnects, missing audio server, output changes and popup teardown.
- No compositor-thread blocking, stale pointers, leaks, use-after-free or accidental changes to MPRIS/browser integration.
- Tests and both Debug/ReleaseSafe production builds pass.

## 9. Coordination note

The coordinating context is continuing the other half of volume/media work on `feat/media-controller`: MPRIS player discovery, playback state/control, and browser media integration. Keep this PR independent. Once the popup's application rows and lifecycle are in place, coordinate a small integration point rather than importing MPRIS work into this branch. The two branches should be independently reviewable and mergeable.
