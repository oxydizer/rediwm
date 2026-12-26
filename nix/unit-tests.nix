{
  rediwm,
  lib,
  coreutils,
  dbus,
  dejavu_fonts,
  ffmpeg,
  git,
  makeFontsConf,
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
  env = old.env // {
    FONTCONFIG_FILE = makeFontsConf { fontDirectories = [ dejavu_fonts ]; };
    XDG_DATA_DIRS = "${shared-mime-info}/share";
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
    zig build test-secret-private-editor -Doptimize=ReleaseSafe -Dcpu=baseline -j"$NIX_BUILD_CORES"
    zig build test test-secret-private-editor --summary all -Dcpu=baseline -j"$NIX_BUILD_CORES"
    runHook postBuild
  '';
  installPhase = ''
    touch "$out"
  '';
  dontFixup = true;
  doInstallCheck = false;
})
