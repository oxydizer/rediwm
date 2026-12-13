# Desktop notification migration

Base: e44c8eca947e6462939ae56d381d1de6b69b134a (#280).
Status: initial static audit; native qualification pending.

## Audit

- app.zig:133–135,466–500 owns a 256-byte message, expiry, redraw and watcher consumption. app_actions, app_pointer, app_transfer and embedded produce messages; app.zig also reports application discovery and default-app failures.
- app_paint.zig:302–308,426–432 includes notice damage bounds and paints the bottom-left banner.
- watcher.zig:372–389,433–439,712–729 has a single error slot shared by command failures and volume feedback. Multiple commands can overwrite it before the compositor wakes.
- transfers.zig:145–202,271–300,345–387,420–445 has a second single-slot mailbox. Queue/job allocation failures can be silent. Rejection includes service error; terminal failure discards item detail. Connection loss is not proof of failure. Request/job retirement already fences duplicate terminal messages.
- mounted_volumes.zig:90–129 accepts only matching pending unmount completion; success text follows result.ok. Preserve that gate. Progress is not completion.
- Read-only mounted drops enter Files via watcher.validateVolumeDrop and Transfers.submit. Validation checks current mount, not write access. The precise native failure stage is not yet established; inspect Files service admission and terminal result serialization, and test both paths. Do not infer a successful move from admission.
- host.zig explicitly confines callbacks to the App owner thread. embedded.zig installs the host vtable. notifications/manager.zig:132–238 postNotification is the existing compositor entry point, applies rules/DND, owns toast/history content and schedules frames. Use it, not a second renderer. Existing capture, power and launch producers demonstrate direct posting. Files io_coordinator_notify also publishes via notify-send; inspect duplicate ownership for Desktop-origin jobs.
- desktop_notice_bg is public: ui/theme.zig, docs/wiki/Theme.md, assets/themes/{gold,redi-mocha,rediwm-light}.toml and tests/appearance_settings.py. Keep old configurations accepted; remove active use, document deprecation before removing parser compatibility.

## Implementation

B1: Add owner-thread Host notification callback with test sink; embedded forwards to standard manager with distinct IDs, normal urgency and non-transient content. Log publication errors/unavailable manager. Initially leave legacy paths intact until each producer is migrated. Verify manager lifecycle and external-daemon policy.
B2: Replace both overwrite slots with owned FIFO transport (or one shared queue) drained on compositor wake. Copy before producer storage expires; never hold producer mutex during publication; free after drain and after worker join. Explicitly log allocation failure; test multiple independent messages and ownership. No Desktop history.
B3: Migrate all synchronous and asynchronous producers, localized named placeholders, meaningful service errors, stale volume and confirmed eject results. Inspect service notification ownership and tracked-drop callers to prevent duplicates; distinguish unknown outcome from failure. Report read-only admission or terminal error exactly once. No filesystem authority changes.
C: Remove notice state, expiry, damage and paint; remove redundant transport. Keep deprecated theme key accepted until compatibility policy is verified; remove bundled overrides and update docs/tests.
D: Debug build, unit tests, storage transport, Desktop integration and translation validation. Native matrix: read-only internal/external move/copy with source preserved, busy eject, confirmed safe removal, stale target, file failure, multiple failures, ordinary success, no legacy banner. Record actual results and skips. Existing #281 baseline exception is not a new PASS.

No notification center, tray icon, new history, dismissal controls, placement changes or filesystem safety redesign. No merge without owner approval. #280 release gates remain.
