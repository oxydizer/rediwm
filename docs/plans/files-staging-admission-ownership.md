# Files staging admission ownership and qualification

Status: proposed; P0 release blocker. No implementation or race reproduction is claimed by this document.
Baseline: 1f1c4a4101d30e7917ae02584765fba2167dea22 (917 passed, 5 skipped in Debug and ReleaseSafe, as reported by local validation).
Branch: feat/files-staging-job-holds. Do not merge master or modify parallel Desktop branches.

## Findings

At the baseline, io_service.zig Service.enqueue reserves a job ID and queues a window submission under the Service mutex. io_service_external.zig submitExternal uses the same mutex but a separate bounded queue. Service.popCommand alternates external and window work; window dispatch is round-robin, with control priority. receiveCommands removes a bounded batch before the coordinator handles it.

src/files/io_coordinator.zig run loop handles a batch, sweeps closed windows, and pumps cleanup. handleSubmit acquires staging holds only after dequeue. io_coordinator_resources.zig acquireStagingHolds matches source paths against window_held; pumpPendingWindowDisposals checks ledger job holds and transfers ownership to the coordinator for worker cleanup. Neither check accounts for accepted but undispatched submissions. Moving disposal to the normal lane only fixes same-window FIFO ordering.

A source window can close while a destination window or endpoint has an accepted transfer outside the current batch. Cleanup may take ownership before that transfer acquires a hold. A later lookup can miss the removed window_held entry. This is a source-level race finding, not yet a reproduced filesystem failure. Merely checking queue emptiness is insufficient: dequeued batches are in flight and new admission can race the check.

## Required invariants

- Every accepted staging-backed transfer has continuous protection from admission through coordinator hold acquisition and worker quiescence, including failure and cancellation.
- Admission and irreversible cleanup authorization share one linearization point. If admission wins, cleanup waits; if cleanup wins, stale staging submissions are rejected before acceptance.
- No filesystem I/O under the Service mutex; coordinator remains sole ledger mutator.
- No sleeps, queue fairness assumptions, global queue draining or unbounded unrelated-work starvation.
- Rejected submissions retain payload ownership and leave no reservation or job-table capacity leak.
- A move must not destroy staging another consumer can read. Initially reject destructive staging requests explicitly unless a separately qualified copy conversion policy is approved.
- No deletion outside owned staging; all cleanup obligations survive allocation failure.

## Proposed architecture

Introduce a Service-side staging admission registry, guarded by the existing Service mutex. Coordinator publishes a stable resource identity and immutable root before exposing a staging path. Registry states: open, disposal_requested, sealed_for_cleanup, retired. Disposal_requested is intent, not authorization; allow already accepted reservations to convert into holds. Decide whether new submissions after intent are rejected (preferred, to bound cleanup latency). Seal only when reservations and coordinator holds are zero. A sealed resource cannot be reopened.

Associate reservations with admitted job IDs, not window lifetime. Match all relevant source roots, deduplicate per job, and make reservation plus queue/job-table acceptance transactional. Use bounded preallocated reservation storage or prove rollback of every fallible allocation. Reserve capacity before consuming payload or publishing success. Both window and external admission must use the same helper. Preserve nonblocking UI tryLock semantics and existing endpoint error mapping. Include all staging-consuming command variants; audit deletion, archive and small mutation paths rather than assuming transfer-only coverage.

Keep reservations alive after dequeue, including across an entire received batch. Coordinator converts reservation identities to ledger holds before releasing reservations. If hold acquisition or planning setup fails, unwind partial holds, publish failure, and release reservation only once no worker can access the source. Explicitly account for reservation-only jobs in shutdown and idle detection. Window or endpoint disconnect cannot release an accepted job's reservation.

Cleanup: coordinator marks intent, checks ledger holds, then atomically seals the registry entry under Service mutex only if no admission reservation exists. Since only coordinator mutates ledger, no new ledger hold can appear concurrently except via an already protected reservation. Retain cleanup ownership and path across allocation failure; retry without losing wakeups. Never unseal after cleanup authorization merely because scheduling failed. Worker completion, not scheduling, determines retirement.

### Identity and late submissions

