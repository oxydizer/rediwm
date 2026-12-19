# Large image support — Images and Files thumbnails

Status: design; implementation pending.

## Objective

Open ordinary high-resolution images without arbitrary megapixel rejection. Generate thumbnails with bounded working memory. A failed thumbnail must not prevent opening or navigating to the original. Preserve full-resolution editing, zoom, save and orientation semantics.

Motivation: owner reports a 7.5 MB Black Marble PNG that Images refuses to display. Original dimensions and exact failure are not yet verified; uploaded WebP derivative is not the original reproduction fixture.

## Current source findings

- src/png.zig rejects dimensions above 32768 or 32 * 1024 * 1024 pixels.
- src/images/decode.zig has default source pixel limits for JPEG and other formats, dimension checks, and a separate fixed output pixel limit. Native PNG ImageTooLarge returns immediately.
- src/images/app_thumbs.zig already uses separate main and thumbnail loaders. Main result supplies a best-effort thumbnail. Do not assume thumbnail failure gates main decode. It also speculatively queues up to four full-resolution neighbors and reports a fixed 32 megapixel error.
- src/images/loader.zig invokes shared decoding for both job types.
- src/images/cache.zig accounts for cached raster bytes; inspect total ownership outside cache.
- src/files/thumb_codec.c uses scaled JPEG and row-wise PNG thumbnail decoding but still rejects source pixel counts.
- src/files/thumb_decode.zig supplies separate native and fallback limits; preserve shared thumbnail cache validation and video behavior.

## A — Decode admission and memory policy

Audit all callers and allocation lifetimes, including native PNG inflate buffers, compressed data, GdkPixbuf intermediate and orientation copies, conversion, renderer surfaces, editing and save. Replace arbitrary fixed source megapixel rejection with checked arithmetic and decoder-specific byte admission. Distinguish source dimensions, row bytes, output raster bytes, temporary peak memory and actual codec representability limits. Retain overflow checks and practical resource protection; do not merely increase or delete constants. Establish conservative memory budgets from available platform information and measured peak use, with a documented fallback. Do not assume a scaled GdkPixbuf request bounds decoder memory. Distinguish resource exhaustion from unsupported or corrupt images. Keep original pixels for full-resolution operations; do not silently substitute a reduced image.

## B — Bounded thumbnail decoding

Reuse existing native row-wise PNG and scaled JPEG thumbnail codecs where practical; factor shared code rather than duplicate it. Audit interlaced PNG, transparency, orientation and fallback formats. Bound row and decoder working memory separately from thumbnail output; retain reasonable work limits where decoding cannot be bounded. Do not reject a source solely because its full raster would exceed the thumbnail memory budget when the codec can decode incrementally. Preserve aspect ratio, alpha, orientation, source metadata and cache validity. Keep existing video thumbnail behavior unchanged.

## C — Scheduling and ownership

Prioritize selected image decoding. Account for concurrent main and thumbnail jobs, queued results, retained image, original/edit copies and cache. Reduce or skip speculative full-resolution neighbor loading under memory pressure; evict expendable cache entries before denying selected image admission. Keep generation and file-stamp checks, stale result cleanup and responsive navigation. A failed thumbnail is a placeholder, not a failed main image. Verify retry and cancellation behavior without broad unrelated scheduler redesign.

## D — User-visible behavior

Replace fixed megapixel error text with accurate resource, unsupported format, corrupt data or I/O errors as supported by the decoder. Preserve selection and navigation when thumbnails fail. Preserve full-resolution zoom, crop, rotation and save. If full-resolution decoding genuinely exceeds resources, report that explicitly; optional reduced-resolution viewing must be clearly distinguished and must never silently save over the original. Defer tiled full-resolution viewing or new editing architecture unless needed and separately approved.

## E — Regression and qualification

Generate deterministic fixtures below, at and above the old 32 Mi pixel threshold, including 8640 x 4320 PNG, high-compression PNG, RGB/RGBA, palette and interlaced PNG, large JPEG and extreme aspect ratios. Verify full image dimensions, thumbnail dimensions and representative pixels. Test thumbnail failure with successful main decode, navigation, cache eviction, constrained memory, overflow and invalid headers, orientation and alpha, and full-resolution editing/save. Test Files thumbnails and shared cache behavior; retain video regressions. Use original owner PNG for native reproduction when available. Record original dimensions and error before and after.

Measure peak RSS and latency for selected-image loading, thumbnail generation and neighboring large images. Verify bounded concurrent memory and no regression in ordinary image responsiveness. Run native Debug build and relevant Images, Files and decoder tests, then release qualification before PR. Record untested formats and platform limitations.

## Execution

1. Commit design on fix/images-large-image-support.
2. Characterize original failure and allocation paths; establish budget policy.
3. Implement A and B with targeted regression tests.
4. Implement C and D with integration tests.
5. Run E and qualify original image.
6. Open PR after qualification; no merge without owner approval.

No fixed replacement byte budget is selected yet: determine it from actual allocation paths and measurements. No implementation changes in this design commit.
