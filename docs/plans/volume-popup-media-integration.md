# Volume popup — media integration design

Date: 2026-12-07
Branch: `feat/volume-popup-media-integration`
Base: master `594a7a836b8073872bc44c471a4808a391711e12` after PR #203
Status: source audit and integration contract, not implemented or qualified.

## Source baseline and separation

Backend: `src/media/{client,lifecycle,registry,selection,snapshot}.zig`, owned by `Server.media_lifecycle`. Existing `Client.on_change` provides a synchronous registry callback; `Server.initMedia` currently passes null callbacks. Registry state is owned by the media event loop. `Client.command(?u64,...)` accepts an explicit ownership token and `set_position` fences the track identifier. Hardware keys alone use automatic selection.

Popup: `src/volume_popup.zig` already owns a theme-backed widget tree, audio snapshot, dispatcher, dirty/layout flags, positioning and animation; it calls `syncAudio()` on tick. Volume and input sliders, per-app streams, mute, and audio settings must survive unchanged. `src/control_center/sections/sound.zig` already calls shared `layout.volumeIcon`; do not hardcode icon variants. Review `feat/volume-control-popup` before merging layout changes.

## Data and notification contract

Create an allocation-bounded owned presentation copy, not borrowed registry entries: owner token, identity, track title, artist, album, position and duration in microseconds, playback/capability flags, selected player, track ID and optional artwork URI. It must be safe across event-loop iterations and bounded for 128 players. Prefer a small presentation subset/visible-list mechanism rather than copying every full metadata object every frame.

On backend change, the compositor should mark the open volume popup dirty or refresh an owned projection, avoiding callback reentrancy or rendering during dispatch. Coalesce notifications. Keep snapshot acquisition on the same event-loop thread. Do not introduce continuous media polling. Position interpolation, if added, operates only while the popup is visible and is reconciled on track replacement, pause, seek and removal.

Popup actions target the displayed explicit token; a vanished or replaced token fails closed, never selects another player. Seek requires the displayed track ID and must not target a replacement track. Player selection remains an explicit backend selection operation. No optimistic playback state.

## Layout and phases

1. Owned presentation API and change delivery.
2. Theme-token layout using existing widget primitives, with a collapsible/hidden media area when no eligible players exist. Preserve all audio rows, scale, focus, popup placement and dismissal.
3. Playback controls, explicit player selector, seek and capability gating.
4. Coalesced live updates and visible-only position animation.
5. Separate asynchronous, bounded artwork decoding; no network requests in initial artwork increment.
6. Native MPRIS browser session interoperability with `Mel34/rediwm-browser-integration` and no Firefox-specific backend assumptions.
7. UI tests for player churn, stale actions, missing/large metadata, reconnect, popup teardown, theme/scaling and all existing volume controls.

Use incremental Debug tests and postpone ReleaseSafe until PR qualification. Do not merge to master or modify PR #202 without owner approval. Coordinate backend hardening before final UI qualification.

## Stage 0 source audit (2026-12-07)

The current `src/volume_popup.zig` has a 388×460 fixed viewport. The popup owns the UI tree and audio snapshot; its tick path refreshes audio. Its 13 tree parts are always present, and Applications scrolls within the remaining height. The rebuild path resets the dispatcher and restores select focus. Adding media controls must preserve audio streams, devices, mute, footer, theme scaling and focus. It also needs an explicit height/scroll policy: appending another fixed-height section would crowd the existing controls.

`Server.initMedia` currently passes null lifecycle change callbacks. `Lifecycle.changed` is already invoked on the Wayland loop; `Client.playerRegistry()` returns a borrowed pointer whose lifetime ends with the client. Reconnect preserves token serial, but `Lifecycle.active()` may return null temporarily. Do not retain registry pointers or render from within D-Bus dispatch. Clear stale presentation when the active client disappears.

`Registry` owns at most 128 entries, containing bounded text and retry state. Metadata limits include 512-byte title/artist/album, 1024-byte track ID and 2048-byte artwork URI. Copy a small owned presentation of the visible player, not whole entries or the 128-player registry each frame. Preserve the owner token, name/identity, playback capabilities, track ID, duration, position and metadata. Missing capability evidence disables controls.

`Client.command(token, action, context, completion)` can complete after popup closure. Its completion context must remain alive independently of the popup. UI actions must always provide an explicit token; null is for hardware automatic selection. An accepted D-Bus command is not proof of changed playback state: wait for registry evidence. Absolute seek supplies the copied track ID and lets the client reject replaced tracks.

### Implementation seam

1. Introduce allocation-free `media/presentation.zig` with copied player data and bounded visible-player view. Pure tests cover owned strings, token replacement, missing metadata and track identity.
2. Wire lifecycle change callbacks to a server-owned generation/dirty marker. Refresh the popup from tick; handle disconnect and teardown without dangling contexts.
3. Integrate a theme-token media section and a defensible viewport policy. Rebuild for topology, sync for ordinary state; preserve focus and audio slider dragging.
4. Wire explicit-token transport commands, capability gates and track-fenced seek. Keep callbacks independent of popup lifetime.
5. Defer separate artwork decoding and browser session specifics until core controls work.

### Qualification

Batch Debug tests after implementation increments: `zig build test-media --summary all`, focused UI and compositor tests. Defer ReleaseSafe until PR gate. Add churn, metadata bounds, track replacement, disconnect/reconnect, popup teardown, theme/scaling and audio interaction tests.

## Implementation checkpoint — initial popup transport (2026-12-07)

Source increments through `da93d7b3` are committed to the clean branch. Stage 1's owned view passed `zig build test-media` before the UI changes; the new UI wiring and transport controls are **not yet built or qualified**.

The implementation exports the small owned presentation from the shared media module, ranks playable sessions by explicit selection/playback/activity, and drops replaced owners. Server-owned lifecycle callbacks increment a generation and schedule repaint; popup tick consumes the latest generation. The callback never retains the borrowed registry, and command completion never retains the popup.

An optional theme-based Now Playing section sits after the existing audio footer. It expands the popup by 130 logical units only when a presentable MPRIS player exists; without a player the original widget slice and 460-unit height are unchanged. Previous, play/pause and next use explicit owner tokens and capability gates. No seek bar, player selector, artwork, or browser-specific identity is implemented yet.

Before further interaction work, run Debug `zig build test-media --summary all`, `zig build --summary all`, and `zig build test --summary all`. Investigate any compile or UI regressions before proceeding. No ReleaseSafe qualification until PR gate.
