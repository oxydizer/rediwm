# Mixer target integrity

Status: Stage 2B in progress. Owner accepted all four policies on 2026-12-08; runtime qualification remains mandatory before explicit command migration. Debug compositor build passed at f0365407; the shutdown hardening commit remains unqualified.

## Contract
Hardware keys resolve the dynamic default at execution; mixer gestures retain the displayed explicit target. No fallback to replacement objects. Backend state is authoritative. Admission is not confirmation. No borrowed backend pointers across asynchronous boundaries. Preserve balance, bass filtering, mute fades, ordering and continuous adjustment. Bounded resources; no new dependencies, polling or blocking server round trips. Linux and FreeBSD.

## Stage 1: audit
Inspect src/audio/pipewire.zig, src/volume_snapshot.zig, src/volume_popup.zig and all consumers, including IPC, settings and taskbar. Compare audit reference fix/media-popup-interactions@e6214e55.
Initial master findings: queued set_volume, set_slider_volume and set_balance resolve @DEFAULT_SINK@; cached-default input and mute paths can diverge from displayed targets; stream commands use index; selectors use name; fade timer retains only index; balance cache uses index/name/map; queue overflow is silent; fade initiation reports success before mutation. Generation is a notification counter, not identity.
Trace connection epochs, subscription ordering, overlapping list refreshes, callback retirement, deferred topology, rejection reconciliation and bass routing. Verify upstream PulseAudio and PipeWire identity and conditional mutation guarantees against actual supported versions. Mainloop locking is not server-side atomicity. A fresh query followed by index/name mutation is not a conditional mutation. Document residual races and restrictions; do not claim strict integrity where evidence is insufficient. Close audit before implementation.

## Stage 2: identity
Owned bounded target records: connection epoch, category, index, exact applicable name, verified incarnation evidence. Reject truncated identities. Local incarnation counters are not proof of server identity. Define invalidation, snapshot propagation, stale refresh rejection and bounded storage. Test removal, reuse and reconnect.

## Stage 3: backend
3.1 Explicit/dynamic targeting policies; classify every consumer.
3.2 Admission validation and explicit submission results (stale, disconnected, unsupported, capacity).
3.3 Bounded queue and callback ownership; fence old epochs and operation lifetimes.
3.4 Explicit sink/source volume and balance; preserve channel behavior.
3.5 Explicit stream volume and mute.
3.6 Validated default selection.
3.7 Target-bound delayed mute and bass reconciliation; revalidate before timer mutation.
3.8 Completion, failure and cancellation; distinguish admission, dispatch, server response and authoritative observation.
Validate at admission and each asynchronous execution boundary. Dynamic hardware actions resolve once at execution, then retain that target. Never retry against replacements. Preserve ordering. If strict server-side identity cannot be established, document restrictions and obtain owner decision before weakening the invariant.

## Stage 4: UI
Capture displayed target at gesture start; retain across updates. Detect invalidation independently of deferred rebuild. Cancel gesture, discard pending input, reconcile authoritative values and apply deferred topology. Validate selector choices. Completion independent of popup lifetime. Preserve continuous adjustment without per-update tree rebuild.

## Stage 5: tests
Deterministic fault injection for default switches during drag/queue/fade, removal, index/name reuse, reconnect, stale refresh callbacks, popup destruction, stale selector, queue exhaustion and failure reconciliation. Positive controls for authorized operations, continuous adjustment, hardware dynamic default and ordering. Live PipeWire verification; distinguish observed behavior from guaranteed behavior.

## Stage 6: qualification
Debug audio/compositor/full regression and production build; manual PipeWire verification; resource/latency and FreeBSD review; ReleaseSafe before PR. Record skips and unverified claims.

## Integration and workflow
Independent of fix/media-popup-interactions and fix/player-mpris-compliance; preserve their changes. Commit each increment with restartable checkpoint and test evidence. Report blockers, architectural decisions and test-ready checkpoints. No master merge without approval.

