# Explicit tiled scanout preflight

The current KMS allocation path keeps a valid GBM-selected explicit modifier
or falls back to explicit LINEAR. This experiment does not change that path.

Run from a spare local VT with the private supervised hardware helper:

```sh
python3 tests/native_scene/hardware_smoke.py --head <built HEAD> --prefix "$PWD/zig-out/native-hardware-tiled" --card /dev/dri/card1 --supervised --tiled-probe --duration 30
```

The startup probe requires one active, untransformed SDR GPU head. It reads
the kernel's actual IN_FORMATS property blob for its primary plane
(XRGB8888) and currently idle compatible overlay planes (ARGB8888). It
reports every matching format/modifier pair and whether the GLES EGL
query reported the modifier as a regular 2D texture (not external-only).
Only known AMD 2D swizzles without DCC or DCC metadata are tried.

For each candidate, the probe asks GBM for the exact layout, checks the
returned format, modifier and size, registers the framebuffer with
AddFB2WithModifiers, exports the real DMA-BUF planes, imports a render
target and renders two exact RGB bands. Every pixel must read back correctly.
The primary candidate has the output extent; overlay candidates are at most
320x240. The only atomic commit attempted is TEST_ONLY, without ALLOW_MODESET.
The active framebuffer is never replaced; readback confirms that both the
active primary and candidate plane remain unchanged.

A `clint-tile-result ... status=pass` qualifies only that exact candidate as
renderable and accepted by TEST_ONLY on this device and geometry. It does
not qualify actual scanout, other geometries, compression, multi-output
operation, HDR or performance. A `clint-tile-probe PASS` means inventory and
unchanged-plane checks completed, even if no tiled layout was eligible or
all candidates were refused. No candidate becomes a production allocation.

The bitmask model follows the UAPI in libdrm's drm_mode.h
(`drm_format_modifier_blob`, `drm_format_modifier`) and drm_fourcc.h
(`AMD_FMT_MOD_*`). EGL_EXT_image_dma_buf_import_modifiers describes the
external-only flag; successful texture sampling advertisement alone does
not establish framebuffer renderability.
