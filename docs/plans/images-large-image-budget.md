# Images large-image admission, first implementation

Ref #254. Scope: native PNG full-resolution Images decode and row-wise
PNG Files thumbnails, on the shared-decoder baseline in next.
This is not a global increase to the isolated decoder's limits.

## Measured baseline

A generated 8640 × 4320 RGB PNG (37,324,800 pixels, 135,371 compressed
bytes) represents the test geometry in the plan. The owner's original
Black Marble PNG is still needed to verify its actual dimensions and
format. On a Linux cloud host, the isolated native Zig decoder probe
(ReleaseSafe, Zig 0.17.1) produced these results:

| Operation | Result | Peak child RSS | Wall time |
|---|---|---:|---:|
| Original PNG decoder, 8192 × 4096 | Pass | 132,824 KiB | 0.202 s |
| Original PNG decoder, 8640 × 4320 | ImageTooLarge | — | — |
| New byte-budgeted native decoder, 8640 × 4320 | Pass | 147,448 KiB | 0.212 s |
| Native C PNG thumbnail, original 16 Mi-pixel work limit | Rejected | — | 0.002 s |
| Native C PNG thumbnail, 128 × 64 with bounded work | Pass | 8,064 KiB | 0.196 s |

Process RSS includes the test runner. These are focused measurements
of synthetic fixtures, not compositor or graphical session benchmarks.
The full 8640 × 4320 ARGB32 raster costs 149,299,200 bytes.
A full-resolution original, edited image and save/edit copy need
447,897,600 bytes. These lifetimes inform admission.

## Policy

* Existing non-Images callers of the native PNG decoder retain the
  former 32 Mi-pixel and 32768-edge limits.
* For a selected native Images PNG, limit peak bytes to a conservative
  third of Linux MemAvailable, at most 1 GiB, with up to 128 MiB reserved
  for cache, thumbnail work and app overhead. Reserve three full raster
  copies within the remaining budget. On systems without an available
  memory estimate, retain the former limit. MemAvailable is an advisory
  snapshot, not a kernel reservation.
* Count PNG input, exactly allocated concatenated IDAT data, two
  scanlines, inflate window, and full raster with checked arithmetic
  before allocating. Retain the dimension and format checks. No
  silent reduced-resolution image.
* Selected decode alone is scheduled before speculative neighbors.
  Large images which cannot fit the navigation cache do not trigger
  full-resolution neighbor preloads. Other preloads share the existing
  cache-byte limit; discard stale results before publishing. Keep
  thumbnail requests independent. Check large edit and save copies
  against available memory again before allocating.
* Files uses the existing row-wise native PNG thumbnail decoder. Its
  source work limit is 128 Mi pixels (the existing JPEG source-work
  limit), with a 32768-edge geometry limit and at most 128 KiB of
  transformed RGBA row storage. The small output, shared cache and
  legacy/interlaced fallback limits are unchanged. This work limit is
  not an allowance to allocate a full source raster.
* The isolated worker still has its previous format, source/raster,
  compressed-input, resource and security limits. No sandbox changes.

## Qualification

The focused Tests cover native PNG admission, over-budget rejection,
full dimensions and pixels, thumbnail fit, full-resolution rotation,
the selected loader versus a speculative rejection, stale work,
and a Files thumbnail generated from the same deterministic fixture.

Still needed: full Debug/ReleaseSafe builds, native graphical runs and
RSS with ordinary/compressed/poorly compressed images, edits and save;
the original Black Marble fixture; and FreeBSD runtime qualification.
Continue the #254 plan with bounded shared-worker PNG/JPEG thumbnail
routing (including Images' filmstrip), full-resolution JPEG and
unsupported/palette/interlaced/EXIF cases. Do not loosen the worker
sandbox or remove existing fallback paths to make these pass.
