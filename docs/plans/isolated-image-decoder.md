# Shared isolated image decoder

Linux Images and Files use one sibling process, `rediwm-image-decode`,
for JPEG, PNG, SVG, ordinary still WebP, 24-bit BMP, GIF first frames, and TIFF
first pages in supported RGB/RGBA variants. The caller selects a codec, passes an
already-open regular file as stdin, and receives a bounded premultiplied
ARGB32 raster with source dimensions. The caller owns queueing, cache
policy, stale-result rejection, and rendering. Only the helper links the
new native raster libraries.

The process opens no image path. It keeps the SVG worker's Linux syscall
allowlist, address-space limit, input limit, and deadline. Raster decoding
runs after the same restrictions take effect. The receiver enforces the
requested box, source pixel budget, exact output dimensions, and byte
length. Codec failures, limit failures, and timeouts are not retried in
process. FreeBSD and builds without this helper keep the existing loader.

JPEG and PNG are complete: every variant decodes in the worker, which also
applies the EXIF orientation and converts an embedded RGB profile to sRGB
(Little CMS). So no answer of the worker, not even "unsupported", sends such
a file to an unsandboxed loader: a hostile file could cause that answer. New
formats should end up the same way (`Format.complete`).

A regular file is mapped before the sandbox closes instead of being copied.
JPEG, PNG and WebP may be up to 1 GiB, other formats 16 MiB. A JPEG reduced to a
box may have 128 megapixels, everything else 32.

The compositor uses the same worker for wallpapers and clipboard previews
(`src/images/full_client.zig`). It asks for up to 100 megapixels and passes a
memfd as stdout. The worker limits that file's size and its own time before the
sandbox closes, and the compositor reads the file only after the worker exits.

Animated WebP and unsupported BMP, GIF, and TIFF variants also keep the
existing loader during migration. The TIFF source
dimensions in the response reflect orientation, so both callers agree
on the fit before accepting the pixel buffer.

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
