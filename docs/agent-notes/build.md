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

## RediDrop

`zig build drop` builds the standalone app. RediDrop links GnuTLS,
libmicrohttpd with TLS support and libqrencode. Only the app imports
the `c_drop` translation of `src/c/drop.h`. Install Files and its scope
helper alongside RediDrop for the file chooser and inbox.

## Image decoding

* **SVGs** go through `ui/svg.zig`. Zig builds the small static library in
  `src/svg` with `cargo build --locked` and shares it with the host cursor and
  splash generators on native builds. Keep the local file resolver disabled,
  including for theme validation. Embedded image data and local fragment IDs
  are allowed. The adapter fits artwork into a centered square and converts
  premultiplied RGBA bytes to native ARGB32 once. SVG text uses bundled
  Manrope so sandboxed clients do not need to scan system fonts.

* **The compositor decodes no foreign image files.** Wallpapers (the loader,
  the Appearance strip, the desktop's own) and clipboard previews go to the
  sandboxed `rediwm-image-decode` through `images/full_client.zig`, which
  receives the pixels in a memfd: PNG, JPEG and still WebP, chosen by content,
  EXIF orientation and embedded profile applied, at most 16384 px per edge and
  100 Mpx. RediWM's own wallpapers decode in process with `png.zig`, so login
  starts nothing extra. FreeBSD has no worker yet and links
  `wallpaper_codec.c` instead. The compositor never calls GdkPixbuf: `nm -D
  --undefined-only` on `rediwm` must show no `gdk_pixbuf_*`, and on Linux it
  links no libjpeg or libwebp. `python3 tests/wallpaper_codec.py` checks the
  codec against Pillow (`--sanitize` adds ASan/UBSan), and
  `python3 tests/photo_decode.py` and `tests/format_decode.py` the worker.
  Files and Images decode everything there too. Only FreeBSD, which has no
  worker, builds and links GdkPixbuf (`src/images/pixbuf.zig`).
  No C code reads a PNG in the compositor on Linux: icons, avatars and cursor
  images use `png.zig`.
  Icon files that an app or launcher names by path go to the worker too
  (`src/icon_file.zig`); only theme and pack icons are read in process.
* **libheif is optional and opened at run time** (`src/images/heif.zig`), only
  by the worker and only for a HEIC or AVIF file. Never link it: a missing
  library would then stop every picture.
* `png.zig` reads every PNG kind, without color profiles. A crash in it ends the
  session, so fuzz any change to it.

## RediFonts

`zig build fonts` builds the font browser. The app uses the existing
Fontconfig, FreeType, HarfBuzz and Cairo dependencies. Its preview holds the
exact face index and keeps a memory-backed face alive for Cairo’s scaled font
cache. The installer writes the staged bytes into the user font directory
without replacing an existing entry.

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

## Compositor without GLib

The compositor uses the native D-Bus worker in `src/storage/volume_bus.zig`,
the desktop handler catalog in `src/mime_handlers.zig`, and system TZif data
in `src/clock/timezone.zig`. Keep direct GLib, GObject, GIO and librsvg calls
out of the compositor. Use `readelf -d zig-out/bin/rediwm` to check direct
dependencies. The normal build uses the distribution's HarfBuzz and libinput,
which can load GLib indirectly through font shaping or libwacom.

On Linux, `scripts/build-glib-free.sh` builds the compositor alone with private
HarfBuzz and libinput libraries and checks the installed binary with `ldd`.
The script requires Meson, Ninja, curl, tar, sha256sum, C and C++ compilers,
libevdev and mtdev development files, and the usual compositor dependencies.
The source archives are pinned by SHA-256. The script uses the system libinput
quirks and udev data. The private build omits libwacom tablet identification.
Keep `zig-out/glib-free/bin/rediwm` with its sibling `../lib/rediwm-core`.
The runtime dependency check can fail if other distribution libraries pull in
GLib. Run the headless check with the same binary.

```sh
scripts/build-glib-free.sh -Doptimize=ReleaseSafe
python3 tests/startup_warmup.py --binary zig-out/glib-free/bin/rediwm
```

A full install includes a short-lived `rediwm-gsettings` helper for proxy
preferences and GTK button layout backup and restore. Use `-Dgsettings=false`
with a fresh prefix to omit the helper. Proxy configuration is unavailable
without it. External tools such as `gsettings` for GTK theme
notifications, bundled apps and test fixtures have their own dependencies.

The native player, the torrent helper and Files' MPRIS link do not use GIO. Test direct ELF
dependencies after a normal Linux build with
`python3 tests/native_player_dependencies.py`. Files and Images link no GLib on
Linux; a distro library can load it transitively. PDF printing uses the native D-Bus module, and `rediwm-pdf` needs
GLib and GObject for Poppler. This is not a claim that the full install lacks
GIO: the optional GSettings helper retains it.

## RediFlow

`zig build flow` installs the editor and listener. It shares the native
UDisks2 monitor with Files. The standalone app links PulseAudio for device
events, libpng and libwebp for conversion, and GIO for NetworkManager,
power profiles and MPRIS. Install Files alongside it for backup offers.
