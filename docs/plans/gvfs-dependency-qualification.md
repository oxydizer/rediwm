# GVfs audit follow-up and qualification

Baseline: aa8600bbfcd528eb4a98c9edf4b2540fa7ccd78c. Audit only.

## Desktop reachability

src/desktop/app_actions.zig:66–74 opens the Empty Trash confirmation. Lines 314–319 dispatch confirmation to finishEdit; lines 359–369 enqueue .empty_trash or individual .trash/.delete commands. src/desktop/watcher.zig:1001–1011 executes gio trash --empty or gio trash -- directly. These are live command paths, not obsolete fallbacks. Desktop drag/paste uses the Files service separately. Native Trash must cover both paths. The Desktop failure is inferred from the identical command and reported Arch result, not independently reproduced.

## Packaging

nix/package.nix lists glib in buildInputs and the program wrapper PATH, not an explicit GVfs dependency. nix/module.nix configures GTK and wlr portals. scripts/make-deb.sh:63–74 derives dependencies from packages owning linked libraries; this cannot establish runtime daemon or executable closure. SteamOS bundle script and installer contain no explicit GVfs match. No package closure has been measured. Retain GLib and portal dependencies pending their separate ownership decisions.

## Protocol capability matrix

| Capability | Source assessment | Runtime gate |
| --- | --- | --- |
| Local absolute paths | Native path operations | Browse and mutate scratch files |
| file:/// and file://localhost/ | clipboard.zig:73–99 decodes local URIs | DnD, clipboard, chooser |
| Mounted NFS/CIFS/SSHFS/FUSE | Ordinary filesystem paths; mounts.zig recognizes remote mounts on Linux | Browse/copy on disposable mounts; disconnect behavior |
| Raw smb://, sftp://, mtp:// | No Files virtual backend established; SMB printer references are unrelated | Confirm explicit rejection or documented unsupported behavior |
| USB block devices | UDisks2 direct system-bus calls | Mount/unmount disposable device; missing service, denial, unplug |
| MTP/PTP devices | No dedicated provider established | Record unsupported or separately supported provider |
| trash:/// | Reported unsupported without GVfs | Native Trash owner must qualify replacement |
| FreeBSD storage | No Linux mountinfo guarantee; UDisks2 availability not assumed | Native platform tests and contributor review |

## Qualification matrix

Run on Linux without GVfs, Linux with GVfs, and FreeBSD where available. A local GIO VFS override is a useful additional test, not proof of package absence. Check package closure separately: Arch installed dependencies, Debian package dependencies and recommends, Nix runtime closure, SteamOS bundle and host requirements, FreeBSD package dependencies. Record exact distribution, versions and service availability.

Exercise local browse/create/copy/move/rename/delete; Desktop context-menu and drag/paste separately; Open With, default applications, D-Bus activation, AppImage registration, recent files, chooser, printing and proxy settings. Verify missing optional services do not block Files startup or UI. Run Debug and ReleaseSafe builds and existing test suites. Use isolated HOME/XDG directories and disposable mounts; never run empty-trash against a real profile or shared GVfs daemon. For destructive tests use an isolated user/session or VM and verify target containment.

## Disposition

No additional confirmed mandatory GVfs dependency outside native Trash found in inspected paths. Do not implement speculative replacements. Notify native Trash owner of Desktop command reachability; coordinate Keys local gio trash migration and Alex's Dock/GIO work. Runtime tests and actual dependency closures remain unqualified. No production changes.