Do not remove registry identity at seal or worker dispatch. A late path-only request must not silently become an ordinary transfer after registry removal. Audit staging root creation, publication, clipboard/drag lifetimes and external protocol. Prefer explicit resource generation/lease tokens for internal handoffs and a recognizable private staging namespace with fail-closed lookup for path-only clients. A retired generation must never alias a new resource. Avoid unbounded tombstones: prove namespace recognition and nonreuse or define bounded lifetime with explicit capability revocation. If current protocol cannot express safe identity, document and implement the necessary protocol change before declaring P0 resolved. Lexical component containment alone is not a filesystem identity guarantee; audit dot components, symlink aliases, ancestor operations and rename/replacement. No filesystem canonicalization under the service lock. Resolve or reject ambiguous staging references before acceptance, with a stable identity or validated capability; do not introduce a check/use race.

### Producer handoff boundary

Admission protection begins at acceptance, not at drag initiation or a clipboard offer. Audit producer-side staging lease lifetime through destination acknowledgement, including queue-full retries, cancellation, source closure and external endpoint transport. A pending handoff must either retain a lease until destination admission succeeds or fail safely if revoked. Do not assume a queued local UI retry is accepted by Service. Coordinate interface changes with Desktop inbound DnD work without modifying its branch.

## Implementation checkpoints

1. Reproduce: inspect ledger, service tests, endpoint submission, archive publication and cleanup worker paths. Add deterministic coordinator/worker barriers and a real disposable fixture. Force a queued accepted transfer to remain outside the current batch while source closure or disposal runs. Capture failing behavior before fixing. Avoid timing-based tests.
2. Registry and identity: define state transitions, ownership, lock order, storage bounds, failure behavior and stale-path policy. Test publication, sealing, generation mismatch, multiple roots and repeated disposal. Audit producer acknowledgement. Do not ship a registry that silently forgets sealed identities.
3. Admission transaction: common window/endpoint helper, reserve before acceptance, rollback on all rejection paths, retain across dequeue, convert to ledger holds. Test saturation, allocation failure, closed clients and batch boundaries. Keep existing ledger tests.
4. Cleanup integration: seal atomically, retain ownership on failure, schedule worker deletion, retry and wake, account for idle/shutdown. Test both linearization orders and unrelated traffic. Audit explicit disposal admission failures and closure overflow.
5. Destructive operations: audit copy/move/delete/rename and ancestor mutations. Reject unsafe staging-origin destructive requests; test copy/copy, copy/move and move/move. Any copy conversion requires explicit policy and correct reported semantics.
6. Qualification: actual submissions and worker execution, cancellation at planning/discovery/execution, terminal with active worker, cleanup failure/retry, multiple completion orders, stale handles, shutdown, allocation failures and path aliases. Verify all source/destination bytes, directory structure, symlink semantics, terminal outcomes and no leaked holds/jobs/resources. Use only disposable fixtures.

Each checkpoint is a separate reviewable commit; do not proceed past a failed local validation. Keep implemented, tested and outstanding guarantees distinct.

## Phase 2.3 — Staging identity and filesystem integrity

Status: approved design direction; implementation and qualification pending. Phase 1 characterization reproduced premature staging deletion for queued window and endpoint transfers (919 passed, 5 skipped in both modes, reported locally). Phase 2 registry prototype passed six standalone tests in both modes. The reserved-job ledger hold change remains unvalidated. Neither production admission integration nor the race fix is complete.

Objective: reliable staging identity, bounded registry lifetime and safe admission before production integration.

### 2.3.1 — Path identity audit

Trace normalization across Files, clipboard, drag-and-drop and external endpoints. Examine symlinks, relative paths, dot components, repeated separators, ancestor aliases and filesystem changes between admission and execution. Audit existing canonicalization and descriptor-based helpers for reuse. Deliver documented identity guarantees and gaps.

Evidence so far: archive.temporary creates <parent>/.rediwm-extract-XXXXXX via mkdtemp; parent is request-dependent. Archive handoff and clipboard.StagingLease retain the ledger resource ID, but standard URI payloads carry paths only. app_transfers and io_endpoint converge on OwnedPayload.createTransfer without resource identity. See archive.zig, app_archives.zig, clipboard.zig, client_clipboard.zig, app_transfers.zig, io_endpoint.zig and io_service_commands.zig. Complete drag transport and alias audit before choosing a final mechanism.

#### Source audit findings (2.3.1)

Status: nine source areas inspected; identity protocol design and runtime qualification remain pending.

