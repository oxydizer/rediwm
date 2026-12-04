# Browser media integration and shared playback controls

Status: expanded design, 2026-12-04. Companion to the native volume popup; not a prerequisite for its basic mixer. Browser host implementation is underway; system-wide hardware playback keys are a release requirement. Shared native playback widgets for Files and the volume popup are now in scope.

## Goals

Expose accurate per-tab browser media identity, title, playback state and focus actions to RediWM. Never present a retained stream or stale title as proof of current playback. Keep ordinary audio controls functional without browser integration.

## Upstream and ownership

Evaluate and fork https://github.com/Afesant/zen-mpris-tabs (MIT, as declared in its README). Preserve upstream copyright and license notices, record the imported revision, and review source and dependencies before redistribution. Maintain a separate companion repository and release cycle, provisionally rediwm-browser-integration. Prefer upstream contributions where practical. The companion fork now exists at https://github.com/Mel34/rediwm-browser-integration. Native Zig host checkpoint: `feat/native-zig-host` at `6be30ac`.

The upstream README describes per-tab MPRIS players, Media Session metadata with tab-title fallback, tab focus via Raise, muted autoplay filtering, and a Python/dbus-fast native messaging host. The fork has validated Firefox playback lifecycle and synthetic MPRIS commands; remaining browser compatibility and edge cases still require validation.

## Architecture

Browser extension -> native messaging over stdin/stdout -> unprivileged Zig host -> session D-Bus MPRIS -> RediWM shared media manager -> themed volume popup and hardware playback keys.

Keep libpulse AudioManager as the authority for device and stream volume/mute and signal metering. MPRIS supplies media identity, metadata, playback state and supported transport actions, not proof of physical audibility or a mapping to an individual PulseAudio stream. Never infer a one-to-one mapping from PID, application name or title alone. Group browser media under an application only when identity is sufficiently established; otherwise show separate media sessions. No per-tab volume slider without a verified independent control path.

Use existing RediWM D-Bus infrastructure where appropriate after audit. Discover MPRIS names and subscribe to NameOwnerChanged and PropertiesChanged; fetch initial state and reconcile ownership changes. Track unique bus owners, not just reusable well-known names. Handle invalidated properties, asynchronous replies, disconnects and stale generations. No periodic polling in steady state. Native Firefox MPRIS duplicates extension sessions in live testing. Prefer source suppression only after replacement media-key functionality is verified and the user explicitly opts in. Until then retain native integration; any presentation deduplication must be confidently matched, never hide unrelated players.

## Browser contract

Firefox first; validate Zen and LibreWolf separately. Chromium-family support is a later adapter, not an assumed compatible installation.

Track tab identity, title, Media Session metadata, audibility, mute, navigation and lifecycle events. Distinguish playing, paused, stopped, muted and unknown; playback and audibility are independent. Silent gaps are not necessarily stopped playback. Media titles and tab titles are distinct; prefer media title with explicit fallback. Remove or invalidate stale state on navigation, closure, host loss and browser exit. Multiple profiles, windows and instances must not collide; use per-connection identity and tab IDs. Do not expose private browsing by default. Respect unsupported actions and MPRIS capability flags. Raise focuses the originating tab only.

Audit upstream handling of frames, Web Audio, media elements, Media Session, muted autoplay, background tabs, navigation, browser suspension and crashes. Do not promise universal detection for sites that do not expose reliable state.

## Native host and security

Replace Python host with a small Zig executable if source audit confirms feasibility. Follow browser native messaging framing (length-prefixed UTF-8 JSON), bounded message sizes, strict schema/version validation and bounded session counts. Handle partial reads/writes, EOF, malformed messages and backpressure. Stdout is protocol-only; diagnostics go to stderr without sensitive titles or URLs by default. Own and release D-Bus registrations on session lifecycle; host exit must invalidate all its players. Use a collision-resistant MPRIS name scheme and verify protocol compliance.

Run as the logged-in user, never root. No network access, audio recording, history collection, remote telemetry or arbitrary command execution. Request minimal extension permissions; document any broad site access needed for media instrumentation. Treat page metadata as untrusted text; validate sizes, escape rendering and do not automatically fetch remote artwork. Native host manifest restricts allowed extension IDs; this is not a substitute for validating messages. Review license, dependencies, signing and update provenance.

## Packaging and consent

Proposed optional Arch package: rediwm-browser-integration. Candidate paths (verify against target browser builds):
- /usr/lib/rediwm/browser-media-host
- /usr/share/rediwm/browser/rediwm-media.xpi
- /usr/lib/mozilla/native-messaging-hosts/org.rediwm.media.json

