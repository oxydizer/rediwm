{
  rediwm,
  lib,
  coreutils,
  dbus,
  dejavu_fonts,
  ffmpeg,
  git,
  glib,
  libsodium,
  makeFontsConf,
  openssl,
  qpdf,
  shared-mime-info,
}:

# `zig build test` in the package's own build environment. It is apart from the
# package so that installing RediWM never compiles or runs the test suite.
rediwm.overrideAttrs (old: {
  pname = "rediwm-unit-tests";
  # Tests that miss git, ffmpeg or qpdf skip themselves instead of failing.
  nativeBuildInputs = old.nativeBuildInputs ++ [
    dbus # A private bus for the storage tests.
    ffmpeg
    git
    qpdf
  ];
  # Vault fixtures are not installed. Keep crypto development inputs in
  # this test-only derivation; do not add sodium to the desktop closure.
  buildInputs = old.buildInputs ++ [ libsodium ];
  env = old.env // {
    FONTCONFIG_FILE = makeFontsConf { fontDirectories = [ dejavu_fonts ]; };
    XDG_DATA_DIRS = "${shared-mime-info}/share";
    # ctypes.util.find_library may rely on ldconfig outside the Nix store.
    # Pin the independent fixture client libraries, not the provider.
    REDIWM_TEST_LIBCRYPTO = "${lib.getLib openssl}/lib/libcrypto.so.3";
    REDIWM_TEST_LIBGIO = "${lib.getLib glib}/lib/libgio-2.0.so.0";
  };
  # The build sandbox has /bin/sh, but none of the other programs in /bin.
  postPatch = old.postPatch + ''
    grep -rlE --include='*.zig' '"/bin/(sleep|true)"' src |
      xargs sed -i -E 's#"/bin/(sleep|true)"#"${lib.getBin coreutils}/bin/\1"#g'
  '';
  buildPhase = ''
    runHook preBuild
    export HOME="$TMPDIR/home"
    mkdir -p "$HOME"
    zig build test --summary all -Dcpu=baseline -j"$NIX_BUILD_CORES"
    # Explicit security qualification: aggregate `test` does not execute
    # these linked vault and real private-bus/owned-child fixture steps.
    # A sandbox without procfs, private bus sockets or locked memory fails
    # the gate; do not skip or substitute a live session bus.
    test -d /proc/self/fd
    zig build test-native-workspace-loader test-secret-vault test-secret-vault-controlled test-secret-vault-supervised test-secret-vault-session-loop test-secret-provider-probe test-secret-authority-observation test-secret-authority-grant test-secret-authority-observer test-secret-private-editor test-classic-prompt-capture --summary all -Doptimize=Debug -Dcpu=baseline -j"$NIX_BUILD_CORES"
    zig build test-native-workspace-loader test-secret-vault test-secret-vault-controlled test-secret-vault-supervised test-secret-vault-session-loop test-secret-provider-probe test-secret-authority-observation test-secret-authority-grant test-secret-authority-observer test-secret-private-editor test-classic-prompt-capture --summary all -Doptimize=ReleaseSafe -Dcpu=baseline -j"$NIX_BUILD_CORES"
    runHook postBuild
  '';
  installPhase = ''
    touch "$out"
  '';
  dontFixup = true;
  doInstallCheck = false;
})
