# Fedora third-party RPM

The verified release archive is built for `/usr/local`. It must not be
relocated into `/usr`. Build a separate ReleaseSafe tree for `/usr` and use
`rpm-build` on Fedora. The `--rpm` mode reuses the existing Fedora release
build, pinned private wlroots and runtime-path cleanup. The ordinary tarball
build is unchanged.

In a clean Fedora build container or equivalent throwaway environment:

```sh
dnf install -y rpm-build redhat-rpm-config git tar gzip python3 binutils findutils
sh scripts/release-build.sh fedora "$PWD/rpm-out" --rpm
```

This builds a third-party binary RPM, not an official Fedora repository or
source-RPM submission. The RPM is specific to the Fedora release used for
compilation; its `.fcNN` suffix records that version. `make-rpm.sh` stages the
same files as the existing session installer with `DESTDIR`, does not install
or enable `rediwm-dm`, and does not modify PAM or user settings. Private
bundled SONAMEs are filtered from RPM dependency capabilities while system ELF
requirements stay automatic. All project and installed dependency licenses
travel with the package.

Before publishing, run `verify-rpm.sh` with the resulting RPM in a **fresh,
disposable** Fedora container of the same version. It checks installation with
DNF, library resolution, installed CLI access as a normal user, package-owned
files and removal. Real desktop login and hardware behavior require a separate
physical Fedora test; a container pass is not that test.

After qualification, the package can be installed with `sudo dnf install
./rediwm-<version>-1.fc<release>.x86_64.rpm`. Select RediWM in the existing
display manager. Do not install over an old `/usr/local` manual setup: use the
backup-first uninstall procedure appropriate to that exact installation first.
