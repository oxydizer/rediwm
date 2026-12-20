# Raster decoder inventory

This is the test baseline for removing GdkPixbuf. It does not change format
support or the thumbnail pipeline. Source paths were checked on the shared SVG
candidate (#425, `13675240`); the table assumes its separate Linux SVG
fallback retirement lands. SVG is not a raster migration case.

## Callers and current decoder paths

| Caller | Already native | Still depends on GdkPixbuf |
| --- | --- | --- |
| Images, full-size and filmstrip (`src/images/loader.zig`, `src/images/decode.zig`) | Full-size plain RGB/RGBA PNG fast path; a loaded full raster can also produce a filmstrip tile | File-backed filmstrip decode, other PNG variants, JPEG, WebP and all other raster candidates |
| Files, thumbnails (`src/files/thumb_decode.zig`, `src/files/thumb_codec.c`) | libjpeg for ordinary JPEG, including EXIF orientation; libpng for noninterlaced PNG, including palette and tRNS; native shared-cache PNG read/write | Formats not handled natively, including Adam7 PNG, CMYK/YCCK JPEG, WebP and other raster candidates. Keep PNG eXIf behavior distinct: Files' native PNG code does not apply this orientation. |
| Files, video and external thumbnail cache | Video frame from the existing video helper, consumed via libpng; freedesktop cache uses the native PNG path and compares MTime and optional Size | None on these paths |
| Desktop and wallpaper picker (`src/wallpaper_codec.c`) | PNG, JPEG and WebP via libpng, libjpeg and libwebp | None. Useful reference code, but not a reason to change the wallpaper path. |

The only direct **production app** links in `build/apps.zig` are Images
and Files. Their test targets and package definitions also refer to
GdkPixbuf. Check linked dependencies and packaging separately from the app
calls. The Images launcher registration advertises PNG, JPEG, GIF, BMP and
TIFF. The shared candidate list also recognizes WebP, ICO, AVIF, HEIC/HEIF
and PNM/PPM/PGM. A candidate extension is not a guarantee of a working
loader. The existing FreeBSD unit test explicitly permits a missing PNM
loader there. No FreeBSD runtime result is claimed here.

## Fixture matrix

| Family | Cases to keep |
| --- | --- |
| PNG | Plain RGB, alpha, palette and color-key transparency, Adam7, eXIf orientation, cache text fields |
| JPEG | RGB, progressive, EXIF rotation and reflection, CMYK, scaled decode above the Files PNG source limit |
| WebP | Lossless alpha and a two-frame sample. Preserve the current static-preview contract. |
| Additional raster candidates | Animated GIF, BMP, TIFF, bitmap-backed and PNG-backed ICO, ASCII and binary PNM, AVIF, HEIC/HEIF |
| Limits and failures | Valid large PNG/JPEG, truncated PNG, invalid contents. Check that a failed image does not stop later loads. |

Generate in a fresh directory and optionally record the local streaming
GdkPixbuf behavior at source size and a 128 px box:

```sh
python3 tests/raster_fixtures.py /tmp/redi-raster-baseline --probe-gdk
```

Generation needs Pillow. AVIF and WebP encoders depend on Pillow's build.
ImageMagick with a HEIC encoder adds HEIC/HEIF fixtures. Missing encoders
are recorded, not silently omitted. The optional probe records the OS and
GdkPixbuf version, output dimensions, alpha presence, and cache text
fields. It is an observation of the installed loader, not a RediWM app
test. Do not treat decoder availability or acceptance of partial input on
one host as a compatibility promise.

The Linux GdkPixbuf 2.42.12 probe accepted JPEG EXIF rotation and the PNG
cache metadata. It did not rotate the PNG eXIf fixture; capability differed
across the less common formats. It rejected invalid contents but accepted
the particular truncated PNG sample. Record these as observations, not
expected results across distributions.

## Gate for the first raster migration

Prefer WebP as the first independent slice: both apps currently reach the
fallback, and libwebp already ships for wallpaper. Check ordinary alpha
and the static policy for animated input before removing any fallback.
Then close JPEG/PNG parity gaps before deciding which optional format
loaders warrant direct support.

For each slice, compare Images full-size and filmstrip with Files cold
thumbnails and a cache hit. Use `zig build test-images`,
`zig build test-files`, `tests/images_viewer.py` and
`tests/files_thumbnails.py`. Check the four color blocks, aspect ratio,
premultiplied alpha, metadata needed by the cache, and the different
source limits (16 Mi pixels for Files' general thumbnail path, 128 Mi
pixels for Files JPEG, 32 Mi pixels for Images). Compare lossy colors
with tolerances. Preserve existing queue, cache, and memory limits. Do
not gate Linux on a FreeBSD runtime run; keep the old FreeBSD path until
it is verified there.
