{
  stdenv,
  zig_0_17,
  cargo,
  rustc,
  rustPlatform,
  python3,
  pkg-config,
  wayland-scanner,
  autoPatchelfHook,
  xz,
  wayland,
  wayland-protocols,
  pixman,
  libxkbcommon,
  cairo,
  freetype,
  harfbuzz,
  fontconfig,
  libjpeg,
  libpng,
  libwebp,
  giflib,
  libtiff,
  lcms2,
  libGL,
  libgbm,
  ffmpeg,
  libva,
  libdrm,
  vulkan-loader,
  vulkan-headers,
  libinput,
  libxcb,
  libxau,
  pam,
  libpulseaudio,
  pipewire,
  seatd,
  systemd,
  source,
  version,
  zigDeps,
  lane,
}:

# A separate build closure: do not inherit the production package's inputs
# (in particular wlroots and its private dependencies).
assert builtins.elem lane [ "debug" "release-safe" "gles" "vulkan" ];
stdenv.mkDerivation {
  pname = "rediwm-native-compositor-${lane}-check";
  inherit version lane;
  src = source;
  strictDeps = true;
  # The native compositor uses the same offline, lockfile-pinned SVG
  # renderer as next. Do not pull the previous librsvg stack back in.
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
    pkg-config
    wayland-scanner
    ffmpeg
    autoPatchelfHook
    xz
  ];
  buildInputs = [
    wayland
    wayland-scanner
    wayland-protocols
    pixman
    libxkbcommon
    cairo
    freetype
    harfbuzz
    fontconfig
    libjpeg
    libpng
    libwebp
    giflib
    libtiff
    lcms2
    libGL
    libgbm
    ffmpeg
    libva
    libdrm
    vulkan-loader
    vulkan-headers
    libinput
    libxcb
    libxau
    pam
    libpulseaudio
    pipewire
    seatd
    systemd
  ];

  configurePhase = ''
    runHook preConfigure
    export HOME="$TMPDIR/home"
    export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-cache"
    mkdir -p "$HOME" "$ZIG_GLOBAL_CACHE_DIR"
    cp -R ${zigDeps} "$ZIG_GLOBAL_CACHE_DIR/p"
    chmod -R u+w "$ZIG_GLOBAL_CACHE_DIR"
    if pkg-config --exists wlroots-0.20; then
      echo "Unexpected wlroots development dependency"
      exit 1
    fi
    runHook postConfigure
  '';

  buildPhase = ''
    runHook preBuild
    # The standalone Makefile invokes zig build-exe directly. Use the
    # store's interpreter and preserve the pkg-config library search paths.
    export ZIG_FLAGS="-feach-lib-rpath --dynamic-linker ${stdenv.cc.bintools.dynamicLinker}"
    check_linked() {
      local binary loader linked
      for binary in "$@"; do
        loader="$(readelf -lW "$binary" | sed -n 's/.*Requesting program interpreter: \([^]]*\)\].*/\1/p')"
        test -x "$loader"
        linked="$("$loader" --list "$binary")"
        printf '%s\n' "$linked"
        if printf '%s\n' "$linked" | grep -Ei 'wlroots|not found'; then
          echo "Unexpected dependency in $binary"
          exit 1
        fi
      done
    }

    echo "Native qualification lane: $lane"
    if [ "$lane" = debug ] || [ "$lane" = release-safe ]; then
      make -j"$NIX_BUILD_CORES" -C tests/native_scene nested input-preferences motion-precision touch-mapping
      if [ "$lane" = debug ]; then
        mode=Debug
        zig test src/config/types.zig
      else
        mode=ReleaseSafe
      fi
      zig build -Dnative-desktop=pixman -Doptimize="$mode" -Dcpu=baseline test-clipboard-pipe test-dbus-auth test-native-desktop-properties test-native-start-view test-native-notification-model test-native-notification-center test-native-power-actions test-native-power-menu test-native-emoji test-native-calendar test-native-audio-service test-native-volume test-native-brightness test-native-osd test-native-media test-native-settings test-native-capture-clipboard test-native-screenshot-worker test-native-screenshot-picker test-native-screenshot-preference test-native-capture-receipt test-native-capture-tooltip test-native-capture-multihead test-native-recording-receipt test-native-recording-manager test-native-recording-controls test-native-battery test-native-network-host test-native-network-view test-native-power-profiles test-native-keyboard-group test-native-input-sources test-native-session-launch test-native-autostart test-native-pointer-preferences test-native-strict-dwt test-native-workspaces test-native-shortcuts test-native-snap-model test-native-shell-ime test-native-transfer-subscriber test-native-tray-service
      # Socket-free renderer/server/X11 replays. These intentionally retain
      # their independent driver-call records and require no GPU or X server.
      make -C src/native out="../../zig-out/native-replay-ci-$mode" \
        ZIG_FLAGS="$ZIG_FLAGS -O $mode" test-server test-shell test-gles test-vulkan test-xlaunch test-xwm test-xselection
      prefix="zig-out/native-ci-$mode"
      zig build -Dnative-desktop=pixman -Dnative-kms=true -Dnative-xwayland=true -Dnative-auth=true -Doptimize="$mode" -Dcpu=baseline \
        -j"$NIX_BUILD_CORES" --prefix "$prefix"
      autoPatchelf "$prefix/bin"
      test -x "$prefix/bin/rediwm-image-decode"
      if readelf -d "$prefix/bin/rediwm-native-desktop" | grep -E 'NEEDED.*(libjpeg|libwebp)'; then
        echo "Unexpected foreign image codec in the native compositor"
        exit 1
      fi
      python3 tests/svg_decode.py "$prefix/bin/rediwm-image-decode"
      python3 tests/photo_decode.py "$prefix/bin/rediwm-image-decode"
      python3 tests/native_scene/smoke.py zig-out/native-scene --nested \
        --desktop "$prefix/bin/rediwm-native-desktop"
      check_linked zig-out/native-scene/rediwm-native-{headless,nested} "$prefix/bin/rediwm-native-desktop"
    fi

    if [ "$lane" = release-safe ]; then
      # Compile the same standalone recorder shipped with the native app bundle.
      zig build -Dnative-desktop=pixman -Dnative-recorder=true -Doptimize=ReleaseSafe -Dcpu=baseline --prefix zig-out/native-recorder-ci recorder
      autoPatchelf zig-out/native-recorder-ci/bin
      zig-out/native-recorder-ci/bin/rediwm-recorder --help
      REDIWM_NATIVE_RECORDING_TEST_EXE="$PWD/zig-out/native-recorder-ci/bin/rediwm-recorder" \
        zig build -Dnative-desktop=pixman -Dnative-recorder=true -Doptimize=ReleaseSafe -Dcpu=baseline test-native-recording-real
      # No render nodes or connectors are needed. Run the simulated KMS
      # mixed-scale cases and compile the hardware-capable renderer variants.
      python3 tests/native_scene/kms.py --mixed-scale-only \
        zig-out/native-ci-ReleaseSafe/bin/rediwm-native-desktop
      python3 tests/native_scene/kms.py --input-only \
        zig-out/native-ci-ReleaseSafe/bin/rediwm-native-desktop
      python3 tests/native_scene/kms.py --rotations-only \
        zig-out/native-ci-ReleaseSafe/bin/rediwm-native-desktop
    fi

    if [ "$lane" = gles ] || [ "$lane" = vulkan ]; then
      renderer="$lane"
      make -j"$NIX_BUILD_CORES" -C src/native renderer="$renderer" all nested
      zig build -Dnative-desktop="$renderer" -Dnative-kms=true \
        -Dnative-session=true -Dnative-xwayland=true -Dnative-auth=true -Doptimize=ReleaseSafe -Dcpu=baseline -j"$NIX_BUILD_CORES" \
        --prefix "zig-out/native-ci-$renderer"
      autoPatchelf "zig-out/native-ci-$renderer/bin"
      test -x "zig-out/native-ci-$renderer/bin/rediwm-image-decode"
      if readelf -d "zig-out/native-ci-$renderer/bin/rediwm-native-desktop" | grep -E 'NEEDED.*(libjpeg|libwebp)'; then
        echo "Unexpected foreign image codec in the native compositor"
        exit 1
      fi
      if [ "$renderer" = gles ]; then
        python3 tests/native_scene/supervised_launch.py zig-out/native-ci-gles/bin/rediwm-native-session --with-xwayland
      fi
      check_linked zig-out/native-"$renderer"/rediwm-native-{headless,nested} "zig-out/native-ci-$renderer/bin/rediwm-native-desktop"
    fi
    echo "Native qualification lane PASS: $lane"
    runHook postBuild
  '';

  installPhase = ''
    mkdir -p "$out"
    echo "Native compositor qualification passed: $lane" > "$out/result"
  '';
}
