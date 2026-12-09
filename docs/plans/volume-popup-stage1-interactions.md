# Volume popup — Stage 1 playback presentation and interaction hardening

Date: 2026-12-07
Branch: `fix/media-popup-interactions`
Base: `master` at `4dbf7addaa2deffc6f483158417787e33c150f4b`
Status: source audit complete; implementation pending.
Parent design: `docs/plans/volume-popup-media-integration.md`
Merged baseline: PR #206 (head `583dfcea`, merged in `4dbf7add`).

## Current-master audit

- `src/volume_popup.zig`: `Popup.tick` calls `updateMediaProgress`, whose boolean contributes to the frame-continuation return. While a playing track has an estimable, non-terminal position, this requests continuous output frames. Position estimation is local, so no D-Bus polling is needed; move refreshes to a bounded Wayland event-loop timer that requests a frame only on a visible, changed value. Reuse `wl.EventLoop.addTimer` / `timerUpdate` / `remove` patterns already in `src/startup_warmup.zig` and `src/osd.zig`.
- The media area has six rows: divider, selector, primary title, secondary artist/album, transport buttons and the full-width slider. There is no elapsed/total time display. The 178-logical-unit expansion and 170-unit media container must be re-budgeted before adding a time row.
- The slider is constructed as an ordinary enabled slider even if `Player.canSetPosition()` is false. `Tree.syncMedia` computes zero when capture fails, but does not disable the slider. The pointer-down path captures an optional `SeekTarget` and release only sends a gesture seek when captured; keyboard and wheel paths use `mediaSeekChanged` and must also respect disabled capability.
- `media/presentation.zig` owns bounded metadata and estimates microsecond positions from accepted samples, playback rate and time; `SeekTarget` fences owner token, track identifier and duration. Preserve this and add tests for pause/resume, external reposition, track replacement and invalid timestamps/rates rather than reopening backend semantics without evidence.
- `Popup.syncMedia` deliberately freezes registry presentation during pointer-down and open selector interaction. `Popup.rebuild` resets the dispatcher and seek authorization; it restores select focus but cannot preserve an active slider gesture. Deferred changes should be applied after gesture completion, with fail-closed validation against the live registry at command submission.
- `Tree.syncMedia` overwrites the slider from the most recent raw `position_us` rather than the locally estimated position; `Popup.updateMediaProgress` corrects it after sync. Keep value/time painting consistent under state changes without causing layout measurement every timer tick.
- `Tree.syncMedia` assigns up to 512 bytes of title and artist to fixed-height text rows. Investigate the actual UI clipping/wrapping semantics and establish bounded one-line presentation without introducing per-tick allocations.
- The popup is owned by an output; close destroys it immediately, while projector retirement owns only the visual nodes. A popup-owned timer must be removed before freeing popup memory, and never call into a retired popup. No timer while the popup is closed.

## Narrow implementation sequence

1. Add pure presentation functions for elapsed time, total time and displayable progress. Define unknown-duration semantics (e.g. em dash), clamping and a stable `m:ss` / `h:mm:ss` format. Cover negative, overflow, paused and unknown cases with unit tests.
2. Wire one compact time row beneath the full-width seek slider, respecting the existing popup sizing and small-output scaling. Disable seeking and slider keyboard/wheel activation if `canSetPosition` is false; leave a readable, non-interactive progress indication when position/duration is incomplete.
3. Replace playback-driven continuous-frame return with an event-loop timer active only for an open, playing, estimable player. Choose a bounded cadence (initial target 250 ms, adjusted only after inspection/testing), and request a frame only when display value actually changes. Re-arm on media notifications, player change or popup creation; disarm on pause, stop, loss, drag/menu freeze and close. Timer errors must degrade to static progress safely; never poll D-Bus for animation.
4. Make pointer, scroll and keyboard gestures consistent. Keep a gesture's captured `SeekTarget` until release and validate against a *current* registry entry before sending. Preserve input focus and selection during benign refreshes; defer disruptive rebuilds until after an interaction ends.
5. Add regression coverage for ownership loss/replacement during drag, missing seek capability, pause/resume, discontinuous external seek, selector state, unknown duration, timer teardown and stable mixer controls. Batch Debug tests only: `zig build test-media --summary all`, focused UI/compositor targets, then `zig build`. ReleaseSafe at PR qualification.

## Explicit non-goals

No album artwork, browser-specific integration, Amber Dusk layout redesign, backend rearchitecture, D-Bus playback polling, or general image service. The audio mixer and laser projection lifecycle remain unchanged except where necessary to keep popup placement and presentation correct.

## Acceptance criteria

Playing progress updates without continuous compositor frames; elapsed/total times display correctly; unknown or non-seekable tracks are informative but cannot submit seeks; no seek can retarget a replacement player or track; pointer gestures and open selectors survive ordinary backend notifications; closure leaves no live popup timer or callback; audio mixer, placement, theme and laser behavior are retained.

## PR boundary

Target an independently mergeable interaction/timing PR from `fix/media-popup-interactions`. Follow with separate artwork, browser-session and visual-refinement PRs.
