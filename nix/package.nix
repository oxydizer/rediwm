{
  lib,
  stdenv,
  callPackage,
  zig_0_17,
  python3,
  pkg-config,
  wayland-scanner,
  makeWrapper,
  wrapGAppsNoGuiHook,
  autoPatchelfHook,
  xz,
  wayland,
  wayland-protocols,
  libxkbcommon,
  pixman,
  cairo,
  freetype,
  harfbuzz,
  fontconfig,
  cargo,
  rustc,
  rustPlatform,
  libheif,
  pango,
  libinput,
  pam,
  libpulseaudio,
  pulseaudio,
  pipewire,
  poppler,
  libarchive,
  libjpeg,
  libpng,
  libwebp,
  gnutls,
  libmicrohttpd,
  qrencode,
  giflib,
  libtiff,
  lcms2,
  readline,
  libtorrent-rasterbar,
  boost,
  openssl,
  glib,
  dbus,
  cups,
  libxcb,
  ffmpeg,
  libdrm,
  libGL,
  vulkan-loader,
  vulkan-headers,
  libva,
  xwayland,
  xdg-utils,
  shared-mime-info,
  hicolor-icon-theme,
  tzdata,
  systemd,
  glibc,
  dejavu_fonts,
  poppler_data,
}:

let
  wlroots = callPackage ./wlroots.nix { };
  pname = "rediwm";
  version = builtins.head (
    builtins.match ''.*\.version = "([^"]+)".*'' (builtins.readFile ../build.zig.zon)
  );
  src = lib.fileset.toSource {
    root = ../.;
    fileset = lib.fileset.unions [
      ../build.zig
      ../build.zig.zon
      ../build
      ../src
      ../protocol
      ../assets
      ../data
      ../po
      ../tests
      ../tools
      ../third_party
      ../LICENSE-MIT
      ../LICENSE-APACHE
    ];
  };
  # Zig and Cargo each get a verified package cache for offline builds.
  # SpaceboyRoss suggested using nixpkgs' zig.fetchDeps.
  # Update this hash whenever the .dependencies in build.zig.zon change (CI's
  # "hash mismatch" error prints the new value as "got").
  zigDeps = zig_0_17.fetchDeps {
    inherit pname version src;
    hash = "sha256-wWUzaz1grmsPxv5Uth3P8KgEY/XaDXNRrniF8c4IeGc=";
  };
