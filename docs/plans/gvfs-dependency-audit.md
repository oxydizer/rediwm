# RediWM GVfs dependency audit

**Date:** 2026-12-06  
**Repository:** `oxydizer/rediwm`  
**Audit baseline:** `master` at `aa8600bbfcd528eb4a98c9edf4b2540fa7ccd78c`  
**Branch:** `fix/remove-gvfs-dependency`  
**Status:** Source audit completed to the extent described below; runtime and platform validation pending. No replacement implementation in this branch.

## 1. Goal and scope

Remove **mandatory GVfs runtime dependencies**, without conflating GVfs with the GLib, GIO, GSettings, GObject, GDBus, or freedesktop interfaces. Preserve existing local-file functions; document and retain supported remote paths and removable media access. This branch owns dependency auditing and non-Trash GVfs migration only.

**Ownership boundaries:** `feat/native-trash` owns Files/Desktop Trash operations and reusable filesystem safety primitives; Alex owns broader GIO replacement and Dock Trash integration. Coordinate code touching those areas before implementation. Do not create independent Trash code in this branch.

## 2. Observed runtime evidence from the handoff

On an Arch Linux system without GVfs, the reported diagnostic was:

```text
gio: trash:: Operation not supported
warning: Files Empty Trash: gio exited with wait status 0x100
```

Moving local files to Trash, permanently deleting selected Trash entries, and restoring them worked; `gio trash --empty`, `gio trash --list`, and `gio info trash:///` failed.

This confirms a broken GVfs-backed **virtual Trash view/emptying operation in the tested environment**. It does **not** show that all local GIO operations require GVfs, that `gio` itself requires GVfs, or that all platforms have the same failure.

## 3. Dependency inventory

Classifications are specific to *GVfs*, not to GLib/GIO presence.

