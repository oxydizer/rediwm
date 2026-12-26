{ rediwm, python3, coreutils, gnugrep, lib, makeFontsConf, dejavu_fonts, writeShellApplication }:
let
  fixture = rediwm.overrideAttrs (old: {
    pname = "rediwm-private-classic-capture";
    postPatch = old.postPatch + ''
      touch .classic-capture-scratch
      ${python3}/bin/python3 tests/classic_capture/instrument.py .
      zig fmt --check src/classic_fixture.zig src/output/frame.zig src/screenshot/capture.zig src/main.zig
    '';
    buildPhase = ''
      runHook preBuild
      zig build install-compositor test-classic-prompt-capture -Doptimize=ReleaseSafe \
        -Dcpu=baseline -Dvulkan=false -j"$NIX_BUILD_CORES" --prefix "$out" -Dinstall-prefix="$out"
      runHook postBuild
    '';
    installPhase = ''
      test -x "$out/bin/rediwm"
    '';
    postFixup = "";
    doInstallCheck = false;
  });
in
writeShellApplication {
  name = "classic-capture-fixture";
  runtimeInputs = [ coreutils gnugrep ];
  text = ''
    fixture_bin=${fixture}/bin/rediwm
    fixture_share=${rediwm}/share
    fixture_fonts=${makeFontsConf { fontDirectories = [ dejavu_fonts ]; }}
    fixture_path=${lib.makeBinPath [ coreutils ]}
  '' + builtins.readFile ../tests/classic_capture/run.sh;
}