in
stdenv.mkDerivation {
  inherit pname version src;

  strictDeps = true;
  cargoRoot = "src/svg";
  cargoDeps = rustPlatform.importCargoLock {
    lockFile = ../src/svg/Cargo.lock;
  };
  nativeBuildInputs = [
    zig_0_17
    cargo
    rustc
    rustPlatform.cargoSetupHook
    (python3.withPackages (ps: [ ps.pillow ]))
    dbus # Private bus for the storage transport fixture.
    glib # Isolated GSettings fixture tools.
    pkg-config
    wayland-scanner
    makeWrapper
    wrapGAppsNoGuiHook
    autoPatchelfHook
    xz # GNU tar -J delegates decompression to xz in the sandbox.
  ];
  dontWrapGApps = true;
  buildInputs = [
    # zig-wayland queries wayland-scanner.pc through the target pkg-config.
    wlroots
    wayland
    wayland-scanner
    wayland-protocols
    libxkbcommon
    pixman
    cairo
    freetype
    harfbuzz
    fontconfig
    pango
    libinput
    pam
    libpulseaudio
    pipewire
    poppler
    libarchive
    libjpeg
    libpng
    libwebp
    gnutls
    libmicrohttpd
    qrencode
    giflib
    libtiff
    lcms2
    readline
    libtorrent-rasterbar
    boost
    openssl
    glib
    cups
    libxcb
    ffmpeg
    libdrm
    libGL
    vulkan-loader
    vulkan-headers
    libva
  ]
  ++ wlroots.buildInputs; # wlroots.pc's Requires.private is needed for C headers too.

  # explicit_sync.c includes drm.h directly. It lives below include/libdrm,
  # which wlroots' shared-library pkg-config flags do not expose.
  env.NIX_CFLAGS_COMPILE = "-isystem ${lib.getDev libdrm}/include/libdrm";

  postPatch = import ./runtime-paths.nix {
    inherit
      lib
      tzdata
      systemd
      dejavu_fonts
      fontconfig
      poppler_data
      ;
  };

  configurePhase = ''
    runHook preConfigure
    export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-cache"
    mkdir -p "$ZIG_GLOBAL_CACHE_DIR"
    cp -R ${zigDeps} "$ZIG_GLOBAL_CACHE_DIR/p"
    chmod -R u+w "$ZIG_GLOBAL_CACHE_DIR"
    runHook postConfigure
  '';
  buildPhase = ''
    runHook preBuild
    zig build -Doptimize=ReleaseSafe -Dcpu=baseline -j"$NIX_BUILD_CORES" \
      -Dinstall-prefix="$out" --prefix "$out"
    for executable in rediwm rediwm-files-terminal; do
      needed=$(readelf -d "$out/bin/$executable")
      if printf "%s\n" "$needed" | grep -E "NEEDED.*(libgio-2\.0|libgobject-2\.0|libglib-2\.0|librsvg-2)"; then
        echo "Unexpected direct GNOME library dependency in $executable" >&2
        exit 1
      fi
    done
    if readelf -d "$out/bin/rediwm" | grep -E 'NEEDED.*(libjpeg|libwebp)'; then
      echo "Unexpected foreign image codec in the compositor" >&2
      exit 1
    fi
    zig build test-svg -Doptimize=ReleaseSafe -Dcpu=baseline -j"$NIX_BUILD_CORES"
    # Classic only supports GLES2/Vulkan and needs a real render node.
    # Run the full CPU-side Paint app, rendering, editing and codec tests
    # here; the two compositor-driven fixtures require a GPU and Classic
    # client-tree IPC, so retain them for hardware qualification.
    zig build test-paint -Doptimize=ReleaseSafe -Dcpu=baseline -j"$NIX_BUILD_CORES"
    test -x "$out/bin/rediwm-paint"
    "$out/bin/rediwm-paint" --help 2>&1 | grep -F 'Usage: rediwm-paint'
    zig build test-storage-transport test-clock test-gtk-window-controls test-terminal-scope test-terminal-scope-bus test-appimage-registration test-native-file-launch build-ui-tests -Doptimize=Debug -j"$NIX_BUILD_CORES"
    # Exercise the renderer fallback build in CI alongside the packaged binary.
    zig build rediwm -Dvulkan=false -Doptimize=ReleaseSafe -Dcpu=baseline -j"$NIX_BUILD_CORES" -Dinstall-prefix="$out"
    zig build test-scene-completion -Doptimize=ReleaseSafe -j"$NIX_BUILD_CORES"
    zig build build-scene-pass-tests -Doptimize=Debug -j"$NIX_BUILD_CORES"
    runHook postBuild
  '';
  installPhase = ''
    runHook preInstall
    # Login/account administration is configured by NixOS, not our installer.
    rm "$out/bin/rediwm-dm" "$out/bin/rediwm-accounts-helper" "$out/bin/rediwm-restart"
    rm "$out/share/polkit-1/actions/org.rediwm.accounts.policy"
    rm "$out/share/wayland-sessions/rediwm-release-safe.desktop"
    install -Dm644 data/rediwm-theme.xml "$out/share/mime/packages/rediwm-theme.xml"
    install -Dm644 LICENSE-MIT "$out/share/licenses/rediwm/LICENSE-MIT"
    install -Dm644 LICENSE-APACHE "$out/share/licenses/rediwm/LICENSE-APACHE"
    runHook postInstall
  '';
  postFixup = ''
    # Keep executables in bin/: the supervisor and clients find siblings and
    # ../share relative to /proc/self/exe, including when behind a wrapper.
    for program in "$out"/bin/*; do
      # The image worker opens libheif by name, when a HEIC or AVIF file comes.
      heifArgs=()
      case "''${program##*/}" in
        rediwm-image-decode)
          heifArgs=(--prefix LD_LIBRARY_PATH : "${lib.makeLibraryPath [ libheif ]}")
          ;;
      esac
      wrapProgram "$program" \
        "''${gappsWrapperArgs[@]}" \
        --prefix PATH : ${
          lib.makeBinPath [
            xwayland
            xdg-utils
            glib
            glibc # locale, spawned by the Region settings page.
            pulseaudio # paplay, resolved on PATH for event sounds.
          ]
        } \
        --suffix XDG_DATA_DIRS : "$out/share:${
          lib.makeSearchPath "share" [
            shared-mime-info
            hicolor-icon-theme
            dejavu_fonts
          ]
        }" \
        --set-default TZDIR ${tzdata}/share/zoneinfo \
        "''${heifArgs[@]}"
    done
  '';
  doInstallCheck = true;
  installCheckPhase = ''
    runHook preInstallCheck
    "$out/bin/rediwm-msg" --help > /dev/null
    python3 tests/svg_decode.py "$out/bin/rediwm-image-decode"
    python3 tests/photo_decode.py "$out/bin/rediwm-image-decode"
    python3 tests/bundled_sound_themes.py "$out/share/sounds"
    test -x "$out/bin/rediwm-session"
    grep -Fx "Exec=$out/bin/rediwm-session" "$out/share/wayland-sessions/rediwm.desktop"
    grep -Fx "TryExec=$out/bin/rediwm-session" "$out/share/wayland-sessions/rediwm.desktop"
    test ! -e "$out/bin/rediwm-dm"
    test ! -e "$out/share/polkit-1/actions/org.rediwm.accounts.policy"
    test -x ${lib.getExe' pulseaudio "paplay"}
    test -x ${lib.getExe' systemd "systemctl"}
    test -x ${lib.getBin glibc}/bin/locale
    test -r ${tzdata}/share/zoneinfo/zone.tab
    if readelf -d "$out/bin/.rediwm-files-wrapped" "$out/bin/.rediwm-images-wrapped" | grep -E "NEEDED.*(gdk_pixbuf|libglib)"; then
      echo "Files and Images must not link GdkPixbuf or GLib." >&2
      exit 1
    fi
    for theme in phinger-cursors-neumorph-light phinger-cursors-neumorph-dark phinger-cursors-neumorph-light-left phinger-neumorph-dark-left-inverted-hybrid; do
      test -r "$out/share/icons/$theme/manifest.hl"
      test -r "$out/share/icons/$theme/LICENSE"
      test -f "$out/share/icons/$theme/hyprcursors/default.hlc"
      test -f "$out/share/icons/$theme/cursors/default"
    done
    runHook postInstallCheck
  '';

  passthru = {
    providedSessions = [ "rediwm" ];
    inherit wlroots zigDeps;
  };
  meta = {
    description = "RediWM Wayland desktop";
    homepage = "https://github.com/oxydizer/rediwm";
    license = with lib.licenses; [ mit asl20 cc-by-sa-40 ofl cc0 ];
    platforms = [ "x86_64-linux" ];
    mainProgram = "rediwm";
  };
}
