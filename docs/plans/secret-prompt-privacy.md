# Protected local setup and unlock

## Scope and trust boundary

This is a test-only prerequisite. Run `zig build test-secret-vault` with Zig
0.17.0 in Debug and with `-Doptimize=ReleaseSafe`. Only the test root imports
the model. It combines host and editor in one address space to exercise ordering
with synthetic bytes. Never install it as the prompt. No production entry,
backend enforcement, service registration or change to disabled startup is included.

Choose compositor-owned presentation plus a private unprivileged editor.
A compositor-only editor would hold two full passwords in a large process
with diagnostics and many clients. An ordinary helper surface cannot prove
exclusive focus, stacking, provenance or capture exclusion. An app ID,
surface token, caller name and the window identifier in the
[Secret Service prompt protocol](https://specifications.freedesktop.org/secret-service/latest/prompts.html)
confer no authority. The existing app-kit fixture in secret_prompt_ui_fixture_main.zig
has reveal handling. Do not reuse that widget tree. Render only fixed local
labels, selected field and bounded bullets from prompt_mask.text (24 maximum).
Length up to that bound remains visible to a local observer.

The compositor already sees device input. Route only trusted physical seat
events through an exclusive dispatcher before bindings, client delivery,
key logging, IME, virtual input, automation or accessibility. Cancel grabs,
repeat, queued paste and composition. Suppress matching releases and reset
seat state before returning focus. No clipboard, reveal, selection, generic
text field or inspectable client. Reject foreign seats and synthetic sources
before translation. Wipe transient translation storage. A source enum in
the test is an assertion by the caller, never proof from a client.

The live editor should receive private device events via inherited descriptors,
translate locally, retain locked fields and return only bounded counts to
the renderer. No plaintext on compositor IPC, D-Bus, argv, environment,
logs or disk. The one secret-bearing transfer is the existing dedicated
anonymous submission pipe directly to the worker. Close unrelated descriptors,
disable dumps and tracing, fail closed on lock allocation failure, wipe the
frame on every exit and destroy the editor on cancellation. Review same-UID
process access and device injection before deployment. Kernel compromise
and physical cameras are outside this design.

## Proposed agreement with the session owner

1. Only an explicit trusted shell action in the verified normal unlocked
   desktop can request a fresh private worker ticket. Never take a login
   password. A client request can wait or be dismissed. The worker checks
   store presence, setup confirmation and policy in local_prompt.Controller.
   Unlock takes one password and must never create or reset a missing store.
2. Bind one worker lifetime, session, seat, mode and generation to a private
   single-use channel. Never serialize Permit or Read. These are callback
   tags inside a trusted host. Keep its address stable and drain callbacks
   before destruction. Restart requires a new host after retirement.
   Serialize all decisions on the compositor loop. Observe the earlier
   worker deadline and local monotonic timeout, including while sealing.
3. Freeze stable output slots (reject zero or over 64). Begin invalidates
   previous reads immediately. Check acquire before every read and publish
   before delivery, including asynchronous completions. Stop streams and
   drain pending exports, establish exclusive focus and disable competing
   planes before sealed. If any step fails, revoke without showing anything.
4. On focus or authority loss, disconnect, topology change, lock, suspend,
   cancellation, timeout or submission, wipe and detach synchronously.
   Invalidate the worker ticket on loss even if a pipe write raced it.
   Submission is never proof of authentication. The worker must reject stale
   results. Session resume cannot restore authority.
5. Keep exports inhibited through retirement. Require a prompt-free replacement
   presented on every affected head AND destruction of retained resources,
   including GPU copies, cached previews and inspection replies. Bind each
   completion to its original permit, head and unique outstanding submission.
   Reject reused or ambiguous serials and retry discarded frames. No timeout
   release. If a head disappears without proof, remain closed until trusted
   teardown. Resume only under all existing session restrictions.

## Backend audit and required integration tests

* Classic session/lock.zig already cancels grabs, previews, recording,
  inspection waiters and extra protocols. Reuse those operations without
  faking a lock. Check capture/manager.zig session admission and stopAll,
  pending screencopy in output/frame.zig, capture/recording.zig,
  taskbar/preview.zig, IPC handlers, event subscribers and ClientInspection
  replies. Keyboard.zig must divert physical keys before normal dispatch.
  Pair handlePresent success with output identity and commit_seq (u32,
  zero valid after wrap). A successful commit alone is insufficient.
* Clint native_lock.zig and native_desktop_session.zig already announce
  lock, reset input and retire screenshots, paste and recording.
  Cover native_capture.zig stop and capture_epoch, native_capture_session.zig
  admission and Source.locate, pending native_screenshot tickets,
  native_recording retirement and native_clipboard. Audit shell previews,
  native_desktop_panel inspection and taskbar snapshots. Disable bypass
  and overlays in native_shell_windows and native_kms_output. Require a
  nonzero per-head presentation identity tied to actual completion. The
  u64 test ticket is a proposed adapter contract, not a KMS guarantee.

The two model instantiations test synthetic setup and unlock via the real
pipe reader, mask-only views, input wiping, replay, stale read rejection,
loss and multi-head completion. Neither drives a compositor. Before enabling
either backend, use disposable sessions and a private service fixture.
Start recording, screenshot, preview, screencopy and inspection requests
before entry, while visible, after dismissal and across delayed flips.
Use a distinctive synthetic pattern behind the mask and synthetic keystrokes.
Assert no new reads, callbacks, frames, metadata or observer keys escape
during exclusion, including stale work released after retirement. Verify
clean output on both heads before fresh reads succeed. Repeat with injection,
focus theft, lock, hotplug, worker death and failed flips. Inspect logs and
captured buffers for both the pattern and sentinel. Test private libsecret
store, lock, unlock and retrieval across restarts before any separately
authorized disposable Signal trial. Never substitute basic storage.
