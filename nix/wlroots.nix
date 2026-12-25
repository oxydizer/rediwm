{ wlroots_0_20, fetchurl, glslang, vulkan-loader, vulkan-headers }:

# Match scripts/build-wlroots.sh, including RediWM's local patches. Nix
# supplies the dependencies; Meson must never download fallback subprojects.
wlroots_0_20.overrideAttrs (old: {
  version = "0.20.2";
  src = fetchurl {
    # The release file, not GitLab's /-/archive/: that one is generated, and
    # GitLab sometimes answers with the bzip2 archive under the .tar.gz name.
    url = "https://gitlab.freedesktop.org/wlroots/wlroots/-/releases/0.20.2/downloads/wlroots-0.20.2.tar.gz";
    sha256 = "80c567d2ed4efb2cfa6b077f22c7a710d9c78ba4e185a75e8694001114af0733";
  };
  patches = (old.patches or [ ]) ++ [
    ../patches/wlroots/0001-repair-window-titles.patch
    ../patches/wlroots/0003-synchronize-vulkan-attachment-loads.patch
    ../patches/wlroots/0004-check-vulkan-plane-backing.patch
  ];
  outputs = [ "out" ];
  nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ [ glslang ];
  buildInputs = (old.buildInputs or [ ]) ++ [ vulkan-loader vulkan-headers ];
  mesonFlags = (old.mesonFlags or [ ]) ++ [
    "-Dexamples=false"
    "-Dbackends=drm,libinput,x11"
    "-Drenderers=gles2,vulkan"
    "-Dsession=enabled"
    "-Dcolor-management=enabled"
    "-Dlibliftoff=disabled"
  ];
  # Nixpkgs normally copies example executables to a separate output.
  postFixup = "";
})
