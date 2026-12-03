# Browser media integration

Status: proposed, design only. Companion to the native volume popup; not a prerequisite for its basic mixer.

## Goals

Expose accurate per-tab browser media identity, title, playback state and focus actions to RediWM. Never present a retained stream or stale title as proof of current playback. Keep ordinary audio controls functional without browser integration.

## Upstream and ownership

Evaluate and fork https://github.com/Afesant/zen-mpris-tabs (MIT, as declared in its README). Preserve upstream copyright and license notices, record the imported revision, and review source and dependencies before redistribution. Maintain a separate companion repository and release cycle, provisionally rediwm-browser-integration. Prefer upstream contributions where practical. No fork or implementation is created by this plan.

The upstream README describes per-tab MPRIS players, Media Session metadata with tab-title fallback, tab focus via Raise, muted autoplay filtering, and a Python/dbus-fast native messaging host. These are claims to validate, not verified behavior.

## Architecture

Browser extension -> native messaging over stdin/stdout -> unprivileged Zig host -> session D-Bus MPRIS -> RediWM media manager -> themed volume popup.

Keep libpulse AudioManager as the authority for device and stream volume/mute and signal metering. MPRIS supplies media identity, metadata, playback state and supported transport actions, not proof of physical audibility or a mapping to an individual PulseAudio stream. Never infer a one-to-one mapping from PID, application name or title alone. Group browser media under an application only when identity is sufficiently established; otherwise show separate media sessions. No per-tab volume slider without a verified independent control path.

Use existing RediWM D-Bus infrastructure where appropriate after audit. Discover MPRIS names and subscribe to NameOwnerChanged and PropertiesChanged; fetch initial state and reconcile ownership changes. Track unique bus owners, not just reusable well-known names. Handle invalidated properties, asynchronous replies, disconnects and stale generations. No periodic polling in steady state. Native browser MPRIS may duplicate extension sessions: suppress only when confidently matched, never hide unrelated players.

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

Use a stable extension ID and matching native host manifest. Standard Firefox releases require a suitable Mozilla-signed extension. Investigate signing and distribution before release. Offer explicit opt-in installation through a signed XPI or administrator-selected Firefox ExtensionSettings policy with normal_installed and a local file URL where supported. Do not overwrite existing enterprise policies or silently force-install extensions. System package installation alone does not grant browser permissions. Verify distro-specific manifest paths, policy support and update behavior for each browser; Chromium has different manifests, IDs and distribution restrictions. Uninstall must remove only package-owned files and provide instructions for removing extension/policy without modifying unrelated profile settings. Do not automatically disable browser hardware media keys.

## RediWM UI

Use shared popup styling, theme tokens, fonts, widgets, glass and output-aware placement. No hardcoded Amber Dusk palette. Display verified playing sessions and distinguish paused/muted/unknown state; retained audio streams may remain controllable but must not be labeled playing. On metadata loss fall back to application identity. Keep native mixer functional with no extension or D-Bus session. Media manager may later serve hardware media keys and lock screen, subject to separate design and privacy review.

## Delivery phases

1. Audit upstream source, license, permissions, lifecycle and browser compatibility; record revision and findings.
2. Create companion fork and reproducible extension build; validate upstream behavior with Firefox.
3. Implement and test Zig native host and protocol, including multi-profile identity and cleanup.
4. Implement generic RediWM MPRIS discovery and lifecycle manager with fake-bus tests.
5. Integrate media rows into volume popup without coupling audio and media identities.
6. Validate signed extension, optional packaging and opt-in install/uninstall on Arch; document supported browsers.
7. Evaluate Chromium adapter independently.

## Acceptance tests

- Two tabs playing simultaneously show correct titles; switching foreground tab does not change playback attribution.
- Pause, resume, stop, seek, mute, navigation and tab closure update state correctly; silence does not automatically imply stop.
- Muted autoplay, background tabs, Web Audio, embedded frames and sites without Media Session are exercised; unsupported state remains unknown.
- Browser crash, host crash, D-Bus restart, extension disable and reconnect remove stale sessions and recover without duplicates.
- Multiple profiles and instances with identical tab IDs remain isolated; private browsing is excluded by default.
- External MPRIS players and native browser MPRIS coexist without false deduplication.
- Malformed, oversized and truncated native messages fail safely; no sensitive metadata in default logs.
- No new polling or metering overhead while idle; measure CPU/wakeups and memory against baseline.
- Volume, mute, balance, DSP fade, hardware keys and ordinary mixer work without extension; theme and popup lifecycle regression tests pass.
- Installation, update and removal preserve unrelated browser policies and settings.

## Open decisions

Upstream source audit and pinned revision; exact host implementation and D-Bus API; verified browser installation paths and signing; reliable app/session association; paused-session retention policy; Chromium support; performance budgets measured against baseline. Resolve these before claiming feature completeness.