- Clipboard URI decoding and transfer payload construction carry paths, not staging generations. DnD has asynchronous canonicalization, but that is not an admission reservation (clipboard.zig, client_dnd.zig, app_transfers.zig, io_service_commands.zig).
- io_coordinator_resources.zig uses component-aware lexical containment. Repeated separators, dot components, parent traversal and symlink aliases can evade a lexical match; selecting an ancestor also does not match a staging descendant. These are source-level cases, not executed regressions.
- io_transfer_plan.zig resolves paths after admission; source-parent resolution preserves selected leaf symlinks. Do not collapse dot-dot across unresolved symlinks or follow a selected leaf symlink merely to identify a transfer source.
- io_discovery.zig:175ff provides cancellable descriptor-relative traversal with O_NOFOLLOW on each relative component, rejecting empty, dot and dot-dot components. Reuse the pattern; opening its initial absolute root is not itself proof of every ancestor's identity.
- io_directory.zig:338ff optionally compares opened source device/inode with discovery metadata. io_detach.zig:100ff checks kind, device/inode and, for nondirectories, size and timestamps before detachment. io_finalize.zig provides descriptor-relative identity checks. Absolute-path O_NOFOLLOW alone protects only the leaf.
- io_operation_executor.zig:508–557 derives source identity from manager metadata but passes it only to directory creation. io_copy.zig:97–200 constructs normal, deferred-sync and replacement inputs without expected source identity; its initial open at 710ff checks type and size, not expected device/inode. Proposed independent hardening: propagate expected identity through all three constructors, verify before destination mutation, and test deterministic source replacement.
- io_endpoint_wire.zig validates syntax and lexical equality, not filesystem identity: protocol v1, 256 KiB request limit, 1024 sources, 4096-byte absolute NUL-free paths, exact duplicate rejection. io_endpoint.zig:514–535 acknowledges a job ID immediately after service admission, before planning. Preserve wire compatibility; successful admission must follow identity resolution and reservation. Unknown JSON fields are ignored, so any future explicit wire capability needs negotiated support.
- src/platform/mounts.zig:73–80 exposes idOfFd via Linux statx with AT_EMPTY_PATH, AT_STATX_DONT_SYNC and MNT_ID; absence is represented by null. Reuse it. Mount ID describes mount context, device/inode identifies an underlying object, and ledger ID identifies resource generation. Bind aliases can have different mount IDs; missing mount information must not bypass protection.

Proposed direction: asynchronous resolution outside UI and service mutex, then atomic validation/reservation/admission, then continuous conversion to ledger holds and execution-time identity validation. Resolution alone is not successful admission. Device/inode alone is not a permanent generation; descriptor lifetime, alias coverage, revalidation and interaction with admitted mutations remain design work. No new runtime tests or production changes in this audit.

### 2.3.2 — Destructive-operation audit

Trace move, rename, delete, trash, destination replacement, conflict resolution, recursive ancestor operations and archive publication. Identify existing coordination mechanisms that can enforce protection. Initially reject conflicting destructive operations rather than silently converting moves to copies.

#### Source audit findings (2.3.2, planned audit complete)

- io_coordinator.zig:463–493 dispatches deletion, archive extraction and archive creation before ordinary transfer staging hold acquisition. Archive creation consumes source paths and extraction consumes an archive source; both need protection where those sources intersect managed staging.
- Existing transfer holds prevent scheduled disposal, not destructive access by another job. A copy and move can both hold a resource while the move removes the copy's source. io_move.zig uses no-replace rename, which does not prevent source removal.
- io_deletion.zig dispatches independent worker jobs using rm -r or gio trash in batches of 32; empty Trash invokes gio trash --empty with implicit scope. Authorization must precede dispatch and survive cancellation until child reaping and worker quiescence. Delete-from-Trash has a separate path.
- io_coordinator_requests.zig routes non-memory requests to the service task pool. io_requests.zig:19–65,288–329 includes rename, permission changes (including descriptor-based requests), create file/folder, mkdir, restore and Git operations. These are not Manager jobs; a job ID alone cannot identify every mutation lifetime.
- io_coordinator_archives.zig:63–108,148–180 creates archive operations with source and destination/staging parent; publication and internal cleanup have distinct authorized ownership transitions. Do not block legitimate internal transitions as ordinary client mutations.
- Reverse-order race: a destructive operation on parent P can be admitted before an archive worker creates staging inside P, then destroy that staging after publication. Checking only currently published resources is insufficient. Creation/publication must coordinate with previously admitted conflicting mutations; protection must cover ancestors and aliases, not just exact roots.