## Stage 1 checkpoint: server mutation boundaries
PipeWire Pulse command handlers resolve device index/name and then derive the current card, active port and device route. The wire command contains no expected route identity. Logical node integrity and physical route integrity are separate guarantees. Stream commands likewise carry an index, not a conditional incarnation token. Default selection is a separate name-preference operation, not a node mutation. Prior audit leads (serial-derived indices, overflow behavior, reserved zero index, monitor aliases) require pinned-version verification before becoming supported capability claims.
Evidence: https://fossies.org/dox/pipewire-1.6.11/pulse-server_8c_source.html (do_set_volume, do_set_mute, do_set_stream_volume, do_set_stream_mute); https://chromium.googlesource.com/external/gitlab.freedesktop.org/pipewire/pipewire/+/43684bdba3fc41148dfb4d48b06664220feb286d/src/modules/module-protocol-pulse/pulse-server.c (route parameter dispatch).
Remaining: consumer tracing, callback/list lifecycle, supported-version index/proxy guarantees, route semantics and default preference policy. No production changes. Stage 1 remains open.

## Stage 1 checkpoint: client publication and UI binding
MX-09: subscription callbacks discard event index and operation type; list callbacks share category scratch storage and publish on negative EOL as well as successful EOL. Server-info publication does not independently increment generation. Require epoch-bound single-flight category refresh, dirty revision, immediate removal invalidation, successful complete enumeration before publication, and coherent default derivation. Verify refresh scheduling before finalizing overlap reachability.
MX-10: volume_snapshot.zig refresh marks the current default muted whenever any mute timer exists. Bind pending mute projection to the exact fade target instead.
MX-11: sameTopology compares index and presentation text, not incarnation or connection epoch. Separate presentation equality from authorization identity. Snapshot owns bounded text; device names exceeding 255 bytes are excluded. Stream title/app ID are display fields, not identity.
Popup volumeChanged calls setMasterVolumeFromSlider/setInputVolume; muteDevice calls hardwareAction; deviceChanged submits a snapshot name; stream callbacks submit index. All require explicit target APIs. Selector highlight already restores published selection; slider optimistic values require rejection reconciliation. No production changes. Remaining audit: refresh scheduling, gesture lifetime, other consumers, upstream supported-version guarantees and bass routing.

## Stage 1 checkpoint: refresh scheduling and shutdown
MX-09 reachability confirmed: refreshSinksLocked, refreshSourcesLocked and refreshSinkInputsLocked issue requests without in-flight guards; startup, subscription and action completion can request the same category before completion. Public blocking wrappers also share callbacks. Require single-flight request ownership, dirty revision, complete successful publication and cancellation retirement. Default-name cache truncates at 128 bytes whereas snapshot accepts 255; never treat a truncated name as identity.
MX-12: deinit forces a pending fade mute by saved index and waits for operation completion. Shutdown must not dispatch an unvalidated mutation or introduce an unbounded wait. Cancel unpublished fade intent; distinguish already dispatched unknown outcomes. Context loss clears queue, timer and lists; callbacks currently ignore context argument. Require explicit epoch and operation ownership, with retirement before freeing userdata. Subscription acknowledgement is currently ignored; qualification must establish subscription readiness before relying on event-derived invalidation.
Remaining: consumer and gesture tracing, bass routing, pinned upstream capability qualification. Stage 1 open; no production changes.

## Stage 1 checkpoint: consumer inventory
User-provided git grep ran outside intended worktree; branch-specific completeness pending. Direct branch source inspection confirms Control Center sound volume/balance/mute/stream callbacks, panel device selector, lock controls, taskbar scroll and IPC handlers. Hardware keys retain dynamic-default semantics. Mixer and Control Center controls retain displayed identity, including balance and selector choices. Lock-screen drag must capture target; mute must use displayed identity. Taskbar scroll is a dynamic relative adjustment, not cached absolute value (MX-13). IPC master operations are proposed dynamic-default operations; IPC stream operations accept bare indices and all mutation handlers return handled regardless of acceptance (MX-14). Strict explicit IPC requires an opaque epoch/incarnation token from audio state and explicit admission response; legacy index-only compatibility requires owner decision. Lock-screen drag stores geometry and kind but no device identity (MX-15). Reconcile optimistic values on rejection in all UI consumers. No production changes.

