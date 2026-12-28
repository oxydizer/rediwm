# Third-party binary RPM generated from a Fedora-built /usr ReleaseSafe tree.
# The source compiler is run by scripts/release-build.sh before rpmbuild.
%global debug_package %{nil}
%global _build_id_links none
# Private dlopen plugins/wlroots are not system libraries. Filter their exact
# capabilities, keeping the automatic versioned dependencies of their imports.
%global __provides_exclude_from ^/usr/lib/rediwm(/.*)?$
%global __requires_exclude %{rediwm_private_requires}
Name: rediwm
Version: %{rediwm_version}
Release: 1%{?dist}
Summary: Independent Wayland desktop environment
License: MIT OR Apache-2.0
URL: https://github.com/oxydizer/rediwm
Source0: rediwm-payload.tar.gz
Source1: rediwm-files
ExclusiveArch: x86_64
Requires: xorg-x11-server-Xwayland
Requires: xdg-desktop-portal
Requires: xdg-desktop-portal-wlr
Requires: xdg-desktop-portal-gtk
Requires: mesa-dri-drivers
Requires: squashfs-tools
Recommends: polkit

%description
RediWM is an independent Wayland desktop with its own shell, window
management, toolkit and native apps. This third-party RPM installs a session
alongside the existing desktop. It does not enable a display manager or
modify PAM configuration.

%prep
# Source0 is the already-staged release payload, not an upstream source tarball.

%build
# The ReleaseSafe source build is performed by scripts/release-build.sh.

%install
mkdir -p "%{buildroot}"
tar -xzf "%{SOURCE0}" -C "%{buildroot}"

%files -f %{SOURCE1}
%defattr(-,root,root,-)