Proposed policy (pending full audit): published staging is immutable to ordinary managed clients. Permit read consumers (copy, archive creation and archive extraction) with independent reservations; reject move, delete, trash, rename, writes and permission mutations that affect staging or invalidate access through ancestors. No silent move-to-copy conversion. Authorized internal publication and sealed cleanup retain ledger ownership rules. Resolve implicit scopes conservatively; do not assume lexical paths describe all effects.

#### Second and third audit passes (12 of 13 current checkpoints inspected)

- Destination replacement: io_copy.zig:360–450 provides descriptor/name identity checks, atomic renameat2 exchange and no-replace publication, and identity-checked cleanup. These protect operation correctness, not staging ownership. Even an atomic replacement must be denied when its mutation scope conflicts with staging.
- Directory merge: io_directory.zig:380–465 opens existing directories with O_NOFOLLOW and O_DIRECTORY and computes a combined permission mode for later application. Authorization must cover descendant writes and metadata changes, not just the initial mkdir.
- Conflict dispatch: io_coordinator.zig:680–702 forwards retry, replace, merge, rename, skip and cancel to Manager; any window may resolve a conflict. Preserve that behavior without letting user conflict approval override staging ownership. Automatic policy decisions must use the same boundary.
- Manager constraints: io_manager.zig:2993–3100 permits explicit directory merge (including recursive fallback from atomic move), regular-file replacement and destination overrides. renameConflict validates only absolute, nonempty, NUL-free paths and redirects descendants of directory entries. Acquire authorization for the new scope before consuming the conflict or resuming work; leave the conflict intact on rejection. Retain prior authorization until no outstanding work can use it.
- Archive publication: io_coordinator_archives.zig:217–345 waits for outstanding staging scans before terminal cleanup, closes publication registration, waits for archivePublicationReady, detaches staging, then either schedules cleanup (extract/create publication) or hands staging to the window (member/export). Reuse this barrier and ledger transitions; authorize creation before the worker can create staging, not merely at handoff.
- Retirement: io_coordinator.zig:740–752 releases existing staging holds only after terminal state, executor quiescence and the ledger resource-count condition. io_coordinator_deletions.zig:98–118 retires deletion records after receiving worker results. Retain mutation authorization through actual worker/child quiescence, not cancellation request or terminal notification alone.
- Git: git_ops.zig:280–315 uses repository-level Claim serialization for branch creation and switching, with git switch able to rewrite the working tree. Preserve Claim and additionally coordinate the working-tree mutation scope with staging. Account for other Git mutations and repository metadata where relevant; no assumption that Claim alone protects staging.
- Small requests: io_service_tasks.zig:172–180 executes requests and returns results; io_coordinator_tasks.zig:210–280 handles pre-execution discard and result collection. Authorization follows the task, not the window reply reservation: retain through queueing, execution and origin closure; release on worker return or confirmed discard before execution. Cover backlog and shutdown paths during implementation.
- Trash restore: trash.zig restoreEntry reads the original path from .trashinfo, creates missing parents, generates a unique destination, moves the item and removes metadata. No-overwrite behavior does not prevent staging mutations. Resolve and authorize actual source, destination scope and parent creation before mutation; cover metadata and retry destinations. Do not rely solely on submitted Trash names.

Proposed shared access classes: read reservation for consumers, mutation authorization for conflicting operations, and lifecycle authority for ledger-authorized creation/publication/cleanup. These are permissions coordinated with the existing ledger, not independent ownership systems. Both admission orderings must be safe: a staging resource blocks conflicting mutations, and an already admitted mutation blocks conflicting staging creation/publication.

#### Final audit pass (13 of 13 current checkpoints inspected)

Repository-wide indexed searches for recursive deletion, move helpers, rename, unlink, mkdir and chmod identified additional mutation paths. Relevant source was checked on this feature branch; indexed search covers the default branch and is not exhaustive.

- Desktop: src/desktop/watcher.zig:685–741 retains direct folder/file creation, trust chmod (stat follows symlinks), rename/move via platform.fs.renameNoReplace, symlink creation, delete via ops.deleteItems, and subprocess trash, empty Trash and copy. src/desktop/transfers.zig already provides endpoint submission for transfers including trash/delete. Presence of legacy worker handlers is not proof every handler is reachable from current UI. Coordinate migration and verify reachability on the integrated Desktop branches; do not duplicate parallel work.
- AppImage integration: src/files/appimage.zig:190–276 changes executable permission on the selected image via fchmod and publishes desktop/icon files. Trace registration callers and authorize the actual mutation scopes before claiming complete Files coverage.
- Editor: src/editor/operation.zig:223–238 saves via atomic replacement or no-replace publication. Its own stamp checks do not coordinate with staging.
- Images: src/images/edit.zig:75–112 executes save, trash and delete on its own worker; stamp checks precede direct ops.deleteItems/trashItems calls. Screenshot publication (src/screenshot/save.zig:37) uses no-replace rename. These independent applications do not automatically participate in Files staging authorization.

