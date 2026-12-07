# Media controller compositor integration

Date: 2026-12-06
Branch: `feat/media-controller`
Qualified backend checkpoint: `498f8c06dc3495493d35b4a68aaed4f7b7946df2`
Status: planned; implementation and integration qualification pending.

Companion documents: [Live MPRIS integration](live-mpris-integration.md), [Media dispatcher design](media-dispatcher-design.md), [Media player snapshots](media-player-snapshots.md).

## Objective

Integrate the qualified MPRIS backend into the compositor without blocking its event loop or changing existing volume controls and keyboard shortcut precedence. Complete hardware playback-key support before the volume popup.

## Stage 1 — Asynchronous D-Bus transport

- [ ] Introduce an event-driven connection and authentication state machine. Advance through socket connection, AUTH EXTERNAL write, authentication response, BEGIN write, authenticated connection and asynchronous Hello.
- [ ] Preserve the synchronous API and semantics for existing D-Bus consumers.
- [ ] Handle partial reads and writes, socket errors, supported address fallback and bounded authentication deadlines.
- [ ] Make cancellation safe at every state. Transfer socket ownership exactly once and remove temporary event sources on completion or failure.
- [ ] Test delayed and fragmented authentication, timeout, cancellation, fallback and resource cleanup.

Acceptance: a slow or unresponsive session bus cannot stall the compositor. No polling, background threads or new runtime dependencies.

## Stage 2 — Media client lifecycle

- [ ] Adapt the media client to accept an asynchronously authenticated connection without changing qualified discovery and command semantics.
- [ ] Establish explicit startup, ready, disconnected and stopped states.
- [ ] Implement bounded, event-driven reconnection without a busy loop.
- [ ] Preserve ownership-token uniqueness across connection epochs; clear stale player state on disconnect.
- [ ] Prevent callbacks from accessing destroyed state. Do not queue playback commands while disconnected or retry commands automatically.
- [ ] Test disconnect, recovery, token uniqueness and shutdown.

Acceptance: the client survives session-bus failure and recovery without stale state, resource leaks or blocking.

## Stage 3 — Compositor ownership

- [ ] Inspect initialization, event-loop ownership, build dependencies and teardown before choosing the integration location.
- [ ] Establish compositor ownership of the media client. Keep the client optional at runtime.
- [ ] Cancel startup and reconnect sources and complete outstanding commands before freeing their contexts.
- [ ] Test startup and shutdown with a working, missing and unresponsive session bus.

Acceptance: media availability does not determine whether RediWM can start or shut down normally.

## Stage 4 — Hardware playback keys

Inspect existing keyboard dispatch, shortcut configuration and audio controls before implementation. Reuse the existing dispatcher and the qualified command backend with automatic eligible-player selection (null token).

Proposed mappings, subject to source verification:

| Key symbol | MPRIS action |
| --- | --- |
| XF86AudioPlay | PlayPause |
| XF86AudioPause | Pause |
| XF86AudioStop | Stop |
| XF86AudioNext | Next |
| XF86AudioPrev | Previous |

- [ ] Preserve volume-up, volume-down, mute, ordinary keyboard input and configurable shortcut precedence.
- [ ] Suppress unintended release and repeat dispatch; preserve normal handling of other keys.
- [ ] Handle absent players, unavailable buses and command saturation safely.
- [ ] Use completion contexts that remain valid through shutdown.
- [ ] Add routing and lifecycle regression tests.

Acceptance: each intended key press submits at most one command to an eligible player.

## Stage 5 — Regression qualification

| Scenario | Expected result |
| --- | --- |
| Delayed authentication | Event loop remains responsive |
| Fragmented authentication | Connection succeeds |
| Authentication timeout | Resources released |
| Shutdown during authentication | Safe cancellation |
| Address fallback | Next supported address attempted |
| Bus disconnect | Player state cleared |
| Bus recovery | Discovery resumes |
| Owner-token reuse | Prevented |
| Repeated playback key | No duplicate command |
| No eligible player | Safe no-op |
| Command saturation | Safe rejection |
| Volume keys | Existing behavior preserved |

## Stage 6 — Integration checkpoint

- [ ] Run branch diff validation, Debug media tests, private-bus tests, relevant compositor Debug tests and compositor build.
- [ ] Record exact tested commit hashes separately from unqualified implementation commits.
- [ ] Defer ReleaseSafe and full release qualification until PR preparation.

Use targeted fetches for the feature branch because multiple worktrees are active:

```sh
cd ~/Projects/rediwm-media-controller
git fetch --no-tags origin refs/heads/feat/media-controller
git merge --ff-only FETCH_HEAD
git diff --check origin/master...HEAD
zig build test-media --summary all
zig build test-media-bus --summary all
```

Determine additional compositor targets from the build configuration. Do not request a pull for inspection or documentation alone during implementation.

## Subsequent work

After the integration checkpoint passes, implement volume popup controls using explicit ownership tokens. A stale popup action must never fall back to another player. Inspect layout before choosing presentation details. Do not add network artwork fetching or unbounded allocations.

Complete final hardening, real application interoperability and release qualification before PR preparation.

## Development rules

Work directly on the designated feature branch. Inspect actual source and dependencies before edits. Commit meaningful implementation increments. Preserve local changes to src/media/selection.zig and the existing formatting stash. Provide shell commands without subshells, brace blocks or set -e. Do not merge into master without explicit authorization.

Implementation order: asynchronous transport, media lifecycle and reconnection, compositor ownership, hardware keys, integration qualification, volume popup. Exact interfaces, ownership location and key mappings remain subject to source inspection. This document is a plan, not evidence of implementation or test success.