## Stage 1 checkpoint: gesture and fade ownership
Current branch popup syncAudio immediately rebuilds on topology/default change, resetting dispatcher and seek capture; MX-05 deferred rebuild is integration-specific and must be requalified. Capture audio target before pointerButtonDown (which can invoke callbacks); keyboard and same-position unmute require explicit identity too. Selector focus restoration is not authorization. MX-16: global pending mute timer/index causes cross-target cancellation, incorrect raising/unmute decisions, and false success when setMasterMuteLocked returns null for either deferred fade or failed dispatch. Timer sends unvalidated mutation without completion. Require target-bound fade state, operation ownership and authoritative reconciliation. MX-17: native bass.c uses a separate PipeWire thread and atomic global mute flag; rediwm_bass_set_mute accepts only bool. Pulse sink identity alone cannot authorize filter route changes. Native graph routing evidence and upstream capabilities remain open. No production changes.

## Stage 1 checkpoint: pinned upstream index evidence
PipeWire manager.c at e193583e88c68889e9d4658688aa20e360c0ebf0 and bb453298ef0a237fdd306b3349c2c2def8206db2 derives index from object.serial if below 2^32, otherwise SPA_ID_INVALID. pulse-server.c at d97a9bf44b83edd8b12d382aa3b453edc35538b7 find_device treats zero or invalid index without name as default; monitor sources may share sink index. Reject reserved indices, distinguish monitor/category, never truncate serial. Evidence is pinned revision behavior, not supported-release qualification. Serial allocation and lifetime still require verification. Native bass.c smart filter tracks incoming links but not downstream destination; global desired mute survives reconstruction. Route ownership is not established; direct mute fallback changes fade behavior and requires owner decision. Sources: https://chromium.googlesource.com/external/gitlab.freedesktop.org/pipewire/pipewire/+/e193583e88c68889e9d4658688aa20e360c0ebf0/src/modules/module-protocol-pulse/manager.c ; https://chromium.googlesource.com/external/gitlab.freedesktop.org/pipewire/pipewire/+/d97a9bf44b83edd8b12d382aa3b453edc35538b7/src/modules/module-protocol-pulse/pulse-server.c . No production changes.

## Stage 1 checkpoint: documented native identity contract
Upstream https://docs.pipewire.org/group__pw__keys.html documents object.serial as a 64-bit number incremented for each created object, with lower 32 bits never SPA_ID_INVALID. https://docs.pipewire.org/page_native_protocol.html documents context registry generation and rejection of global lookup when client generation predates object allocation. These are distinct mechanisms; neither is RediWM snapshot generation. Proposed owned identity: connection epoch, category, verified serial, nonreserved protocol index, monitor classification, separate route evidence where applicable. Never assume serial persistence across restart or that a native registry generation protects Pulse wire requests. Native generation protection also does not authorize stale application-level selections after registry advancement. Qualification gates: verify exact supported server release mapping and removal semantics, prove same-connection address nonreuse, test restart and reserved indices, independently qualify physical routes and filter transitions. Unqualified capability fails closed for explicit operations; compatibility restrictions and fade fallback remain owner decisions. No production changes.

## Stage 1 consolidated disposition
PipeWire 1.6.11 pulse-server.c lines 2974–3094 confirm sink/source mutations resolve the current active card route at execution; lines 2808–2850 construct route index/device parameters with save=true. No expected route incarnation is carried by the Pulse command. Source: https://fossies.org/dox/pipewire-1.6.11/pulse-server_8c_source.html . A bound native device proxy alone does not establish route incarnation either. Logical node identity and physical route identity are separate contracts.

