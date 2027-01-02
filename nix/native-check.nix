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
  libsodium,
  openssl,
  libsecret,
  libwebp,
  giflib,
  libtiff,
  lcms2,
  libGL,
  libgbm,
  ffmpeg,
  dbus,
  glib,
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
    (python3.withPackages (ps: [ ps.pillow ps.pygobject3 ]))
    pkg-config
    wayland-scanner
    ffmpeg
    dbus
    libsecret # secret-tool, for the installed provider regression.
    glib # gdbus is a private-bus test tool, not a compositor link dependency.
    systemd # busctl is a private-bus test tool; strictDeps needs it on PATH.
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
    libsodium
    openssl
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
      python3 tests/audio_fixture_policy_test.py
      make -j"$NIX_BUILD_CORES" -C tests/native_scene nested input-preferences motion-precision touch-mapping
      if [ "$lane" = debug ]; then
        mode=Debug
        zig test src/config/types.zig
      else
        mode=ReleaseSafe
      fi
      zig test -O "$mode" src/native_cursor_geometry.zig
      zig test -lc -O "$mode" src/native_cursor_trace.zig
      zig build -Dnative-desktop=pixman -Doptimize="$mode" -Dcpu=baseline \
        test-clipboard-pipe test-dbus-auth test-native-session-launch test-native-suite test-native-strict-dwt test-native-settings-portal-bus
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
      check_linked zig-out/native-scene/rediwm-native-{headless,nested} "$prefix/bin/rediwm-native-desktop" "$prefix/bin/rediwm-secret-service"
    fi

    if [ "$lane" = release-safe ]; then
      # Exercise the installed worker on a disposable private bus, using libsecret.
      python3 tests/secret_provider.py zig-out/native-ci-ReleaseSafe/bin/rediwm-secret-service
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
      # The login manager, on a private bus with a fake peer. The path of this
      # Clint holds only fake power tools; the fixture fails without them.
      GI_TYPELIB_PATH="${glib.out}/lib/girepository-1.0" python3 tests/native_scene/kms.py --power \
        zig-out/native-ci-ReleaseSafe/bin/rediwm-native-desktop
      # The real Settings process against the same simulated hardware. This
      # builds only that app: the others need libraries this closure lacks.
      zig build -Dnative-desktop=pixman -Dnative-kms=true -Dnative-apps=true -Dnative-test-waits=true -Dnative-test-input=true -Dnative-test-capture=true -Doptimize=ReleaseSafe -Dcpu=baseline \
        --prefix zig-out/native-settings-ci native-settings-app
      autoPatchelf zig-out/native-settings-ci/bin
      # The wallpaper waits need the real sibling image worker; fail here
      # rather than spending the timeout on an image that cannot be decoded.
      test -x zig-out/native-settings-ci/bin/rediwm-image-decode
      check_linked zig-out/native-settings-ci/bin/rediwm-{native-desktop,settings,image-decode}
      REDIWM_TEST_WINDOW_WAITS=1 REDIWM_TEST_MOTION_IPC=1 REDIWM_TEST_SCREENSHOT_IPC=1 python3 tests/native_scene/kms.py --settings-only \
        zig-out/native-settings-ci/bin/rediwm-native-desktop
      REDIWM_TEST_BACKEND=clint REDIWM_TEST_RENDERER=pixman \
        REDIWM_TEST_CLINT_BINARY="$PWD/zig-out/native-settings-ci/bin/rediwm-native-desktop" \
        python3 tests/native_scene/ipc_suite_smoke.py
      # Keep the original live sender connected beyond the temporary preview.
      REDIWM_TEST_RENDERER=pixman \
        REDIWM_TEST_CLINT_BINARY="$PWD/zig-out/native-settings-ci/bin/rediwm-native-desktop" \
        python3 tests/native_scene/notifications_ipc.py --retention-only
      # Verify square and rounded maximized frames from the actual theme radius.
      REDIWM_TEST_BACKEND=clint REDIWM_TEST_RENDERER=pixman \
        REDIWM_TEST_CLINT_BINARY="$PWD/zig-out/native-settings-ci/bin/rediwm-native-desktop" \
        python3 tests/native_scene/window_outline.py maximized_square maximized_rounded focus_outline
      # One live-client regression combines delayed content, fractional opacity
      # and an enlarged viewport with an unpainted edge. Reuse the same binary.
      REDIWM_TEST_BACKEND=clint REDIWM_TEST_RENDERER=pixman \
        python3 tests/scrolling_seam_desync.py --binary "$PWD/zig-out/native-settings-ci/bin/rediwm-native-desktop" \
          --opaque-short --opacity-transition --transparent-advance
    fi

    if [ "$lane" = gles ] || [ "$lane" = vulkan ]; then
      renderer="$lane"
      make -j"$NIX_BUILD_CORES" -C src/native renderer="$renderer" all nested
      # The GLES prefix owns the shared recorder. Leave standalone Vulkan unchanged.
      recorder=false
      if [ "$renderer" = gles ]; then recorder=true; fi
      zig build -Dnative-desktop="$renderer" -Dnative-kms=true -Dnative-recorder="$recorder" \
        -Dnative-session=true -Dnative-xwayland=true -Dnative-auth=true -Doptimize=ReleaseSafe -Dcpu=baseline -j"$NIX_BUILD_CORES" \
        --prefix "zig-out/native-ci-$renderer"
      autoPatchelf "zig-out/native-ci-$renderer/bin"
      # Exercise the same shared taskbar/popup material policy against each
      # actual linked adapter. The fixture uses synthetic flags, not a GPU.
      zig build -Dnative-desktop="$renderer" -Dnative-kms=true -Dnative-recorder="$recorder" \
        -Dnative-session=true -Dnative-xwayland=true -Dnative-auth=true -Doptimize=ReleaseSafe -Dcpu=baseline -j"$NIX_BUILD_CORES" \
        --prefix "zig-out/native-ci-$renderer" test-native-taskbar-raster
      test -x "zig-out/native-ci-$renderer/bin/rediwm-image-decode"
      if readelf -d "zig-out/native-ci-$renderer/bin/rediwm-native-desktop" | grep -E 'NEEDED.*(libjpeg|libwebp)'; then
        echo "Unexpected foreign image codec in the native compositor"
        exit 1
      fi
      if [ "$renderer" = gles ]; then
        # Reuse the actual default installation. Only the fixture's private
        # directory substitutes fake children for the two compositor names.
        bin=zig-out/native-ci-gles/bin
        test -x "$bin/rediwm-native-session"
        test -x "$bin/rediwm-native-desktop"
        test ! -e "$bin/rediwm-native-desktop-vulkan"
        test -x "$bin/rediwm-recorder"
        check_linked "$bin/rediwm-native-session" "$bin/rediwm-recorder"
        readelf -d "$bin/rediwm-native-desktop" > gles.dynamic
        grep -E 'NEEDED.*\[libGLESv2\.so' gles.dynamic
        if grep -E 'NEEDED.*\[libvulkan\.so' gles.dynamic; then exit 1; fi
        python3 tests/native_scene/supervised_launch.py "$bin/rediwm-native-session" \
          --with-xwayland --with-vulkan-sibling
      else
        # Preserve ordinary Vulkan replay. Build only the physical sibling
        # into its own prefix, using the same archive and Zig cache.
        zig test -O ReleaseSafe src/native_vulkan_match.zig
        stage=zig-out/native-ci-vulkan-sibling
        test ! -e "$stage"
        zig build -Dnative-desktop=vulkan -Dnative-kms=true -Dnative-vulkan-sibling=true -Dnative-recorder=true \
          -Dnative-session=true -Dnative-xwayland=true -Dnative-auth=true -Doptimize=ReleaseSafe -Dcpu=baseline -j"$NIX_BUILD_CORES" \
          --prefix "$stage" native-vulkan-sibling
        sibling="$stage/bin/rediwm-native-desktop-vulkan"
        test -x "$sibling"
        test ! -e "$stage/bin/rediwm-recorder"
        test ! -e "$stage/bin/rediwm-native-session"
        test ! -e "$stage/bin/rediwm-native-desktop"
        autoPatchelf "$stage/bin"
        check_linked "$sibling"
        readelf -d "$sibling" > sibling.dynamic
        grep -E 'NEEDED.*\[libvulkan\.so' sibling.dynamic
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
