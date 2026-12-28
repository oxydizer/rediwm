# Fractional client sampling proof (#930)

Base: installed fifth follow-up 5c88699ddfe0605724910bbd13254eec80ba1c86.

Source audit: Classic's wlroots buffer adapter defaults to BILINEAR
(`src/node_wlr.c: init_content`) and its scene pass uses that filter
(`src/scene_pass_draw.c: texture_draw`). Clint's native client tree
requested NEAREST, GLES initialized every texture to NEAREST, Vulkan had
one NEAREST sampler, and Pixman used default sampling. At fractional scale
the source viewport independently rounds its extent, while Clint snaps both
output-relative destination edges. Their spans can differ by one pixel.

Actual Mesa EGL/GLES test `python3 tests/native_scene/fractional_client_pixels.py`
uses the repository's generated SHAPED shader, synthetic repeated strokes
and rounded source/destination sizes. On llvmpipe:

- 125% source126 -> target127: max identical-stem ink-weight spread
  NEAREST255, LINEAR2.
- 125% source128 -> target127: same spread NEAREST255, LINEAR2.
- Worst nearest case: weight81 for the thin stem, 336 for neighbors;
  linear weights332–334. At 100% and 125% exact 1:1, pixels identical.

No actual Firefox content was sampled. This establishes the compositor
mechanism, but the user's precise viewport/buffer geometry and actual
hardware result still need confirmation. It is not a font-shaping change.

Candidate: Classic client filter intent is restored in the native scene
tree. Shared native draw mapping tests true mapped source edge span and
texel phase (including crop, rotation and reflection). Only ordinary GLES
client draws that actually resample temporarily use LINEAR before restoring
NEAREST on the same bound texture. Exact 1:1, compositor artwork, cursors,
private overlay targets, capture/copy, upload and timing paths are unchanged.
Vulkan and Pixman are unchanged; they need separate sampling qualification.

Production pure sampling tests Debug/ReleaseSafe 3/3; Zig AST/fmt,
Python syntax and whitespace checks pass. Added actual native GLES mock
filter-call/restore regression but linked test not run; this cloud image
lacks Pixman/EGL/DRM development headers. No CI or production branch changes.