### Owner decision gates
1. Define displayed device as logical sink/source (including its current route), or require physical route stability. The latter is not established by existing Pulse protocol and requires separate implementation/qualification or restriction.
2. Permit direct device mute when smart-filter route ownership cannot be verified, or require verified fade routing before enabling mute. Do not silently change fade behavior.
3. Extend IPC with opaque epoch/incarnation tokens and admission outcomes; decide whether legacy index-only mutation is rejected or explicitly documented as current-index semantics (not strict displayed-target authorization).
4. Unqualified backend/version: reject explicit mutations rather than claim strict integrity; decide compatibility policy before production changes.

### Implementation sequence proposed
A. Pure bounded identity, capability and operation-state model with deterministic tests; no behavior change.
B. Epoch-bound single-flight publication, removal invalidation, complete successful snapshots, subscription readiness and operation retirement.
C. Explicit/dynamic command separation, bounded queue and target-scoped completion, balance and fade ownership.
D. All UI consumers and IPC; capture before dispatch, reconcile rejection, preserve independent media work.
E. Adversarial fake-backend tests plus live Linux/FreeBSD capability probes and full qualification.

Audit findings MX-01–17 are recorded across checkpoints. Branch-specific grep completeness, supported-version index nonreuse, native FreeBSD runtime behavior and strict route/filter guarantees remain unverified. Source audit disposition: implementation design is ready for owner review; Stage 1 qualification is not closed. No production changes authorized by this checkpoint.

## Owner decision — 2026-12-08
Owner explicitly accepted all four recommended policies at checkpoint ba747d77: logical sink/source identity including current physical route; direct device mute without fade when filter route ownership is unverified; replace legacy index-only IPC with identity-bearing commands; reject explicit mutations on unqualified backends. Stage 1 source-design review accepted; runtime capability qualification remains mandatory before enabling explicit mutations. Proceed with implementation sequence A–E, beginning with pure bounded identity and operation-state model. No master merge authorized. Preserve independent media work.

## Stage 2B Debug qualification and shutdown correction (2026-12-08)

User-verified Debug results at f0365407: `zig test src/audio/target_identity.zig` 4/4, `zig test src/audio/target_operation.zig` 10/10, `zig test src/audio/target_publication.zig` 7/7, and `zig build rediwm` passed. Five translation catalogs contained 28 stale entries each; obsolete catalog entries were removed against `po/rediwm.pot` with zero remaining stale msgids. This translation cleanup is a branch-local build unblock, not mixer behavior.

Shutdown integrity correction: do not send a final sink mute using `pending_mute_sink` while tearing down a pending fade. The sink may have been replaced; the action cannot be safely revalidated. Cancel unpublished fade intent and do not block on an unbounded Pulse operation. The normal active-session mute path still needs target-bound routing and completion hardening (MX-16), so the shutdown correction does not close delayed-mute integrity.

Current qualification gate: rerun Debug compositor and model tests after the shutdown change; audit callback-ref retirement and cancellation against the supported libpulse implementation, then verify event-driven behavior on live PipeWire. Explicit commands remain unavailable under the unqualified backend capability.


## Stage 2B callback fencing increment (2026-12-08)

Audit found that list callbacks already reject a callback whose context is not the current `self.context`, but the serialized hardware-action query/completion callbacks did not. A late callback from a retired Pulse context could therefore refresh the replacement context and advance its action queue after connection loss had cleared the old action. Added active-context checks to `actionSink` and `actionSource`; `actionDone` now rejects non-null callbacks from retired contexts. Its null-context calls remain reserved for local completion paths (e.g. failed submission and a locally accepted fade intent).

Commit: `9e7307451e5e9553b4ca868a47816db6de61460d`. Not yet Debug-qualified. This fences stale-context callbacks; it does not yet provide per-operation sequence ownership within one context, callback retirement proof for cancellation, or target-bound active-session mute/fade behavior. Those remain open. Next gate: inspect the exact diff, run Debug compositor/model tests, and add deterministic coverage for stale-context callback rejection before treating this increment as complete.
