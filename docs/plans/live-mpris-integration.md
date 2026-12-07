# Live MPRIS integration

Status: planned, 2026-12-04. Branch: `feat/media-controller`.
Companion to [browser media integration and shared playback controls](https://github.com/oxydizer/rediwm/blob/docs/browser-media-integration/docs/plans/browser-media-integration.md).

## Objective and checkpoint

Deliver a reliable event-driven media backend for native applications and individual Firefox media sessions before integrating UI or hardware keys.

At checkpoint 0f87e807, media tests in Debug and ReleaseSafe, full compositor tests, Debug and ReleaseSafe builds, and diff check passed locally (Files: 911 passed, 5 skipped). The live client is scaffolded but not exercised end-to-end; Zig's lazy analysis means passing builds do not prove its function bodies compile or its runtime behavior is correct.

## 1. Discovery and lifecycle

- Exercise the actual client lifecycle in a test harness.
- Connect asynchronously; acknowledge signal subscriptions before enumerating existing players.
- Discover MPRIS names and resolve unique owners.
- Handle appearance, disappearance, owner replacement, stale replies, pending request cleanup and disconnects.
- Avoid polling and unnecessary idle wakeups.

Acceptance: starting or closing a player updates the registry without restarting RediWM.

## 2. Player snapshots

Implement asynchronous GetAll and PropertiesChanged processing. Track identity, playback status, title, artist, album, artwork URI, duration, position, capabilities, activity ordering and explicit selection. Refresh invalidated properties; missing capabilities must fail closed. Use position snapshots and Seeked signals rather than periodic polling.

Acceptance: track changes, pause and resume update the registry correctly.

## 3. Playback command dispatch

Support PlayPause, Play, Pause, Stop, Next, Previous, Seek and SetPosition. Dispatch asynchronously, check capabilities, and target the intended unique owner. Reject stale player tokens and track IDs.

Acceptance: supported commands reach the intended player even with multiple Firefox tabs active.

## 4. Automated regression testing

Use a controlled MPRIS service on an isolated session bus.

| Scenario | Expected result |
| --- | --- |
| Existing player | Discovered at startup |
| New player | Registered automatically |
| Player exits | Removed automatically |
| Owner replaced | Old state discarded |
| Delayed reply | Stale response rejected |
| Malformed metadata | Handled safely |
| Unsupported command | Not dispatched |
| Command timeout | Resources released |
| Bus disconnect | Registry cleared |
| Rapid player churn | No leaks or crashes |
| Idle session | No periodic wakeups |

## 5. Live validation

Provide a temporary diagnostic harness for inspecting state and dispatching commands without the speaker popup. Test Firefox, the browser integration extension and the internal music player. Verify simultaneous playback, tab switching, browser restarts, selection, routing and idle CPU usage.

Keep Firefox native hardware media key support enabled throughout this phase.

## Implementation order

- [x] Selection, registry, protocol and build integration foundation
- [ ] Discovery and lifecycle hardening
- [ ] Player snapshots
- [ ] Playback command dispatch
- [ ] Automated regression validation
- [ ] Live validation
- [ ] Hardware media keys
- [ ] Shared playback widgets
- [ ] Unified speaker popup
- [ ] Files player integration

## Development rules

No new external runtime dependencies, synchronous D-Bus calls on the compositor thread, or polling. Use bounded memory, explicit ownership and regression tests alongside implementation. Defer formatting to the final checkpoint; validate Debug and ReleaseSafe before integration. Preserve local selection changes and the formatting stash until final reconciliation.

The next coding checkpoint is strictly discovery and lifecycle hardening. Do not accumulate unvalidated snapshot or command code before that checkpoint is green.
