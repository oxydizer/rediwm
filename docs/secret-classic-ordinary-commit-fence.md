# Classic ordinary submission boundary

Audit base `6c7f65a09213019715c1d0d22831fbea3e7b2aa1`. Keep activation disabled. The fence covers identified compositor submissions. It does not establish physical display isolation.

## Submission inventory

- `src/output/frame.zig` checks frame dispatch and `runFrame`, including deferred `late.fire` and tearing paths. `commitFrameState` goes through `Fence.commitOrdinary` on both initial and retry submissions. The same check covers `setDisplayMode` and `handleRequestState`. Vblank and frame-done scheduling do not themselves submit.
- `src/output/layout.zig` covers scale, disable, mode and transform. `src/output/persist.zig` covers deferred apply and snapshot rollback. `src/Output.zig` covers idle/lid disable. Enable, wake and hotplug route through `src/output/hdr.zig` including inherited-buffer and fallback attempts. Desktop hotplug cancels before initial enable in `src/server/outputs.zig`.
- `testState`, `wlr_output_test_state` in `src/scene_output{,_async}.c`, and backend tests do not authorize submission. No Classic desktop caller of the separate `src/wlr/backend.zig` batch commit wrapper was identified. New batch writers must gate the entire batch. The raw output wrapper remains available to other modules and tests.
- The sole direct Classic desktop exception found is `submitPrivateEmpty`. Only an attached, pending headless batch may consume its issued buffer once after the backend test. The commit and present listeners verify feedback after the fact. Neither can veto a write.

## Limits before activation

Capture inhibition alone leaves ordinary output unchanged. An attached output transaction or occupied lease excludes ordinary submissions. Detach latches exclusion before callbacks, including on lock, VT loss and output removal. This prevents queued work and retries from becoming replacements. There is deliberately **no production unlock of this latch**. A live transaction would also block ordinary lock frames. It must remain unreachable until a trusted lock handoff and an independently built clean replacement can submit exact one-use per-head states, prove presentation, drain protected resources and discard stale queued work. The test-only privacy model supplies no such authority.

Upstream wlroots 0.20.2 `types/output/cursor.c:23,41` can set or move backend cursors outside output commits. HDR cursor-policy updates are suppressed during exclusion, but that does not exclude hardware planes. `types/scene/wlr_scene.c` and `types/ext_image_capture_source_v1/scene.c` have internal submitters. Classic uses its own desktop scene builder and excludes non-desktop capture outputs in `newOutput`. Do not assume that exclusion proves capture retirement. Verify cursor and overlay teardown, pending flips, external leases and all backend-owned writers separately before admission.
