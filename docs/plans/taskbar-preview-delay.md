# Taskbar preview hover delay

## Objective

Prevent transient chip hover from allocating previews or starting projection. Preserve immediate chip feedback and existing rendering fast paths.

## Policy

- Cold entry: 400 ms continuous hover on the same chip.
- Active preview: switch immediately between eligible chips.
- Leave both chip and preview: dismiss after 100 ms.
- Natural dismissal: retain a 300 ms warm interval, independent of closing animation duration.
- Explicit dismissal or invalidation: clear pending and warm state.
- Same-target motion does not restart a deadline.

## Ownership

One server-owned controller and reusable opening timer. Keep the existing preview-owned dismissal timer. Pending requests identify the window by stable ID and the output by lifetime-validated identity. Resolve the current window, output, chip and pointer hit again before opening. Use real monotonic time, not the animation clock. Timer failure must not open a preview early. No allocation or frame scheduling solely for pending hover.

## Batch 1

Implement a pure timing policy with injected time and deterministic tests. Integrate the server-owned opening timer and existing preview show/dismiss lifecycle.

## Batch 2

Audit and complete cancellation at pointer leave, chip removal, output teardown, taskbar relocation, press/drag, lock, fullscreen, switcher, Start menu, settings changes and shutdown. Cover explicit dismissal and cross-output transitions. Add integration regressions and update documentation.

## Qualification

Batch native Debug qualification after both batches. Test cold boundary, same-target motion, target replacement, warm boundary, natural and explicit dismissal, zero-duration projection, stale target rejection, output removal, horizontal and vertical bars, and multi-output switching. Preserve existing renderer, thumbnail bindings, shaders and configuration schema. Do not merge master without owner approval.