Scope decision proposed: Files service, endpoints and Files-owned mutation paths are mandatory for this branch; Desktop file management requires coordinated integration and re-audit after parallel branches merge. Independent applications and arbitrary external processes are a separate integration scope, not covered by the Files service guarantee. Do not claim suite-wide immutability or treat atomic/no-replace operations as ownership authorization.

Phase 2.3.2 planned source audit complete (13/13 checkpoints); not exhaustive call-site proof or runtime qualification. Remaining implementation gates include AppImage caller tracing, Desktop integration/reachability verification, full branch-local call-site checks and deterministic tests for conflict redirection, replacement/merge, Trash restore, Git scope, task closure/cancellation, both orderings of ancestor mutation versus staging creation/publication, concurrent copy/move and archive readers. Next: Phase 2.3.3 stable staging namespace. No production fix claimed.

### 2.3.3 — Stable staging namespace

Design a naming scheme preventing stale paths from resolving to newly allocated managed resources. Reuse monotonic ledger resource IDs with an appropriate runtime namespace distinguishing service lifetimes. Preserve standard text/uri-list interoperability. Avoid permanent tombstones and avoid classifying arbitrary user directories as managed merely because their names resemble staging directories. Validate nonreuse and namespace recognition before adopting a scheme.

#### Proposed namespace design

Status: design direction, not implemented or qualified. Authentication and restart policy remain open decisions.

Use generation-bound staging names under the existing request-dependent parent, preserving same-filesystem publication:

    <parent>/.rediwm-staging-v1-<epoch>-<resource-id>/

The epoch is a cryptographically random 128-bit service-lifetime identifier; the resource ID is the existing monotonic ledger handle. The final format may add a keyed authentication tag. Random epochs provide probabilistic uniqueness across restarts, not a mathematical guarantee. Never reuse an allocated ID within an epoch, including failed creations.

Existing allocation boundary: io_resource_ledger.zig:96–113 allocates monotonic IDs; io_operation_executor.zig:802–831 and 981–1014 register archive staging before worker creation; worker calls archive.temporary at 1116 and 1203 (archive.zig:360). Reuse these boundaries, not a second counter or ownership ledger.

Creation and publication:
1. Allocate the existing ledger resource ID and derive the proposed root.
2. Resolve parent identity outside the service mutex and acquire creation authorization before worker mutation; exclude previously admitted conflicting mutations.
3. Worker creates the directory exclusively, mode 0700, using the authorized parent identity. Never adopt an existing directory or retry by reusing a generation.
4. Capture directory object identity (device/inode, mount context where available), retain appropriate descriptor evidence, and use the existing archive publication barrier.
5. Publish the registry entry and expose consumer paths only after identity and ownership transitions are valid. Roll back failures without losing cleanup ownership.

Namespace recognition requires three distinct checks: generation (epoch and ledger ID), filesystem object identity, and namespace membership. Evaluate a persistent per-user authentication key and keyed tag in the name to recognize previously issued names without historical per-resource tombstones. A tag is evidence of an issued name, not proof of current object ownership; copied names and same-user modifications are not prevented by authentication. Specify canonical tag input, parent binding, key storage, key loss/rotation, legacy paths and restart behavior before adoption. Never delete or adopt a directory based solely on its name or tag. Do not silently downgrade ambiguous or unrecognized formerly managed references to ordinary paths; define a safe policy that also avoids treating arbitrary similarly named user directories as managed. If these requirements cannot be reconciled, revise the namespace design before integration.

Admission: resolve namespace and object identity asynchronously, then validate against the active registry and reserve atomically with successful admission. Reject authenticated stale generations, sealed resources, changed identity and ambiguous managed references. Ordinary paths retain normal behavior. Alias coverage (including bind mounts and missing paths), preflight races and execution-time identity validation remain separate requirements; names alone do not solve them.

Lifecycle: allocated -> creating -> open -> disposal requested -> sealed -> retired/reclaimed. New reservations are rejected after disposal intent; accepted consumers remain protected through worker quiescence. Retire only after confirmed cleanup and no reservations or holds. Failed cleanup retains ownership and retry responsibility. Registry storage scales with active resources and outstanding reservations rather than historical creation.

