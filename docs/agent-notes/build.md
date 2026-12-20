# Build, platform and memory notes

Read when changing C header imports, anything that must also build on
FreeBSD, image decoding or allocation. General rules remain in
[AGENTS.md](../../AGENTS.md); OS calls are in `src/platform/AGENTS.md`,
wlroots bindings in `src/wlr/AGENTS.md`.

## C headers and libc

* Zig 0.17 has no `@cImport`: the build translates header roots in `src/c/`
  into modules (`support.cHeaders`): `c` (libc), `c_gfx` (libc, cairo,
  freetype, harfbuzz, fontconfig, xkbcommon), `c_pulse`, `c_libinput`,
  `c_png`, `c_archive`. Add a header to its root; a module links nothing, so
  artifacts link their libraries. A header that exists on one OS only goes
  under `#ifdef __linux__` (or `__FreeBSD__`) at the end of `libc.h`. The roots undefine `_FORTIFY_SOURCE`
  (fortified wrappers break translate-c in ReleaseSafe) and define
  `_GNU_SOURCE`. glibc's socket calls take a transparent union, FreeBSD's a
  plain pointer: call `std.c.connect(fd, @ptrCast(&addr), len)` (also `bind`,
  `getsockname`, `accept`, `recvfrom`), never `c.connect` with
  `.__sockaddr__`. Other differences that break FreeBSD's translation:
  `c.SIG_IGN`/`SIG_DFL` (use `platform.process.ignoreBrokenPipes` and
  `defaultSignal`), `mode_t` is 16 bits (`@intCast` into `chmod`, `mkdir`,
  `fchmod`; shift with `std.math.Log2Int(c.mode_t)`), and glibc-only names
  (`_NL_*`, `statx`, `renameat2`, `CLOCK.BOOTTIME`) need `@hasDecl` or a
  `platform` function. Never translate glib/gobject/gio/librsvg;
  hand-declare the ABI. No runtime `parseColor()` in comptime defaults.
* `std.os.linux.*` return `-errno` in `usize` (`std.os.linux.errno`);
  `std.posix.system.*` are libc (`std.posix.errno`).

## Image decoding

* **SVGs** go through `ui/svg.zig`. Zig builds the small static library in
  `src/svg` with `cargo build --locked` and shares it with the host cursor and
  splash generators on native builds. Keep the local file resolver disabled,
  including for theme validation. Embedded image data and local fragment IDs
  are allowed. The adapter fits artwork into a centered square and converts
  premultiplied RGBA bytes to native ARGB32 once. SVG text uses bundled
  Manrope so sandboxed clients do not need to scan system fonts.
  On Linux, Images and Files open regular SVG files and hand the descriptor
  to the sibling `rediwm-svg-decode` worker. The worker uses a syscall
  allowlist and returns bounded premultiplied pixels. A missing or unavailable
  worker does not fall back to GdkPixbuf on Linux. FreeBSD keeps the existing
  SVG loader until its worker sandbox is qualified; other formats keep their
  existing decoders on both platforms.

* **The compositor never calls GdkPixbuf.** Current gdk-pixbuf starts a
  sandboxed glycin loader process per decode. Wallpapers (the loader, the
  Appearance strip, the desktop's own) decode in-process through
  `wallpaper_codec.c` (libjpeg, libpng, libwebp; `png.zig` stays the fast path
  for plain PNGs): PNG, JPEG and still WebP only, chosen by content, EXIF
  orientation ignored, at most 16384 px per edge and 100 Mpx. `nm -D
  --undefined-only` on `rediwm` must show no `gdk_pixbuf_*`;
  `python3 tests/wallpaper_codec.py` checks that and every variant against
  Pillow (`--sanitize` adds ASan/UBSan). The Files and Images apps still fall
  back to GdkPixbuf for formats their codecs lack (`src/files/AGENTS.md`).
* `png.zig` reads only 8-bpc non-interlaced truecolor(+alpha).

## Memory

* Debug `main.gpa` is `DebugAllocator`: freed memory reads `0xaa…` (glibc
  `MALLOC_PERTURB_`: `0xa5…`), leaks print at exit in the compositor log. Free
  process-lifetime caches in `main.start`'s defers; state workers read during
  shutdown comes from `std.heap.c_allocator`. Never mix allocators.
  The compositor fixes glibc's mmap threshold at 1 MiB and trim at 4 MiB
  (`memory.tuneForLongRunning`), so freed window-sized rasters go back to the
  system; per-frame rasters stay below it. Window-sized caches that sit idle
  are released on a deadline (desktop canvas, Settings' repaint images), and
  the wallpaper is only a texture (`server/wallpaper.zig` `Wallpaper`).
