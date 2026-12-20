# Shared isolated image decoder

Linux Images and Files use one sibling process, `rediwm-image-decode`,
for SVG and ordinary still WebP. The caller selects a codec, passes an
already-open regular file as stdin, and receives a bounded premultiplied
ARGB32 raster with source dimensions. The caller owns queueing, cache
policy, stale-result rejection, and rendering. Only the helper links the
native raster codec.

The process opens no image path. It keeps the SVG worker's Linux syscall
allowlist, address-space limit, input limit, and deadline. WebP decoding
runs after the same restrictions take effect. The receiver enforces the
requested box, source pixel budget, exact output dimensions, and byte
length. Codec failures, limit failures, and timeouts are not retried in
process. FreeBSD and builds without this helper keep the existing loader.
As in the still-WebP pilot, animated WebP and files carrying EXIF or ICC
metadata stay on the existing path during migration.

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
