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
