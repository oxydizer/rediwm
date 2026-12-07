# Media player snapshots — implementation design

Date: 2026-12-06. Branch: `feat/media-controller`. Source baseline: `af85e21a`.
Status: source audit and design only. No new build or runtime qualification.
Companions: [Dispatcher design](media-dispatcher-design.md), [Live MPRIS plan](live-mpris-integration.md), [D-Bus transport](../../src/dbus/README.md).

## Existing baseline

`protocol.zig` shares a decoder between `GetAll` (defaults on missing values) and `PropertiesChanged` (delta against cached state). Current tracked fields are PlaybackStatus, CanControl, CanPlay, CanPause, CanGoNext, and CanGoPrevious. Invalidation fails these closed and requests a coalesced refresh. Unknown fields are skipped. A tracked observation, including the same value, advances a revision when an in-flight snapshot exists; old replies cannot overwrite it. `client.zig` verifies unique sender, registry token and captured revision before accepting GetAll. A unique owner may have multiple well-known names, each with its own token and state.

Do not change the qualified dispatcher, transport observer, capacity limits or discovery logic. The local `src/media/selection.zig` edit is not represented on GitHub: do not overwrite it when reconciling local work. Treat the production snapshot as an owned value with bounded storage; `wire.Reader` strings and object paths are borrowed.

## Data model

Introduce a bounded snapshot representation that can be copied by value without dangling pointers. Use fixed-size UTF-8 string fields with explicit lengths, or fixed-size byte storage with offsets into one inline payload. Keep text validity and byte lengths exact; do not split UTF-8 code points when truncating. Establish explicit per-field bounds for identity, title, album, artist display, track ID and artwork URI. Preserve a bounded artist list or a documented joined display string. Avoid storing [128] large duplicated metadata objects in temporary stack arrays; account for registry size and copy cost before choosing field sizes.

Keep playback and capability fields compatible with `selection.Player`. Safest first increment: add metadata storage in a registry snapshot field, separate from the small by-value selection state. If the protocol returns combined values, avoid blindly copying large metadata through the existing `Registry.target` temporary state array. Every snapshot must be replaceable on GetAll and patchable on PropertiesChanged. Empty values, omitted values and invalidated values have distinct semantics. Omitted capabilities in GetAll fail closed; invalidated capabilities fail closed immediately.

Capture at least:
- Root interface identity (`org.mpris.MediaPlayer2.Identity`) through a separately scoped root-interface GetAll; it is not a Player-interface field. Gate it with the same token/owner/revision principles.
- Player interface: PlaybackStatus (s), Metadata (a{sv}), Position (x), CanControl/CanPlay/CanPause/CanGoNext/CanGoPrevious/CanSeek (b). MPRIS metadata keys include `mpris:trackid` (o), `mpris:length` (x), `mpris:artUrl` (s), `xesam:title` (s), `xesam:album` (s), and `xesam:artist` (as).
- A Seeked signal with signed microsecond position (x), validated against the unique sender and active token.
- `CanSetFullscreen` is on the root interface and should not be confused with playback capabilities. `SetPosition` requires CanSeek and a valid track ID in later command work; no new command dispatch in this checkpoint.

## Decoder contract

The wire reader supports `variant()`, `array(8)` for dictionaries, `array(4)` for strings, `int(i64)`, `objectPath()` and `skip(sig)`. Validate signatures before decoding each tracked field. Parse nested Metadata according to `a{sv}`, skip unknown keys and safely reject malformed known values. Enforce explicit limits before copying borrowed strings. Consider over-limit metadata a skipped or cleared field rather than truncating a URI or object path into an invalid identifier; document how the decoder reports partial metadata. Do not construct URLs or fetch artwork here. Reject malformed durations/positions (negative duration, negative position) or normalize according to a documented policy. Keep durations and positions in signed microseconds at the protocol boundary, and convert to UI units later.

A complete GetAll starts from defaults. A property delta only changes supplied fields. A Metadata replacement clears old metadata before decoding its new dictionary; an invalidation clears stale values immediately and queues one GetAll refresh. Equal observations must still advance freshness if a GetAll is in flight. Unknown properties and unknown nested metadata keys must neither update revisions nor trigger refresh.

For `Seeked`, subscribe without polling. Validate path, interface, member, signature `x`, unique sender, and a nonnegative position. Apply it to every matching live entry owned by that sender, preserving token epochs. If Seeked occurs during an in-flight GetAll, advance freshness so an old reply cannot rewind the observed position; schedule one follow-up refresh only if required by the existing request lifecycle. A track change must reset the cached position rather than showing a prior track's position.

## Risks found in current source

1. The current `GetAll` parser is only for the Player interface; Identity needs an independent root-interface request with token and revision validation. Do not pretend a Player GetAll supplies Identity.
2. `Registry.update` overwrites the full Player state. Extend it carefully so partial signals cannot erase metadata or activity, and so stale reply rejection remains atomic.
3. `propertiesChanged` iterates every alias sharing a sender. Metadata storage must not alias borrowed buffers or shared mutable metadata across those entries.
4. `snapshotReply` discards a reply with mismatched revision and relies on a follow-up. Preserve that behavior. A tracked equal signal must still invalidate an in-flight older snapshot.
5. Adding a large fixed struct to `selection.Player` would increase the existing `Registry.target` 128-element stack copy and every snapshot delta. Prefer separating selection state from metadata.
6. Seeked may arrive with no track ID in the signal. Do not infer a new track or authorize a future SetPosition based solely on Seeked.
7. Missing optional MPRIS properties are normal. Do not reject an entire player because artwork, artist or position is absent.

## Implementation checkpoints

1. Add a small, explicitly bounded metadata value representation and tests for UTF-8 boundaries, limits and copy ownership. Keep the existing selection state small.
2. Extend the common Player-interface decoder with metadata, length, position and CanSeek. Cover GetAll defaults, delta patches, metadata replacement, invalidation, unknown properties, types, and malformed nested dictionaries. Verify bounded memory and no borrowed slices survive dispatch.
3. Integrate metadata state into the registry with stale token/revision rejection, activity preservation, and track-change position reset. Add unit tests before changing the event loop.
4. Subscribe to Seeked and update the position without polling. Add unit and private-bus cases for sender spoofing, owner replacement, delayed GetAll, and multiple aliases.
5. Implement root Identity through a separate coalesced request class/demand scheme that retains fairness and all existing request limits. Alternatively explicitly defer Identity to a separately documented sub-checkpoint; never synthesize it from a bus name.
6. Extend private-bus fixtures with real metadata, changed/invalidation signals and delayed replies. Qualify Debug once the code increment is meaningful, and record the exact tested SHA separately. Defer ReleaseSafe and full production builds until PR preparation.

## Constraints and qualification

Preserve a 256-call transport cap, 8 MiB outbound queue, and 128 players, owner slots, snapshot slots and deferred snapshot tokens. No polling, new threads, external dependencies or master merge. Maintain asynchronous D-Bus calls and event-loop-only state access. Preserve the local `selection.zig` edit and formatting stash. Source review and documentation do not constitute passing tests.
