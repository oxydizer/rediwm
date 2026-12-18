# Files semantic UI integration tests

Status: Stages 0, 1, 2 and 3 complete. The [inventory, transport selection and
inspection contract](files-semantic-ui-inventory.md) are audited and
committed; the baseline qualification record lives there. Stage 1 landed
the inspection transport: `protocol/rediwm-client-inspection-v1.xml`
(client-published snapshots, chunked under libwayland's message bound),
`src/ClientInspection.zig` (window-scoped `get_client_tree` IPC query,
automation-gated, deferred-response with bounded timeouts), and
`src/files/app_snapshot.zig` (snapshots built from the same geometry
painting and hit-testing use). Stage 2 landed UIDriver's strict semantic
helpers (`tests/ui_driver.py` `client_*` methods): identity resolution in
a named window, fresh geometry per interaction, no coordinate fallback,
explicit refusal of missing, ambiguous, disabled, clipped and obscured
targets, bounded state waits, and unchanged legacy shell-panel methods.
Stage 3 migrated the audio and relaunch pilots (the inventory's Stage 3
record has the detail): `tests/files_audio.py` and
`tests/files_relaunch_input.py` drive every pointer interaction through
the strict helpers, the pilots exposed and fixed three snapshot bounds
defects (split-button bodies, the scrolled queue's rows, the missing row
play overlay — published now as the `audio_buttons` region), and the
#287 relaunch scenario passes on identity-resolved targets at two layout
configurations, supplying the evidence for the issue's disposition.
Stage 4 (remaining Files migration) is next. Tracking: #338. First
regression qualification: #287.

## Objective

Functional tests must survive layout changes that preserve behavior. Replace fixed interaction coordinates with semantic targets resolved against current layout. Preserve real compositor input and all existing regression assertions. Files is the first migration target; other applications are out of scope for this branch.

## Audit evidence

- tests/ui_driver.py provides widget discovery, scrolling and interaction, but suppresses query errors, selects the first match, prefers names/labels over semantic IDs, and can fall back to stale coordinates.
- tests/ipc_client.py provides widget inspection and real input operations.
- src/ipc/handlers_inspect.zig and handlers_widgets.zig expose shell widgets and window decorations. The window tree does not expose Files client content.
- tests/files_chrome.py already resolves many chrome controls dynamically; tests/files_folder_sizes.py mixes semantic and fixed-coordinate interactions.
- tests/files_audio.py and tests/files_relaunch_input.py depend on content coordinates.
- src/files/app_layout.zig, app_buttons.zig and app_pointer.zig contain existing geometry and hit testing. Reuse these sources rather than duplicate layout formulas.
- #287 diagnostics show pointer and keyboard protocol delivery after fresh process launch and successful Alt+Up navigation. Audio activation still fails at a fixed coordinate. Mouse-driven behavior and the actual audio target remain unqualified.

## Contracts

1. Stable semantic IDs for controls, independent of labels, language, order and geometry. Dynamic entries use exact item identity scoped to the active view and window; never identify an entry solely by index. Define identity and escaping rules before implementation.
2. Report current client-local bounds, visibility, clipping, enabled state, role, parent/scroll container and relevant observable state. Derive bounds from the same geometry used by rendering and input. Distinguish hidden, offscreen, disabled and absent targets.
3. Inspection is read-only, bounded and explicitly scoped to the intended live client/window. Do not expose file names or paths to unrelated clients. Audit existing transports and authorization before choosing a transport; prefer reuse, with test-only exposure if necessary. No new unrestricted production inspection endpoint.
4. Resolve client coordinates to compositor coordinates using current surface placement, scale and decoration offsets. Verify the intended window and actionable target; reject obscured or ambiguous targets. Re-resolve after scrolling, resizing or layout changes. Bound retries and fail with useful diagnostics; never fall back to old coordinates.
5. All clicks, double clicks, drags, wheel and keyboard operations use the existing real input path. Inspection cannot activate controls or modify application state.
6. Synchronize on observable state and bounded waits. Preserve explicit geometry assertions for tests of geometry, hit zones and spatial behavior. Do not use inspection as the sole oracle for the correctness of the same geometry it reports.

## Stages and gates

### 0 — Complete audit and contract

Inventory every Files integration script, its build/CI entry point, fixed-coordinate interactions, existing assertions and fixture assumptions. Classify each interaction as semantic, geometry-specific or mixed. Map required semantic targets and state to current render/hit-test functions. Review existing client inspection and transport options, lifecycle, authorization and coordinate transforms. Record baseline failures separately from migration failures. Exit: reviewed inventory and transport decision; no production behavior changes.

### 1 — Files client inspection

Implement a minimal read-only snapshot using actual layout geometry. Start with toolbar, sidebar, content viewport and file entries, then audio controls, playlist, panel minimize/restore, chooser and remaining targets as required. Include window/tab identity and snapshot lifecycle; invalidate stale snapshots on relevant changes. Bound payloads and handle large/virtualized lists without unbounded enumeration. Test identity, clipping, state, transforms, multiple windows, close/relaunch and malformed or unauthorized requests. Exit: inspection matches current layout and real hit tests across two layouts.

### 2 — Strict interaction helpers

Extend UIDriver with explicit window-scoped semantic lookup, uniqueness checks, fresh bounds, scroll/reveal, hit verification, click/double-click/drag and bounded state waits. Propagate transport errors and include target, window, state and bounds in diagnostics. Keep legacy callers compatible during migration; do not silently change unrelated shell tests. Unit-test missing, duplicate, disabled, clipped, stale and obscured targets and transport failures. Exit: strict helpers qualified without fixed-coordinate fallback.

### 3 — Audio and relaunch pilot

Reconcile tests/files_audio.py and tests/files_relaunch_input.py with the current UI. Separate relaunch input qualification from audio playback. Assert original process exit and new window identity; prove mouse-driven selection/navigation and keyboard navigation in the new process. Qualify audio activation, metadata, playlist sidebar, expanded/minimized player and existing playback controls independently. Preserve existing coverage and remove temporary diagnostics only after equivalent assertions exist. Resolve #287 on evidence, not merely successful protocol delivery. Coordinate with fix/files-relaunch-input; do not merge speculative coordinate fixes. Exit: pilot passes under different supported layouts.

### 4 — Remaining Files migration

Migrate functional scenarios in batches from the Stage 0 inventory: browser/navigation, controls, chooser, search, filesystem operations, transfers, trash, folder sizes, terminal and other discovered scenarios. Keep geometry-specific checks explicit. Review coverage parity per batch; do not remove or weaken failures to obtain green tests. Exit: all audited functional coordinate dependencies migrated or documented with justified exceptions.

### 5 — Qualification and documentation

Run Debug builds, relevant unit tests and the complete Files integration inventory. Qualify at least two window sizes/layout configurations, grid/list, sidebar and player panel states, and supported scale configurations. Use GLES2 headless baseline and Vulkan where applicable; record environmental skips separately. Demonstrate a layout-only change does not require functional test edits. Document the semantic interface, examples and policy for new tests. Add a review/check mechanism for new unexplained fixed-coordinate interactions. Exit: evidence and coverage matrix reviewed; PR ready, no merge implied.

## Risks and non-goals

- Do not introduce a second layout engine, general accessibility framework or new input injection path.
- Avoid test-only geometry that diverges from production hit testing.
- Do not broaden filesystem service authority or bypass existing authorization.
- Coordinate changes with active Files workstreams; keep commits isolated and avoid unrelated UI redesign.
- Do not assume a successful click or protocol event proves the requested action occurred.
- Full inventory, transport selection and baseline qualification are pending Stage 0; this plan does not claim those are complete.
