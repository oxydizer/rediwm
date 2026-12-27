# Floating rounded frame group: unqualified WIP

Parent physical fifth-follow-up:
`5c88699ddfe0605724910bbd13254eec80ba1c86`
(tree `9108db80e1f349c77a75c772b9ef0ac53b9aea40`).

The user reports half-tiled Firefox corners no longer show holes, but floating
corners still do, with native Buttons/Border controls and radius 10.
Native frames previously paint radius zero. The scene resolves rectangular
client/rim leaves without setting the shared item clip. Classic
`toplevel/chrome_sync.applyShape` places a shared `rediwm_clip_spec` on
its frame tree. Both native GPU paths already use SHADER_SHAPED but did
not set its shape uniforms.

This experimental candidate propagates the shared rounded clip through
actual native frame attachments, ordinary client/subsurface leaves (not
popups), output-space draw coverage, existing GPU shader, software mask,
hit testing, shape-safe culling, retained damage and window-only/overlay
render and reuse. It does not create an opaque fill across client content.
The existing client alpha is retained; client CSD/decoration negotiation may
still need its own work if an alpha hole extends inside the requested frame
contour. Curved outer border stroke parity beyond the rim strips remains a
separate visual check. Polygon/sector/card projection is out of scope.

## Unqualified

Source diff and Zig formatting checked. The actual native scene regression
was added to `test-transactions`: real Pixman backing, parent image and
subsurface at 125%, genuine transparent client region, hit boundary and
radius-only damage. It was NOT executed: a cold Zig 0.17.0 translate-c tool
bootstrap reached the bounded 180 s limit before producing seat.zig.
No source compilation, old-red/new-green actual pixel evidence, actual
GPU test or hardware result is claimed.

Inputs restored in isolated public SDK:
Wayland 1.23.1, Pixman 0.44.0, protocols commit
`18c75ca1ac8eb1aaa5f9ef0bb0ceaf01bf4fec95`. No user machine was touched.

Required gates before proposing integration:

- Actual `make -C src/native -j1 test-transactions ZIG_FLAGS=-ODebug`
  and ReleaseSafe; same regression red on original implementation.
- Existing band graph in both roots, seat, protocol, damage, cull and overlay
  reuse/capture tests. Verify the existing outer resize reach policy remains
  correct at clipped corners.
- Actual native GLES and Vulkan compile/driver mock qualification; real
  shape color/alpha pixels at 100% and 125% in both presentation paths,
  ordinary draw after clipped draw, and window/group capture and promotion.
- Fresh Arch build and physical Firefox at user's actual configured radius,
  restored/half-tiled/maximized, client and compositor decorations.
- Confirm no opaque cover, no extra timers, and no new GPU fences/readbacks.


## Warm-cache test receipt and reconstructed follow-up

The original WIP commit `7aedb39ab15dd29b852725941c156fb63807ea77`
(tree `ee8f91df33213cd592ad739d785e2da8ea750e4b`) was later
successfully tested with the same dependency versions and Zig 0.17.0.

- Original installed production source plus test-only fixture: native linked
  scene transactions 15 passed, 1 failed (the first real corner pixel at
  23,23 expected blue underlay instead of rectangular frame leakage).
- Original WIP source: actual linked scene transactions 16/16 Debug and
  16/16 ReleaseSafe. Band named module graph in both roots passed.
- A subsequent local four-file correction uses acquired placement rather
  than pending tile intent for shape appearance, sends four radii through
  the existing uniform array method, verifies pending tile preserves the
  shape until matching ACK/commit, and checks actual overlay shader inputs
  and reset through the fake GLES driver.
- On that pre-reset local source, enhanced native scene transactions 16/16
  Debug, band module graph in both roots, GLES driver mock 4/4 (including
  shaped overlay uniforms and subsequent ordinary draw reset), overlay
  reuse 8/8, upload 1/1 and Vulkan driver mock 1/1 passed.

The cloud workspace was reset after these runs. The four-file correction
was reconstructed deterministically from the original WIP content and
recorded edits, but no independently captured local final tree hash exists.
The corrected remote child must therefore be rerun before integration;
the enhanced old-red rerun was interrupted at process creation, and
corrected ReleaseSafe was not run. This is a reconstruction of the local
source and receipt, not a new exact-commit qualification.

Real GPU output pixels, full native desktop executable, physical Firefox,
CSD negotiation/inside-contour alpha, paired resize clip intersection and
curved decorative stroke parity remain outstanding. No user machine,
production branch, PR, CI, privileged KMS or real captured content was
used.