Failure policy: entropy failure refuses new staging; ID exhaustion rejects allocation; existing directory fails without adoption or overwrite; conflicting mutation rejects or defers creation; identity mismatch rejects admission; authenticated previous epoch rejects stale references; ambiguous evidence fails safely. No filesystem I/O under service mutex. Preserve standard URI interoperability and the existing ledger and publication barrier.

Implementation checkpoints:
- 2.3.3a: namespace format and authentication design, including restart/key-loss policy.
- 2.3.3b: epoch initialization and name generation.
- 2.3.3c: ledger-bound exclusive directory creation.
- 2.3.3d: filesystem identity capture and publication.
- 2.3.3e: stale-path recognition and restart handling.
- 2.3.3f: deterministic namespace tests (generation nonreuse, collisions, stale epochs, forged/copied names, key loss, allocation failure, ordinary paths, creation/disposal races and bounded retirement).

Do not advance to production integration until the namespace recognition policy is resolved and tested. No implementation or runtime validation claimed.

#### 2.3.3b — Key-storage hardening checkpoint

Implementation checkpoint on `feat/files-staging-job-holds`; latest commit: `3334817d0d24a9ddb796e7cea34671d512a01c29`.

Implemented in source (not yet compiled or runtime-qualified):
- Secure absolute state-directory walking from a pinned root descriptor, component-by-component with `openat(O_DIRECTORY|O_NOFOLLOW)`; missing components are created individually, synchronized and set to 0700.
- Existing path components must be root-owned or current-user-owned and not group/other writable, except root-owned sticky shared temporary ancestors. The final directory must be current-user-owned and exactly 0700.
- Pinned final directory descriptor is returned by `openStateDirectory`; filesystem operations are explicitly outside service-mutex scope.
- Exclusive initialization uses the reserved `.namespace-init.tmp` name under an exclusive flock on the pinned directory descriptor.
- Startup recovery handles abandoned single-link temporary files and the hard-link publication crash window. A published key sharing the verified temporary inode is retained, the temporary link is removed and the directory synchronized before loading.
- A valid existing key remains authoritative even if an unverified temporary-name collision exists; that entry is preserved. With no valid published key, unverified temporary evidence fails closed.
- Entropy injection covers initialization failure without leaving a key or temporary file.
- Tests are imported into the Files unit-test root and cover concurrent initialization through independent directory descriptors, interrupted publication, abandoned temporary cleanup, suspicious temporary collisions, symlink/writable path components, dot traversal, entropy failure, and malformed/truncated/oversized/hard-linked key files.

Still outstanding in 2.3.3b:
- Compile and run all new tests with the repository's Zig 0.17 toolchain in Debug and ReleaseSafe; fix any actual API/ABI/compiler issues.
- Add remaining adversarial cases and exercise filesystem failure paths where injectable.
- Integrate persistent key and fresh per-service epoch into service startup, then qualify repeated service lifetimes.
- Verify no service mutex is held during directory creation, key I/O or entropy acquisition.

No production staging behavior is integrated, and no implementation guarantee in this checkpoint is yet compiled, tested or qualified. Do not proceed to 2.3.3c until the key-storage tests pass.

#### 2.3.3a — Approved namespace format and authentication policy

Approved by the user; implementation and qualification pending.

Canonical basename: .rediwm-staging-v1-<epoch>-<id>-<tag>
- Epoch: 16 random bytes, 32 lowercase hexadecimal characters.
- ID: nonzero existing ledger u64, 16 lowercase hexadecimal characters, big-endian.
- Tag: first 16 bytes of HMAC-SHA-256, 32 lowercase hexadecimal characters.
- Total basename length: 101 ASCII bytes. Strict fixed-width parser; reject alternate encodings. Reserved exact format is recognized independently of successful authentication.

Use a 32-byte persistent per-user key and Zig standard cryptographic primitives. HMAC input is the ASCII domain separator "rediwm.files.staging.v1" followed by a NUL byte, then the raw 16 epoch bytes and 8 big-endian ID bytes. Compare tags in constant time. The exact domain separator is an implementation convention selected for this specification. Do not bind to textual parent paths: separately validate registered parent and staging object identities. Authentication is name provenance evidence, not an ownership or same-user security boundary.

