# Clipboard target ownership

Date: 2026-12-09
Status: Owner-approved architectural decision; implementation and qualification pending.
Related plan: [Filename smart selection](filename-smart-selection.md).

## Decision

Preserve ordinary app-kit clipboard transport and event ordering. Each application must bind a paste request to the editing target that owns the request at initiation. Delivery must not select a new target from the current focus.

Cancel the request if its target loses focus, closes, is replaced, or receives an intervening edit or selection change. Reopening the same field does not restore an invalidated request. Use stable identity and lifecycle evidence, not pointer equality alone. Consume each accepted request once. Apply the same ownership rule to synchronous and asynchronous delivery.

## Verified transport behavior

Static review of the feature branch:

- `src/app_kit/window_clipboard.zig`: paste() cancels the previous receive before starting a new one or returning locally owned data. Failed, oversized and timed-out receives are discarded.
- `src/app_kit/window_keyboard.zig`: keyboard input synchronizes clipboard requests immediately after key delivery.
- `src/app_kit/window.zig`: pointer button handling synchronizes clipboard requests; window destruction cancels its pending receive.
- `src/app_kit/window_loop.zig`: the loop synchronizes requests before polling. Completed ordinary clipboard data is delivered before dispatching newly arrived Wayland input. Delivery is suppressed when the receiving application has a newer unsynchronized request.

These properties support application-level target ownership without an ordinary clipboard transport redesign. They do not establish that application target lifetimes are already correct.

## PRIMARY selection

PRIMARY delivery occurs after pending Wayland input is dispatched. Do not assume the ordinary clipboard ordering guarantee applies to PRIMARY. Verify cancellation, replacement requests and target identity independently. Preserve existing terminal-grid and document selection behavior.

## Implementation scope

1. Text Editor: bind requests to the document tab or Find/Replace field and its current editing lifetime. Reject stale delivery rather than inserting into another field or document.
2. RediTerm: preserve terminal tab targeting; invalidate Find requests across dismissal, reopening and other target changes. Never redirect a rejected Find paste to the PTY.
3. Files and generic UI hosts: inspect existing target ownership and cancellation; correct gaps where established.
4. PDF Viewer and Images: verify existing clipboard capabilities and field lifecycle. Do not add unrelated clipboard features under this decision.

Do not alter protected-input clipboard restrictions, normal selection replacement, IME ownership or unrelated clipboard protocols.

## Qualification

Use deterministic tests for delayed delivery after field changes, tab changes, focus loss, dismissal/reopen, intervening edits and selection changes, and replacement requests. Verify valid paste replaces the intended selection, invalid paste changes neither original nor unrelated targets, and duplicate delivery cannot insert twice. Exercise local and external clipboard paths, and PRIMARY separately where supported. Include native Debug qualification and manual interaction checks before PR; final ReleaseSafe qualification follows.

Static transport inspection is complete for ordinary clipboard. Application ownership implementation, PRIMARY verification and native qualification remain open.