Use a stable extension ID and matching native host manifest. Standard Firefox releases require a suitable Mozilla-signed extension. Investigate signing and distribution before release. Offer explicit opt-in installation through a signed XPI or administrator-selected Firefox ExtensionSettings policy with normal_installed and a local file URL where supported. Do not overwrite existing enterprise policies or silently force-install extensions. System package installation alone does not grant browser permissions. Verify distro-specific manifest paths, policy support and update behavior for each browser; Chromium has different manifests, IDs and distribution restrictions. Uninstall must remove only package-owned files and provide instructions for removing extension/policy without modifying unrelated profile settings. Do not automatically disable browser hardware media keys. Test `media.hardwaremediakeys.enabled=false` only after the replacement path works; verify metadata, playback commands and hardware keys with it disabled, and document rollback.

## RediWM UI

Use shared popup styling, theme tokens, fonts, widgets, glass and output-aware placement. No hardcoded Amber Dusk palette. Display verified playing sessions and distinguish paused/muted/unknown state; retained audio streams may remain controllable but must not be labeled playing. On metadata loss fall back to application identity. Keep native mixer functional with no extension or D-Bus session. The same media manager must serve hardware playback keys. Lock-screen metadata and controls require separate privacy and security review.

## Shared playback controls (Files and volume popup)

The taskbar volume icon opens the combined mixer and media popup. Media cards expose playback state, title/artist, artwork when safely available, capability-aware transport controls and seek position. Selecting a card explicitly selects the hardware-key target; a separate Raise action may focus the originating application or browser tab. Preserve comprehensive audio settings in Control Center and configurable keyboard shortcuts in Settings.

Reuse actual native playback widgets in Files and the volume popup, not merely their appearance. Audit existing Files rendering, hit testing, keyboard interaction, seek gestures, metadata and artwork handling before choosing extraction boundaries.

- Existing src/player/mpris.c exports the native player as MPRIS, and src/files/player_link.c already targets org.mpris.MediaPlayer2.rediwm asynchronously. Preserve the player process, decoder, launch and Files-specific file/track behavior. The native player currently has no queue and advertises CanGoNext/CanGoPrevious=false.
- Extract host-independent playback presentation and interaction components: transport buttons, metadata/artwork, seek slider and time labels. Use existing theme tokens, native widgets, hover/focus behavior and accessibility conventions. Allow compact Files and expanded popup layouts without duplicating control logic.
- Share a transport/state contract with explicit player identity, owner generation, capabilities, playback status, metadata and position. Files remains bound to its own native player; the popup can target any registered player. A Files control must never follow the compositor's global active-player selection.
- Preserve independent process lifecycles. Reuse protocol/state code where appropriate, not a compositor-owned pointer or mandatory IPC dependency. Keep Files functional without the compositor media manager. Do not replace the existing Files transport until equivalent lifecycle and behavior are verified.
- Commands and metadata updates remain asynchronous. Reject stale targets after owner changes, disable unsupported actions, and synchronize all views through authoritative player updates rather than optimistic state alone. Seek gestures must not fight incoming position updates; position animation runs only while visible and needed.
- Keep libpulse volume/mute independent from MPRIS transport. Do not introduce duplicate decoders, playback queues, artwork network fetching or background polling. Preserve Files' existing playback UI behavior and local file actions.

## System-wide media keys (required)

The compositor owns physical key dispatch and player selection; the extension owns browser-tab playback. No extension-level global keyboard interception, playerctl subprocess dependency, or blocking D-Bus calls on the compositor thread.

Initial upstream master search found existing volume/mute defaults in src/config/default.zig, hardware-key tests in tests/hardware_keys.py, playback key symbols in src/files/terminal/engine_keys.c, a native MPRIS player in src/player/mpris.c, and an event-driven single-player link in src/files/player_link.c. A generic compositor playback dispatcher was not found. Audit actual input dispatch, configuration actions, D-Bus connection lifecycle and applicable AGENTS.md files before implementation.

