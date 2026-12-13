# Desktop mounted volume drop targets

Status: interim implementation complete; qualification exceptions accepted by owner; final integration pending.
Base: 23ff0c921d2f8fcbbc27fd652b27cf569dcd99d2.

## Release requirements

- Exclude this feature from 0.4.0.
- Develop the minimal Desktop integration independently of the shared filesystem safety (FS) implementation.
- Shared filesystem safety is a mandatory 0.5.0 release requirement, including mounted volume transfer authorization and qualification. The interim implementation is not sufficient for 0.5.0 release acceptance.
- Do not merge without owner approval. Do not interpret this scope reduction as a permanent safety waiver.

## Interim behavior

- Default drop moves; Ctrl at release selects copy. Preserve external offer/action negotiation; never substitute move for unsupported copy.
- Accept internal Desktop and external file drags onto mounted volume icons.
- Reuse existing folder transfer submission, conflict handling, cross-filesystem transfers and hover feedback.
- Validate the selected mount against the existing mount provider before submission, including after asynchronous receipt where applicable.
- Preserve virtual icon repositioning, mixed-selection protections and absence of file payload, rename or deletion for volume icons.
- Preserve Home, Trash, ordinary folder and empty Desktop behavior.
- Reuse existing error reporting. Notification migration remains separate.

## Interim limitations

Assume the user keeps the destination drive connected and mounted until the transfer completes. Physical removal is the user's responsibility. Existing Files behavior applies to read-only destinations, conflicts, I/O errors and partial completion.

Mount validation is a point-in-time observation, not durable authorization. Unmount, lazy detach, replacement at the same path and asynchronous submission or execution races can redirect path-based operations. The interim implementation does not establish mount pinning, containment, original collision identity or additional durability guarantees. Do not claim protection against these races or guaranteed source preservation beyond existing Files behavior.

## Audit findings and reuse

- `src/desktop/dnd.zig`: volume destination and action classification currently refuses drops.
- `src/desktop/app_transfer.zig`: internal drop handling explicitly blocks volumes.
- `src/desktop/embedded.zig`: external drop target classification.
- `src/desktop/watcher.zig`: asynchronous URI receipt and transfer submission.
- `src/desktop/mounted_volumes.zig`: existing Target (mount ID and revision) and current-mount validation.
- `src/desktop/transfers.zig`: existing path-based submission.
- Files endpoint, payload, planner and manager retain destination paths; device ID is not mount-instance identity.
- Copy, directory and symlink workers already use descriptor-relative mutations internally but acquire parents from paths. Move and finalization require additional adaptation.
- FS board entries FS-0066, FS-0070 and FS-0071 identify collision authorization and strict namespace attachment limitations. Do not duplicate or weaken that work.

## A — Minimal Desktop integration

Extend existing folder classifiers and internal/external drop handling for current mounted volumes. Reuse the existing transfer service and protocol without changing Files workers. Reject known stale targets. Keep volume icons virtual and preserve ordinary DnD behavior. Update existing refusal tests without removing virtual-source protections.

## B — Interim qualification

- Internal and external Move/Copy, Ctrl changes before release and unsupported-copy negotiation.
- Writable and read-only mounts, cross-filesystem moves, existing conflict handling.
- Known stale targets, mixed selections, icon repositioning and virtual-source protections.
- Home, Trash, ordinary folders and empty Desktop regressions.
- Debug build, full relevant tests and native DnD qualification. Record actual results and limitations. Testing is deferred until the owner makes the test machine available.

## C — Mandatory FS integration for 0.5.0

Coordinate with FS and QA. Reuse shared primitives and existing transfer workers rather than create a second transfer engine.

- Capture verified mount-instance authority and retain owned evidence through admission, planning, execution, conflicts, retries and retirement.
- Distinguish mount visibility revision, device identity and mount incarnation. Account for mount-ID reuse.
- Establish pinned destination authority and descriptor-relative containment that cannot redirect writes onto underlying or replacement filesystems.
- Define mount lifetime, detachment detection and in-flight operation semantics. Do not claim instantaneous revocation or strict namespace attachment without qualified enforcement.
- Preserve original collision authorization for Replace and Merge; standing conflict policy is not object authority.
- Apply shared FS publication, durability, source detachment, recovery and uncertain-outcome guarantees to cross-filesystem moves.
- Qualify Linux and FreeBSD capabilities; reject unsupported required guarantees rather than select weaker fallbacks.
- Independently test detachment, replacement, conflict suspension, descendant substitution, cancellation, resource ownership and source preservation.

FS owns general containment, guarded mutation and collision authorization. Desktop owns mount selection and DnD integration. Resolve the interface jointly. Full FS qualification is a 0.5.0 release gate.

## Checkpoint

Interim implementation at 40d5c416 reuses folder classification and existing transfer submission. Both internal and external mounted drops validate the selected mount on the watcher before submission; external validation follows URI receipt. Internal commands own source paths until retirement, and transfer submission consumes independently owned request paths on success or failure. Static review found no new ownership defect in these paths; allocation-failure injection was not performed.

Owner-reported qualification at 40d5c416: Debug build, diff check, project unit tests, Files unit tests, desktop volume monitor and storage transport tests PASS. Eight native checks PASS: internal/external Move and Ctrl+Copy, Ctrl changes before release, conflict dialog, mounted icon repositioning, and ordinary destination regression checks. Read-only mount rejected the drop, but no user-facing error appeared. Owner deferred feedback to the dedicated notification center project, including busy-volume and safe-removal notices. Individual read-only action/source combinations were not separately reported.

Files now uses the Desktop localized default `New file` without an extension (b1a7c928); browser expectation updated at a9e111da. Browser test passed the creation checkpoint but failed permanent folder deletion at line 307 on both a9e111da and unchanged baseline 23ff0c92. Tracked as #281; owner accepted this specific exception. Full browser suite is not PASS. Translation catalog regeneration and final integrated qualification remain pending.

Unsupported-copy negotiation, mixed-selection native coverage, independently confirmed cross-filesystem behavior and FreeBSD native qualification were not separately reported. No durable mount authorization is claimed. The 0.4.0 exclusion and mandatory 0.5.0 FS gate remain unchanged.
