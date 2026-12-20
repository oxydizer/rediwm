# Shared isolated image decoder

Linux Images and Files use one sibling process, `rediwm-image-decode`,
for SVG, ordinary still WebP, 24-bit BMP, GIF first frames, and TIFF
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
As in the still-WebP pilot, animated WebP and files carrying EXIF or ICC
metadata stay on the existing path during migration. Unsupported BMP,
GIF, and TIFF variants also keep the existing loader. The TIFF source
dimensions in the response reflect orientation, so both callers agree
on the fit before accepting the pixel buffer.

Still AVIF is opt-in with `REDIWM_IMAGES_NATIVE_AVIF=1`. Only files with
the `avif` major brand use this route. Metadata, animation, and unsupported
variants keep the established loader. AVIF uses libavif 1.2 or newer, linked
only into the helper. HEIC is not dispatched by this worker: the tested
libde265 plugin tries to create threads from inside image decode, which
the existing filter does not permit.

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

Use `zig build test-image-decode` for the isolated helper, then run the
native Images and Files tests. The old `test-svg-decode` target continues
to exercise the same helper.