| Area / source | Evidence and behavior | Classification | Owner / action |
| --- | --- | --- | --- |
| Empty Trash: `src/files/io_deletion.zig:152-165`, `src/files/ops.zig:119-128` | Spawn `gio trash --empty`; absence of GVfs makes the tested command fail despite `gio` being installed. Orphan sweep runs only after success in the worker. | **Mandatory** for the currently exposed Empty Trash operation | Native Trash; do not implement here |
| Files move-to-Trash: `src/files/io_deletion.zig:116-149`, `src/files/ops.zig:130-148` | Spawn `gio trash --` on local paths; this worked in the reported GVfs-free environment. Program-not-found and operation-not-supported are distinct errors. | **Independent** for tested local paths; per-volume behavior **unverified** | Native Trash |
| Trash view, restore, permanent delete: `src/files/trash.zig`, `src/files/app_trash.zig` | Native local `$XDG_DATA_HOME/Trash` files and metadata operations; documentation says per-volume Trash is not covered by this implementation. | **Independent** for home Trash; per-volume support **unverified** | Native Trash |
| Dock drag-to-Trash: `src/trash_drop.zig:157-171` | Asynchronous `gio trash` child from the compositor's DnD handling. | **Independent** for tested local move, GVfs requirement **unverified** for other mounts | Alex's Dock integration |
| Desktop drag/paste: `src/desktop/transfers.zig`, `src/desktop/AGENTS.md` | Primary desktop operations delegate to Files I/O service; inherited Trash behavior. | **Independent** except inherited Trash failure | Native Trash |
| Desktop fallback commands: `src/desktop/watcher.zig:1001-1011` | Worker has direct `gio trash` and `gio trash --empty` branches, distinct from delegated transfer jobs. Need establish reachability before removal. | **Mandatory** if Empty Trash path is reachable; otherwise **obsolete/unverified** | Native Trash coordination |
| Desktop D-Bus-activatable folder launching: `src/desktop/watcher.zig:902-918` | Uses `gio launch` if a configured desktop entry is D-Bus activatable and lacks `Exec`. This is a command-line GIO dependency, not proven GVfs. | **Independent** of GVfs; optional migration for Alex | Alex; preserve launch semantics |
| SSH key Trash action: `src/keys_helper.zig:172-187`, `src/keys_main.zig:45,64` | Calls `gio trash` for keys/possible companion files and gates UI on presence of `gio`. No GVfs-backed URI is used. | **Independent** for local paths on tested setup; special-file/mount behavior **unverified** | Coordinate with native Trash and Alex |
| Volume discovery/mount/unmount: `src/files/volumes.c:5,11-12,313-331`, `src/files/app_places.zig` | A dedicated GLib thread uses system-bus `org.freedesktop.UDisks2` and `Mount`/`Unmount` D-Bus methods. No GVfs service call found. | **Independent** of GVfs; UDisks2 availability remains conditional | Retain Linux service model, evaluate FreeBSD provider separately |
| MIME database: `src/mime_db.zig` | Native reader for freedesktop MIME database files; references GIO behavior as compatibility target. | **Independent** | No GVfs change |
| App association and launching: `src/files/associations.zig`, `src/files/appimage.zig` | `GAppInfo`, `GDesktopAppInfo`, `g_file_new_for_path`, MIME associations and local-file launches. No `trash:///` or GVfs-specific operations seen. | **Independent** of GVfs for inspected local-file flows; remote-URI launch behavior **unverified** | Alex's GIO replacement |
| Recent files: `src/files/recent.zig:63-81,105-126` | GLib bookmark file API; explicitly decodes **local** file URIs and skips remote ones. | **Independent** | Alex's broader GLib audit if applicable |
| Torrent: `src/files/torrent/helper.cpp`, `helper_session.cpp`, `helper_transfers.cpp` | GLib main loop and GDBus notification/systemd calls; Trash move implemented with native POSIX filesystem operations and GLib URI escaping; no GVfs backend found. | **Independent** | Keep helper and shared safety extraction under native Trash coordination |
| Terminal subprocess: `src/files/terminal/child.c:20-37` | GDBus calls systemd's `StartTransientUnit`; no GVfs service. | **Independent** | No GVfs change |
| Printing: `src/pdf/print.c` | GDBus calls `org.freedesktop.portal.Desktop` Print portal; portal backend is separate from GVfs. | **Independent** of GVfs; portal availability conditional | No GVfs change |
| Proxy: `src/network/proxy_gsettings.zig` | `org.gnome.system.proxy` schema access via GSettings with explicit schema checks. | **Independent** of GVfs; schema dependency separate | No GVfs change |
| File chooser: `src/files/app_chooser.zig`, `src/files/chooser.zig`, portal integration | RediWM Files implements chooser mode; no GVfs-specific scheme handling in inspected chooser. | **Independent** for local files; remote URI support **unverified** | Preserve existing chooser behavior |
| Clipboard and DnD URIs: `src/files/clipboard.zig:72-174`, `src/trash_drop.zig:145-153` | Explicit local `file://` decode, nonlocal entries skipped/rejected. No remote GIO VFS required. | **Independent**; remote URI handling is a capability limit, not a new regression | Document supported URI contract |
| Mount inspection: `src/platform/mounts.zig:197-303` | Reads Linux `/proc/self/mountinfo`; GVfs-FUSE appears only as a recognized example of a remote mount in comments/tests. | **Independent** | Keep handling of GVfs-FUSE mounts as optional existing filesystem mounts |
| Build: `build/apps.zig`, `build/support.zig`, `build/tests.zig`, `build/player.zig` | Link `gio-2.0`, `gobject-2.0`, `glib-2.0`; torrent helper uses `gio-unix-2.0`. These are GIO/GLib development libraries, **not** a GVfs package declaration. | **Independent** | Do not delete library links merely to remove GVfs |
| Arch packaging: `packaging/arch/PKGBUILD:10-55` | `glib2` and other build/runtime dependencies listed; **no `gvfs` package** in dependency lists. | **Independent**; no GVfs declaration to remove | Keep accurate GLib dependency |
| Installer: `scripts/install.sh`; release scripts | GLib development libraries and desktop portals present; no explicit GVfs installation requirement in inspected installer entries. | **Independent** | Verify other packaging providers in qualification |
| FreeBSD docs: `docs/freebsd-build.md:15-46` | `glib` provides GIO/GObject; no GVfs package specified. Linux UDisks2 architecture is not a FreeBSD guarantee. | **Independent** declaration; platform execution **unverified** | Coordinate with FreeBSD contributor |
| Tests: `TESTING.md`, `tests/keys_settings.py`, `tests/file_chooser.py` and other portal tests | Some tests use `GIO_USE_VFS=local` in scratch homes; this does not test the GVfs-backed `trash:///` namespace. | **Unverified** for without/with-GVfs matrix | Add isolated capability and failure tests in owning branches |
| Existing remote shares, MTP/PTP and network URI access | No GVfs-specific virtual backend support established by source search; paths on independently mounted FUSE/CIFS/NFS filesystems remain ordinary path operations. | **Unverified** for feature coverage; do not claim supported | Establish protocol-support matrix before any migration |