Key location: $XDG_STATE_HOME/rediwm/files-staging/namespace.key, falling back to ~/.local/state/rediwm/files-staging/namespace.key (absolute XDG paths only). Private directory 0700, key 0600, exactly 32 bytes, owned by current user; reject symlinks, malformed or inaccessible keys and unsafe ownership/permissions. Use race-safe exclusive initialization with complete durable publication (sync file and containing directory before use); concurrent initializers must converge on one key, never observe a partially written key as valid. Check entropy success and never log key material. No automatic rotation or silent replacement of invalid keys.

Implementation detail (Phase 2.3.3b hardening): initialization uses the single reserved temporary basename `.namespace-init.tmp` while holding an exclusive flock on the pinned private directory descriptor. This fixed name makes crash recovery enumerable without scanning or touching unrelated directory entries. Recovery opens it with no-follow/nonblocking flags and verifies regular-file type, current-user ownership, exact 0600 mode, bounded size and link count before unlinking. If `namespace.key` and the temporary entry are the same inode with link count two, the published key is authoritative: remove only the temporary link, synchronize the directory, then load the key with its now-single link. If no published key exists, remove only a verified single-link abandoned temporary. Any symlink, unexpected type, ownership/mode mismatch, oversized file or unexplained link count fails closed and is preserved. This specifically recovers interruption after hard-link publication without accepting a partially written or malformed key.

State-directory opening walks from an opened root descriptor one component at a time using `openat(O_DIRECTORY|O_NOFOLLOW)`. Missing components are created individually with mode 0700 and the parent directory is synchronized. Each opened component must be root-owned or current-user-owned and not group/other writable, except a root-owned sticky shared temporary ancestor such as `/tmp`. The final directory must be current-user-owned with exact mode 0700. The returned descriptor pins the final directory; callers must perform this I/O without holding service mutexes. Distinguish first initialization from detected loss where possible; absence alone cannot prove first use. If a missing key is initialized, old reserved-format references still fail closed. Explicit recovery policy must be tested before integration.

Classification: ordinary path; active managed resource (requires registry and filesystem identity validation); authenticated stale generation; active generation with wrong object; ambiguous namespace evidence. Reject stale, wrong-object and ambiguous references. An exact reserved-format name with invalid or unavailable authentication is ambiguous, not ordinary. User explicitly accepts the compatibility tradeoff that a user-created directory matching the complete reserved format may be rejected. Do not classify arbitrary prefix lookalikes as managed solely by prefix. Legacy staging references require a separately defined migration policy. Never adopt or delete directories based on name or tag alone. Copied authenticated names do not confer authority.

Restart: load the same persistent key, generate a fresh epoch; previous-epoch authenticated references are stale regardless of reused numeric ledger IDs. Crash-leftover cleanup is a separate recovery problem. No permanent per-resource tombstones. Alias resolution and mutation exclusion remain required; authentication does not solve bind mounts, missing-path aliases or execution races.

Module: src/files/io_staging_namespace.zig, independently testable strict encoding/parsing, epoch generation, authentication and generation classification. Pure encoding/verification accepts explicit key; key loading is separate. No resource ownership, ledger mutation, worker scheduling or deletion in this module. Verify Zig crypto and entropy APIs against repository toolchain before implementation.

Qualification: round trip, fixed-width canonical encoding, distinct epochs, tampered ID/tag, malformed encoding, stale epoch, copied name without ownership, missing/corrupt key, concurrent key initialization, ordinary paths, reserved-format lookalikes, entropy failure and collision-safe creation. Phase 2.3.3a design approved; next 2.3.3b epoch initialization and name generation. No production changes or runtime validation claimed.

### 2.3.4 — Identity propagation

Extend existing transfer source representations with optional staging identity. Validate explicit identities against the registry. Resolve path-only submissions safely; reject ambiguous managed references rather than admitting them without protection. Filesystem resolution stays outside the Service mutex, with appropriate revalidation before admission. Do not mistake canonicalization alone for protection against check/use races.

### 2.3.5 — Registry reclamation

Reclaim retired entries only after cleanup completes and reservations and holds are gone. Reuse ledger ownership transitions. Registry memory must depend on active resources and outstanding reservations, not historical creation. Unknown or stale capabilities fail closed; demonstrate equivalent safety for path-only submissions before removing retired entries.

### Production integration gate — aliases and recovery

The window's `trySendOwned` and the endpoint's `SubmitJob` currently report acceptance from synchronous queue admission. The endpoint also sends the job ID from that call. With path-only submitters, filesystem identity checks need a separate, bounded pending-submission phase. A window outbox entry or an endpoint request in that phase has no job ID or staging reservation. Final admission must revalidate the worker's evidence against the registry, reserve the job and commit the queue entry under the Service mutex. Endpoint disconnect after that transaction affects observation only.

