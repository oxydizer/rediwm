# Native flat sector coverage WIP

The source stack uses installed fifth follow-up 5c88699d, reconstructed
acquired rounded-clip correction ec60297d, and shared projection 18909ea7.
It does not activate a circular switcher or access any live window images.

- Actual shared SHADER_SHAPED+POLY source is compiled by Mesa EGL/GLES in
  `sector_shader_pixels.py`. 24 synthetic renders (eight angular directions
  at 100%, 125% and 150%) compare 221184 alpha pixels against the shared C
  projection and analytic signed distance. llvmpipe, maximum error 1.
- Shared C projection fixture: 960 exact old/new projections, 277440
  transformed signed-distance samples and 33600 polar UV crop samples.
- Zig AST checks and formatting, Python syntax, diff whitespace checks pass.
- New linked native transaction and GLES mock fixtures are **not run**.
  This cloud environment lacks Pixman/EGL/DRM development headers and the
  bounded apt download attempt found no available package lists. Native
  Vulkan, actual native output, and previous rounded acquired correction
  remain unqualified. Do not publish as working circular style.

The native scene composes upright packed output pixels. Rotation and reflection
are applied only by the final DRM copy, not a second time in the sector shader.
The sector's arc controls both the synthetic compositor-owned leaf and its hit
coverage; no opaque core or overlay/scanout promotion is assumed. Shape values
participate in retained damage. The compositor-owned clip pointer is ignored
while locked and is retained only by its presenter. Real radial texture warping,
border/glow and live toolbar/switcher previews are deliberately unsupported in
this increment. Those must obtain matched source geometry, ownership, capture
and privacy fences, GPU and software warp, and actual styled input tests before
an option is exposed.
