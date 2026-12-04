# Baseline Desktop DnD audit — first source pass

Baseline e81089aae22858d1236931066fc78b2a83768de7. Source evidence only; no live reproduction yet.

## Confirmed
- src/desktop/embedded.zig:536–573: empty space is link, prefers copy, dispatches empty value. Ctrl and native marker do not influence this path. src/desktop/watcher.zig:569–611 resolves null operation and executes link per URI; :722–726 calls symlink. This creates links without removing ordinary originals. A later invalid URI can leave earlier links behind.
- src/desktop_drop.zig:38–98 accepts URI list, negotiates action mask and sends drop; no native marker distinction. Fallback can select move for a copy preference. src/desktop/embedded.zig:345–347 finishes on worker flags.
- src/desktop/watcher.zig:548–611 sets success on queue submission (even empty lists). src/desktop/transfers.zig:136–151 submit returns void and may discard request on thread/allocation failure. Service connect/send/rejection and terminal results happen later; jobChanged:338 onward and lost/failQueued do not correlate with the Wayland target. Disconnect does not prove cancellation: accepted jobs can continue.
- src/files/client_dnd.zig:99–125 distinguishes native marker for folder moves; :171–232 finishes offer even on timeout, read/decode/allocation failure and before asynchronous canonical reply. src/files/app_requests.zig:352 onward can reject destination or submit transfer later.
- src/files/client_clipboard.zig:14–58 handles cancelled and dnd_finished identically; frees payload and releases optional staging lease, does not explicitly unlink ordinary drag sources. src/files/clipboard.zig:9–24 releases service resource for temporary export cleanup. Thus early finish can release staging before receiver consumes paths. Actual race and cleanup scope still require investigation.
- src/desktop/embedded_drag.zig:6–13 documents receiver ownership; :202 onward reads Ctrl for returning internal drag. Outbound callbacks and input cancellation need full follow-up.

## Hypotheses, not findings
- Archive staging cleanup may remove an advertised temporary source before transfer execution; this does not establish deletion of ordinary files.
- External move-capable sources may perform their own cleanup after successful finish, unlike native Files. Need external probe and actual action trace.
- A second operation or incorrect resource cleanup could explain ordinary source loss; no evidence yet identifies either.

## Next evidence
Trace I/O coordinator/executor move, trash, cancellation, staging disposal and job history; inspect input modifier and cancellation paths. Reproduce in isolated headless session with regular file and archive member separately. Record lstat, hashes, job IDs, protocol actions, and process-attributed unlink/rename syscalls. Do not treat missing source or dangling link alone as proof of actor. No production edits.