Keep the path-only `SubmitJob` protocol. Enforce staging ownership wherever authoritative namespace or filesystem evidence survives, and reject recognized staging when identity or ownership cannot be established. A signed basename can identify an absent canonical path across restarts without a tombstone. A symlink pointing to an absent signed target also retains evidence. A bind mount of a staging subdirectory can lack both a signed component and the staging root's inode among its visible ancestors, so the lookup must account for surviving mount evidence. Once such a mount is removed and all evidence is gone, the submission is indistinguishable from an ordinary path. Historical alias identity and generation capabilities are separate protocol work.

Previously, the archive worker returned an absolute path to the cleanup scheduler and `ops.deleteRecursive` traversed the path. Archive workers now create and pin each staging directory. The resource ledger retains the parent and root descriptors through cleanup retries, and workers delete relative to those descriptors after verifying the directory identity. The descriptor pin is process-local. A crash can leave staging on disk and loses the live job state. Recovery must preserve leftover directories unless it has independent ownership evidence. A valid tag or a matching absolute path alone cannot authorize removal.

Ledger IDs are allocated before worker execution. Archive workers can finish in a different order, so any monotonic reuse guard belongs at identity allocation, before dispatch. It cannot be applied to the order in which successful handoffs become visible.

The coordinator handles control commands before normal submits. For a prepared staging submit, cancellation before dispatch marks the reservation and the coordinator retires the command without starting a consumer. Manager retirement checks executor quiescence and ledger resources. Source protection must also cover planning failures that discard the job before Manager retirement.

The prepared-submit queue paths reserve every validated source under the Service mutex. The coordinator adopts the reservation in place, so its protection count stays constant from queue admission through record retirement. The same mutex gates disposal sealing. Prepared queue tests exercise this boundary separately from the production SubmitJob socket and window submission paths. Wiring signed publication and bounded worker preflight to those callers remains required.

### 2.3.6 — Adversarial qualification

| Scenario | Required result |
| --- | --- |
| Stale resource ID | Rejected |
| Retired staging path | Rejected |
| Repeated creation and retirement | Bounded memory |
| Symlink alias | Protected or safely rejected |
| Path changed during admission | No unsafe admission |
| Ancestor deletion or rename | Protected or rejected |
| Allocation failure | No partial ownership transition |
| Ordinary non-staging transfer | Unchanged behavior |

Run deterministic tests in Debug and ReleaseSafe before Phase 3. Complete both audits before committing to implementation details. One authoritative ledger, no duplicate ownership system, no unbounded historical registry, and no filesystem I/O under the Service mutex. RediWM can coordinate operations it controls; arbitrary external filesystem mutations are outside that guarantee.

## Deterministic test matrix

| Interleaving | Required outcome |
| --- | --- |
| Window B accepts; A closes before B dispatch | Source survives until B quiescent |
| Endpoint accepts; A disposal overtakes queue | Same protection |
| B dequeued but not handled; disposal runs | Reservation still present |
| Seal wins before B admission | Explicit safe rejection; no payload/job leak |
| B closes after acceptance | Reservation remains until job resolves |
| Queue full / allocation failure | No partial reservation or lost ownership |
| Multiple consumers, reverse completion | Cleanup only after final consumer |
| Unrelated continuous submissions | No cleanup starvation |
| Cleanup scheduling or worker failure | Ownership retained and retry guaranteed |
| Shutdown with queued or active consumers | Drain or cancel safely, then cleanup |
| Stale generation / alias / ancestor mutation | Reject or protect; no bypass |
| Concurrent copy and destructive request | No premature removal or corrupted destination |

Use controlled barriers, bounded command batches and actual transfer execution. Assert filesystem contents before and after cleanup, not just ledger counters. Include a sentinel outside staging. Test both Debug and ReleaseSafe.

## Validation and release gate

Local checkpoint:
```sh
cd ~/Projects/rediwm-staging-job-holds &&
git pull --ff-only &&
zig build test-files &&
zig build test-files -Doptimize=ReleaseSafe &&
zig build
```

Final qualification additionally requires zig build test, zig build -Doptimize=ReleaseSafe, git diff --check, and disposable-fixture live integrity tests. P0 allocation recovery, destructive operations and path identity remain open until demonstrated by tests. No merge until all P0 gates pass. This document is a design proposal, not a claim of implementation or qualification.
