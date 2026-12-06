# Optional service failure audit

Source baseline: aa8600bbfcd528eb4a98c9edf4b2540fa7ccd78c, inspected on fix/remove-gvfs-dependency. Static audit, no runtime qualification.

| Component | Evidence | Disposition |
| --- | --- | --- |
| UDisks2 | volumes.c:325–357 creates manager on worker; loop runs even if manager null; 295–314 returns Gone for absent object; app_places.zig:530–599 handles results | Test absent service, startup failure, restart and unplug. Initial manager construction failure has no retry in inspected loop. Do not confuse with owner restart on an existing manager. |
| GSettings | proxy_gsettings.zig:29–35 checks four schemas; 55–59 returns defaults; 83–125 write returns if unavailable and ignores setter return values | No missing-schema abort on inspected paths. Trace UI availability and persistence feedback before proposing changes. |
| Print portal | pdf/print.c:99–131 reports bus closure and method failure; 155–158 handles missing session bus | Test missing backend and service disappearance after request acceptance. Response lifetime not qualified. |
| Clipboard | clipboard.zig:73–99 rejects nonlocal/invalid URI; 165–181 silently skips invalid entries | Mixed local/remote selection can be reduced silently. Trace cut/paste ownership and user feedback; do not claim data loss without evidence. |
| Files Trash | io_deletion.zig:118–165 distinguishes missing executable and command failure; 103–113 maps outcomes | Native Trash workstream. Test absent gio and nonzero status. |
| Desktop Trash | watcher.zig:1002–1010 propagates spawn/wait failures; 596–598 reports execution errors | Native Trash workstream. Test context-menu and DnD separately. |
| Keys | keys_main.zig:43–64 probes gio independently of inventory | Verify UI capability gate and runtime failure; coordinate migration separately. |

## Qualification

Use isolated profiles and disposable files. Do not remove system packages on a live workstation. Test absence of each service independently, then combined absence in a VM. Record startup, UI responsiveness, status feedback, operation outcome and recovery after service restoration. Test unsupported-only and mixed local/remote clipboard selections, copy and cut separately. Verify no unrequested source removal. Test GSettings missing schemas and read-only/failing backend; compare displayed settings with persisted values. Test print portal absence and disappearance after a handle is returned. Test UDisks2 absent at startup and restored later, separately from restart after successful initialization.

## Scope

No new mandatory GVfs dependency identified. These are optional-service robustness findings, not justification to replace GIO. Keep production changes separate from native Trash and Alex's GIO work. UI call-site tracing for proxy and clipboard and runtime fault injection remain open. No production code changed.
