# Volume popup — media integration design

Date: 2026-12-07
Branch: `feat/volume-popup-media-controls`
Base: PR #202 documentation head `cd68212ab9eb85fcdeadda11e18fc89cbc01791b`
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