- Add configurable playback actions for PlayPause (usual XF86AudioPlay toggle), Pause, Play where a distinct binding is available, Stop, Next and Previous. Preserve volume/mute and existing shortcut capture, overrides and lock-screen policy. Consume handled key events once; avoid duplicate dispatch and unintended key repeat.
- Maintain one event-driven registry shared by the future media popup and keyboard dispatch. Track owner generations, capabilities, playback state and activity. Use asynchronous bounded commands; never broadcast a transport command to all players.
- Proposed selection policy: explicit user-selected eligible player first; otherwise most recently active playing eligible player, then most recently active paused eligible player, then stopped eligible player. Deterministic tie-breaking; clear stale selections on owner loss. Respect CanControl and action-specific capabilities. Do not silently retarget a command after dispatch failure. No player is a harmless no-op.
- Support native applications and browser tabs through standard MPRIS. Do not infer active playback from window focus or audio stream identity alone. Keep browser-specific duplicate policy outside keyboard handling.
- No new greeter services; locked-session playback policy must be reviewed explicitly before enabling playback keys there. Do not expose private metadata on the lock screen.
- Compositor branch feat/media-controller was created from upstream master; selection policy and unit tests committed at 587de4b (not yet compiled). Reuse the existing native asynchronous Wayland-loop D-Bus client, with its bounded startup authentication distinguished from asynchronous runtime calls. Retain the validated companion checkpoint.

## Implementation checkpoint

Synthetic native-host tests passed: framing and player state, bounded 64 KiB output queue, FIFO and broken pipe, per-bus failure isolation, metadata and commands, malformed input, duplicate identities, EOF, PropertiesChanged and Seeked, browser identification. ReleaseSafe host installed temporarily alongside Python and tested in Firefox 161.0.1: playback/pause, two independent tabs, closure, navigation and browser shutdown all passed; no orphan host or stale player remained. Firefox aggregate MPRIS remained present alongside per-tab players. Live targeted transport/seek, rollback, crash/reconnect, multi-profile, signing and final packaging are not yet validated.

## Delivery phases

1. Audit upstream source, license, permissions, lifecycle and browser compatibility; record revision and findings.
2. Create companion fork and reproducible extension build; validate upstream behavior with Firefox.
3. Implement and test Zig native host and protocol, including multi-profile identity and cleanup.
4. Implement generic RediWM MPRIS discovery and lifecycle manager with fake-bus tests.
5. Implement active-player selection and capability-aware asynchronous command routing.
6. Integrate configurable hardware playback bindings and regression tests.
7. Validate live browser transport and hardware keys before opt-in suppression of native Firefox MPRIS; verify rollback.
8. Audit and extract shared playback widgets and state contract; integrate with Files while preserving its independent lifecycle.
9. Integrate shared media cards into volume popup without coupling audio and media identities.
10. Complete native build/install, signed extension, optional packaging and opt-in install/uninstall on Arch; document supported browsers.
11. Evaluate Chromium adapter independently.

## Acceptance tests

- Two tabs playing simultaneously show correct titles; switching foreground tab does not change playback attribution.
- Pause, resume, stop, seek, mute, navigation and tab closure update state correctly; silence does not automatically imply stop.
- Muted autoplay, background tabs, Web Audio, embedded frames and sites without Media Session are exercised; unsupported state remains unknown.
- Browser crash, host crash, D-Bus restart, extension disable and reconnect remove stale sessions and recover without duplicates.
- Multiple profiles and instances with identical tab IDs remain isolated; private browsing is excluded by default.
- External MPRIS players and native browser MPRIS coexist without false deduplication.
- Physical playback keys dispatch exactly one command to the selected eligible player; exercise native players, two browser tabs, capability changes, no player, owner loss and command failure.
- With native Firefox media integration explicitly disabled, hardware keys and extension metadata/transport still work, only per-tab Firefox players remain, and rollback restores native behavior.
- Verify configurable bindings, repeat handling, shortcut capture, volume/mute regressions, lock policy and greeter isolation; run Debug, ReleaseSafe and applicable integration suites.
- Malformed, oversized and truncated native messages fail safely; no sensitive metadata in default logs.
- No new polling or metering overhead while idle; measure CPU/wakeups and memory against baseline.
- Volume, mute, balance, DSP fade, hardware keys and ordinary mixer work without extension; theme and popup lifecycle regression tests pass.
- Files and volume popup render the same shared controls; play/pause/seek from Files, popup and hardware keys converge on authoritative native-player state.
- Files remains targeted at its native player when a browser tab is selected globally; unsupported Next/Previous are not actionable; owner loss and restart invalidate stale targets.
- Verify Files standalone operation, existing file playback and launch behavior, seek gestures, keyboard/focus interaction, theme changes, popup dismissal and no idle animation wakeups.
- Installation, update and removal preserve unrelated browser policies and settings.

## Open decisions

Record imported upstream revision; complete compositor input/D-Bus audit and select exact client API; confirm player selection and locked-session policy; audit Files widget extraction and shared state/transport boundary; verified browser installation paths and signing; reliable app/session association; paused-session retention policy; Chromium support; performance budgets measured against baseline. Resolve these before claiming feature completeness.
