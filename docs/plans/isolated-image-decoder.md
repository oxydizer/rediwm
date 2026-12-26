# Shared isolated image decoder

On Linux, one sibling process, `rediwm-image-decode`, decodes every picture for
Images, Files, wallpapers and clipboard previews. The caller recognizes the
format from the first bytes, passes the already-open regular file as stdin, and
receives a bounded premultiplied ARGB32 raster with the source dimensions. The
caller owns queueing, cache policy, stale-result rejection and rendering.

There is no other decoder: a file the worker refuses is not shown. A hostile
file could cause the refusal, so none may lead to an unsandboxed loader. FreeBSD
has no worker yet and uses GdkPixbuf (`src/images/pixbuf.zig`).

| Format | Decoder |
|---|---|
| JPEG, PNG | libjpeg, libpng. Reduced while decoding |
| WebP | libwebp. The first frame of an animation |
| GIF | giflib, first frame |
| TIFF, BigTIFF | libtiff 4.5 or later, first page |
| BMP, ICO, CUR, PNM | Zig. The largest picture of an icon |
| SVG, SVGZ | resvg |
| HEIC, AVIF | libheif, opened at run time if installed |

EXIF orientation is applied and an embedded RGB profile converted to sRGB
(Little CMS). The dimensions in the answer are those of the upright picture.

The process opens no image path. It maps its input, opens libheif when the format
needs it, then sets its limits and a syscall allowlist, and only then looks at
the file. The receiver checks the box, the source budget, the exact output
dimensions and the byte length. HEIC may also start threads, because libheif's
HEVC decoder cannot work without one; processes and executable memory stay
refused.

| Limit | Value |
|---|---|
| Input | 1 GiB; SVG 16 MiB |
| Pixels | 32 million; JPEG and HEIC 64, or 128 reduced to a box; a wallpaper 100 |
| Memory | 768 MiB; HEIC and pictures over 32 million pixels at full size 1.5 GiB |
| Time | 5 seconds; the same exceptions 20 |

A full-size picture comes back in a memfd, which the caller reads only after the
worker exits (`loadFull`); a small one through a pipe.

Before wiring in another codec:

- Keep the codec library linked to the worker, not to Images or Files.
- Add fixtures for representative pixels and sizing, compatibility
  fallback, and the input and output limits. Run them through the actual
  helper with the sandbox active.
- Do not loosen the sandbox for a codec that expects paths, sockets, or
  runtime plugin directories. First determine whether it can use the
  already-open descriptor and build without those dependencies.
- Compare the cold decode and a folder full of thumbnails with the prior
  path, including mixed formats and hot cache hits. Do not move the
  queue or cache into the decoder.

Use `zig build test-image-decode` for the isolated helper (needs Pillow), then run the
native Images and Files tests. The old `test-svg-decode` target continues
to exercise the same helper.

For Linux app qualification, build an unwrapped Debug prefix and run
`REDIWM_TEST_RENDERER=gles2 python3 tests/image_worker_apps.py`. This test
uses disposable copies of Images and Files. A wrapper marks pixels only
after the real isolated helper succeeds, so the old loader cannot
produce a false pass. It verifies a full-size view, a cold thumbnail and
its metadata, then a warm thumbnail without another decode. Use
`--allow-old-tiff` only when qualifying a platform without supported
libtiff. Nix package checks exercise the installed helper separately.

### Native compositor integration

On Linux the isolated image worker is installed by both compositor build
graphs, even in a minimal native prefix without `-Dnative-apps`. Both use
the shared off-thread wallpaper decode path; neither links the foreign
JPEG or WebP decoder into the compositor. A missing worker rejects the
foreign image instead of falling back to an in-process decode. Native
qualification builds the worker with the same codec and color profile
dependencies, tests the installed worker in Debug and ReleaseSafe, and
checks direct compositor ELF dependencies. The FreeBSD fallback and
terminal graphics codec are unchanged.
