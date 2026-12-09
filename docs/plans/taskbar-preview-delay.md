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

Opening requests use a compositor-lifetime output ID that is allocated anew when a connector returns. The opening timer is removed before input and output teardown. Natural dismissal records the source chip so its warm interval can be invalidated even after the closing animation releases the preview.

Run `zig build -Doptimize=Debug`, then `zig build -Doptimize=Debug test-taskbar-preview-hover test-switcher-preview test-projection`.
Run `python3 tests/taskbar_preview_hover.py` on a GLES2 render node. The fixture pins the animation clock during animated transitions and unplugs and replugs a headless output under the same connector name.
