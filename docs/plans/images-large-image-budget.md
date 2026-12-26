# Large pictures in Images and Files

Ref #254. The owner's case is a map saved as a PNG of about 37 megapixels, which
the fixed 32-megapixel limit refused.

On Linux every picture is decoded by the isolated worker,
`rediwm-image-decode`. Nothing here changes its sandbox. The app only decides how
many pixels to ask for.

## Images

- **The picture on screen** may use a third of the free memory
  (`MemAvailable`), 1 GiB at most, less a reserve for the app. That is shared by
  three full copies: the original, an edited one and one being saved. The most is
  about 78 megapixels.
- **Free memory only raises the limit.** 32 megapixels, and 64 for JPEG and HEIC,
  are always allowed, as before.
- **It decodes alone.** Neighbors are preloaded after it is shown or has failed.
- **Preloads must fit the cache together:** four small neighbors, two of 12
  megapixels, one of 24, none beyond that. More would push each other out.
- **Rotating, cropping and saving** check free memory again before a copy of
  64 MiB or more.
- Results of an outdated request are dropped, not handed over.

## Thumbnails

A PNG is reduced row by row, so its size costs time and not memory. Files and the
filmstrip accept PNGs up to 128 megapixels, as for JPEG. Interlaced PNGs must be
decoded whole and stay at 32.

## Not covered

- BMP, GIF, TIFF, ICO, PNM and SVG stay at 32 megapixels in the worker.
- FreeBSD has no worker and no `MemAvailable`. Images keeps its fixed limits
  there; Files' thumbnails have the larger PNG limit.
