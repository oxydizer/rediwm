# Removable storage defaults — 0.4.0

Status: approved direction; implementation and qualification pending.

## 1. Release policy

- Show verified, mounted USB storage (including USB SSDs) and SD cards on Desktop by default.
- Keep Automatically mount removable storage off by default. Visibility does not authorize mounting.
- Exclude internal disks, network mounts, optical media, ignored/system devices and ambiguous devices from the default Desktop list.
- Preserve explicit user configuration. Files retains its existing device discovery and manual mount behavior.
- Do not auto-open Files, mount from the greeter or locked/inactive session, or automatically remount after Eject.
- FreeBSD remains manual-mount only until its backend is qualified.
- Do not expand the interim Desktop drop path or weaken filesystem authorization.

## 2. Existing implementation

Reuse the storage backend from [PR #274](https://github.com/oxydizer/rediwm/pull/274).

- src/storage/volumes.c: GLib UDisks discovery and asynchronous mount/unmount transport.
- src/storage/volumes.zig: shared records, classification, monitor and operation results.
- src/desktop/mounted_volumes.zig: mounted-volume icons, verified mount roots and identity checks.
- src/config/loader.zig, default.zig, loader_fields.zig: Desktop preference.
- src/control_center/sections/desktop.zig and search_index.zig: existing visibility control.
- src/session/: session readiness, lock and lifecycle policy.

The existing Desktop filter accepts eligible user-root mounts without positive USB/SD evidence. Changing the default alone is insufficient. Files intentionally lists some internal and unmounted devices; do not narrow its sidebar filter.

## 3. Batch A — default visibility

1. Add a shared removable-media eligibility predicate separate from Files sidebar classification. Require positive USB or SD evidence. USB SSDs need not report Removable=true. Reject ignored/system/optical devices and incomplete or ambiguous evidence. Audit provider properties and their availability; do not infer transport from device names or mount paths. Missing properties must not be mistaken for affirmative eligibility.
2. Apply the predicate to Desktop discovery and action revalidation. Preserve verified mount-root identity, safe path checks, duplicate suppression, placement keys, stale-target rejection and existing Eject semantics.
3. Change the Desktop visibility default to true in runtime and generated configuration; retain explicit false. Update setting wording and search index to describe mounted removable storage accurately. Audit config migration and documentation.
4. Keep existing device availability and greeter guards. On unavailable providers omit unverified icons. FreeBSD display requires positive provider evidence; no automatic mount requests.
5. Preserve transfer authorization. Audit the existing drop path before enabling visibility; if safe qualification is unavailable, disable drops on these icons rather than expand the interim path.
6. Add regression tests and qualify independently of Batch B.

## 4. Batch B — opt-in automatic mounting

Add a separate session-level preference, proposed [storage] automount_removable = false, and translated Automatically mount removable storage control. Final configuration placement follows the existing configuration architecture. Do not couple it to Desktop visibility or Files window lifetime.

Use one session-owned policy coordinator and the existing UDisks transport. Request org.freedesktop.UDisks2.Filesystem.Mount using the existing backend; see [UDisks API](https://storaged.org/udisks/docs/gdbus-org.freedesktop.UDisks2.Filesystem.html). No shell mount commands, new privileged helper, polling loop or parallel storage backend.

Desktop and Files display verified provider state. Existing explicit manual operations must participate in the coordinator's ordering and suppression contract; do not leave independent automatic decision makers. Preserve manual mount behavior and Files navigation.

Before implementation, establish the session owner, restart lifetime, active/unlocked gate, worker dispatch ordering, and how manual operations report intent. Prefer the existing session lifecycle mechanisms. Keep blocking calls off the compositor thread. Do not add a daemon unless existing ownership cannot satisfy the contract.

### Admission and lifecycle

- Admit only positively classified, unmounted filesystems in an active, ready, unlocked Linux user session with the option enabled.
- Revalidate device incarnation, provider generation and session eligibility at dispatch. Serialize conflicting operations and coalesce duplicate events.
- Automatic requests must not trigger interactive authentication. Authorization failure is a terminal result for that attempt; no retry storm.
- Lock, session deactivation, shutdown and preference disable revoke queued work. Cancel dispatched work where supported; a remote operation already accepted by UDisks may still complete. Reconcile its observed result without opening Files or blindly unmounting a possibly user-owned mount. Qualify this boundary explicitly; do not claim cancellation guarantees the remote operation did not occur.
- Eject intent suppresses automatic mounting before unmount dispatch, including busy/failure cases. Manual unmount and observed external unmount must not cause automatic remount. Clear suppression only on verified physical disconnect/reconnect or deliberate manual mount; do not treat provider restart, transient disappearance, object path reuse or compositor restart as reconnect evidence.
- Retain suppression across compositor restart within the session. If continuity cannot be proved, fail closed. Never use UUID alone as incarnation identity.
- Proposed conservative policy: do not retroactively mount devices already present at startup, option enable or unlock; only fresh eligible insertion while admission is open. Confirm this policy during design review.
- No automatic unlock of encrypted media, formatting, filesystem repair, forced unmount or auto-opening Files.
- FreeBSD automatic mount remains disabled regardless of preference until qualified.

## 5. Qualification

Batch A: configuration defaults and explicit overrides; USB stick, USB SSD, SD, internal disk under /mnt, network mount, optical, missing/ambiguous properties, ignored/system records, missing provider, greeter, duplicate mount records, replacement at same path, stale open/eject/drop target, existing Files behavior and transfer restrictions.

Batch B: option off produces zero automatic requests; option on admits only eligible fresh insertions; duplicate events, manual mount race, eject success/failure/busy, external unmount, unplug/replug, provider restart, object reuse, compositor restart, lock before dispatch, lock during remote operation, unlock, inactive session, shutdown, authorization denial, missing provider, multi-partition devices, no automatic Files launch and FreeBSD refusal.

Use deterministic unit tests and private-bus fixtures for lifecycle and transport behavior. Run Debug build and relevant config, Desktop, Files and session tests. Perform native Linux USB/SD qualification and document FreeBSD evidence separately. Record exact commits, commands, results and skips. Do not claim physical-device qualification from fixtures alone.

## 6. Integration gates

Batch A may be reviewed and released independently. Batch B must pass lifecycle and eject qualification before inclusion in 0.4.0, with its default still off. If its ownership or lock boundary cannot be qualified, defer Batch B rather than weaken the contract. No dependency on the private file-transfer protocol or unrelated filesystem safety milestones is introduced; existing safety restrictions remain binding.

No merge authorization is implied by this plan.

## 7. Batch A implementation checkpoint

- A.1 (1bfc775b): owner Debug qualification passed all six commands; Files 1041 passed, 6 skipped; private D-Bus integration passed.
- A.2: internal and inbound drop classification refuse volume destinations; worker validation independently rejects volume transfers. Path-only Files submission cannot preserve selected mount authority.
- A.3: configuration defaults on, explicit false retained, Control Center wording updated. App initial false remains a sentinel so Server applies configuration and starts the monitor after the greeter guard.
- A.2/A.3 qualification pending, including physical USB/SD. Automatic mounting remains unimplemented.

### Owner decision — retain existing direct volume drops

The owner explicitly accepts the existing path-only destination authorization risk for this increment. Restore the existing internal and inbound volume drop behavior and worker mount revalidation without weakening either. The architectural correction is the next work item after removable-storage work; do not introduce a temporary drop restriction or require a later re-enable change. This decision supersedes the A.2 refusal checkpoint above. Automated qualification of the restored behavior is pending.

## 8. Batch B implementation sequence

Owner reported PASS for restoration commit 5e3eed54. Retain direct drops; transfer architecture correction follows removable storage work.

### B.1 — Transport

Audit actual provider properties and lifecycle events. Distinguish known empty MountPoints from missing, malformed or oversized paths. Add non-interactive automatic mount mode (auth.no_user_interaction=true), separate from manual operations. Carry provider generation and device incarnation evidence through dispatch and results. Test with private bus; no session integration yet.

### B.2 — Session coordinator

One session owner independent of Desktop and Files. Baseline all attached devices at startup, enable, unlock and provider recovery; never treat a baseline as insertion. Admit only fresh positively verified USB/SD filesystem insertion while active, ready and unlocked. Consume the insertion opportunity before submission, including rejection/failure. Do not retry on property changes or unmount. Serialize manual intent and automatic dispatch at a shared ordering boundary, including Eject failure. Audit whether the existing session lifecycle and provider events can establish physical reconnect and cross-process manual intent; fail closed if not. Do not introduce persistent UUID-only suppression or a new daemon by default. Provider loss invalidates queued evidence; recovery establishes a new baseline. A compositor restart likewise establishes a baseline. Physical removal/reconnect must be verified, not inferred from object disappearance alone.

### B.3 — Configuration and integration

[storage] automount_removable = false, independent of Desktop visibility. Add translated control and search entry. Revoke queued work on lock, inactive session, shutdown or disable. Cancel dispatched work where supported; remote completion may still occur. Never open Files automatically. FreeBSD remains manual. No automatic mounting on startup, enable, unlock or provider recovery.

### B.4 — Qualification

Deterministic tests for all admission and lifecycle cases in section 5, including unknown MountPoints, manual intent races, object reuse, provider loss, queue revocation, failed requests, multi-partition insertion, and no automatic navigation. Private-bus transport tests verify non-interactive options and manual compatibility. Debug full suite and Files tests, then native Linux hardware qualification. Keep preference off by default.

### Design review and stop conditions

A snapshot diff alone cannot prove physical insertion; coalesced disappearance and provider restart are not removal evidence. Independent monitors cannot serialize manual intent merely by observing eventual mount state. Do not ship B.2/B.3 if these boundaries cannot be established. Prefer conservative missed automounts to unintended mounts. Do not add a daemon or broaden the scope without owner review. B.1 is independently implementable; B.2 requires evidence review before wiring real requests. No merge authorization.

### B.2.2 practical identity scope
Owner accepts ordinary desktop device behavior rather than adversarial hardware substitution. Use kernel disk sequence and read-only sysfs correlation; recheck at dispatch. No raw block access or atomic device-substitution guarantee. Kernel event source and tracker are not wired to session admission yet. Native event delivery and loss/reconnect qualification remain required before activation.

## B.4e — Installed Linux package qualification (2026-12-14)

Owner reports 17 PASS, zero FAIL, one unverified on installed branch package (build fix 84fc01d7). Default behavior 5/5: visibility enabled, automount disabled, internal/network excluded, insertion does not mount, manual Files mount appears on Desktop. Automount 6/6: enable does not mount existing attachment, reconnect mounts, no Files auto-open, Desktop eject suppresses remount, reconnect mounts again, Files eject removes icon. Lifecycle 4/4: locked insertion and unlock do not mount, unlocked reconnect mounts, restart does not mount existing attachment. Desktop regression 2/2: volume drop and open pass. SD card unverified. FreeBSD and final automated regression qualification remain outstanding. No merge authorization implied.

### Final Debug qualification

Owner reports `zig build test` PASS at `a1f923a307ac7517fb6d378bff1a0e7c4e5efbf5`: UI 895 passed, 2 skipped, 0 failed; Files 1046 passed, 6 skipped, 0 failed; configuration 169 passed. Storage transport and private D-Bus tests passed. Authentication and greeter fixture initialization corrections are qualified. Native Linux USB qualification remains 17 passed, 0 failed. Native SD and FreeBSD remain unqualified. The accepted interim Desktop volume-drop authorization weakness remains a separate follow-up. No merge authorization is implied.