## 4. Key findings

1. The **only runtime-confirmed GVfs-dependent failure** is Empty Trash using `gio trash --empty` on the reported machine. That belongs to the native Trash branch.
2. **No explicit GVfs package or daemon requirement** was found in the inspected build, Arch packaging, installer or FreeBSD documentation. An absence of declarations is not a universal guarantee against indirect dependencies.
3. **GIO is not GVfs.** `GAppInfo`, `GDBus`, `GSettings`, basic `GFile` path objects, and `gio-unix-2.0` do not themselves establish a GVfs daemon dependency.
4. **UDisks2 is not GVfs.** Files uses a system-bus UDisks2 object manager for removable storage, not `GVolumeMonitor`'s GVfs backend. This architecture remains Linux-centric and needs separate FreeBSD qualification.
5. **Existing nonlocal URI support is intentionally limited.** Local file URIs and mounted filesystem paths are handled; there is not enough evidence to assert built-in `smb://`, `sftp://`, `mtp://` or `trash:///` browsing.
6. Independent program dependencies on the **`gio` executable** remain, including desktop D-Bus-activation fallback and the SSH key feature. Removing GVfs does not automatically remove those, nor does it require removing them.
7. The Torrent helper's GLib use and native Trash safety work should not be conflated; the shared filesystem safety extraction belongs to the native Trash branch.

## 5. Open checks before replacement design

- Trace all Desktop command producers to prove whether `watcher.zig`'s legacy `.trash`/`.empty_trash` fallback is reachable independently of `desktop/transfers.zig`.
- Test emptying an **isolated** Trash with and without GVfs, including a separate `XDG_DATA_HOME`, and never invoke destructive Trash commands on a real user profile.
- Validate `gio trash` behavior for ordinary local files, different filesystems and FreeBSD independently; do not infer this from the single Arch result.
- Check package-manager **transitive** GVfs requirements with the actual supported distributions, Nix closure and release artifacts. Package manifest scans cannot prove full runtime closure.
- Qualify UDisks2 missing/unreachable, mount authorization rejection, hot unplug, and FreeBSD platform alternatives.
- Test launch associations, DBusActivatable desktop entries, Open With, AppImage defaults, recent files, and open/save chooser with no GVfs service.
- Document a protocol matrix: local path, `file://`, pre-mounted NFS/CIFS/FUSE/SSHFS, raw `smb://`/`sftp://`, MTP/PTP, `trash:///`; mark unsupported where applicable.
- Compare system with GVfs installed versus absent, ensuring no asynchronous UI regression and no silent errors.
- Audit remaining installer, SteamOS and Nix build outputs during qualification to confirm indirect dependencies.

## 6. Qualification and safety gates

- Run `zig build`, `zig build -Doptimize=ReleaseSafe`, `zig build test`, `zig build test-files` on Linux; add FreeBSD build/target runs when available.
- Use temporary HOME/XDG directories, fake or isolated drives, and a private service bus where supported.
- Never empty the host's Trash or delete host files to qualify this task.
- No production code changes in this branch until the inventory and owner coordination are complete.

## 7. Stage 2 recommendation

Current evidence does **not** justify replacing GIO libraries or writing a remote filesystem backend in this branch. Native Trash should fix the confirmed Empty Trash failure; Alex should own GIO application launch replacement and Dock behavior. The GVfs-removal workstream should next verify capability closure, backward-compatible missing-service errors and regressions. Any distinct confirmed GVfs dependency outside those owners should receive a focused design before code changes.
