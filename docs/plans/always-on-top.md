# Always on Top — compositor design and implementation plan

Date: 2026-12-06
Branch: feat/always-on-top
Status: Design; implementation and qualification pending.

## 1. Objective

Provide a compositor-owned Always on Top property for individual windows, accessible through IPC and window menus. Automatically apply it to recognized browser picture-in-picture (PiP) windows. A user must be able to watch a PiP video over a fullscreen game without losing game focus or breaking relative pointer input.

Additional objective (2026-12-07): titlebar wheel maximize/restore/minimize, middle-click Always on Top toggle, and accent-colored maximize/restore glyph feedback.

## 2. Behavioral contract

- Always on Top is a stacking property, not a focus, workspace, geometry or visibility property.
- A visible marked window is above ordinary windows, including fullscreen windows, in its applicable workspace/output. Secure surfaces and system overlays retain their existing priority and input policy.
- Multiple marked windows have deterministic relative order. Normal raising may change order within a priority class, but cannot cross the class boundary.
- Minimization, hidden tabs, workspace switches, show-desktop, unmapping and destruction retain existing visibility semantics. Always on Top does not imply sticky or globally visible.
- Manual Always on Top does not implicitly float, resize, move or focus a window. Automatic PiP rules may independently request floating placement.
- Owned transient windows and popups must remain correctly ordered relative to their owners; modal behavior must remain intact. Audit tab groups and define per-window semantics without exposing hidden tabs.
- Preserve focus and activation policy. Automatic PiP mapping must not steal game focus. Explicit interaction uses normal input policy; do not make PiP click-through by default.
- Respect active pointer locks, confinement, relative motion and grabs. Do not release or redirect them merely because a PiP appears or changes stacking.
- No change to lock-screen or authentication security. Client-provided identity is a matching hint, not a security credential.

## 3. State and precedence

Proposed model: optional manual boolean override, optional resolved rule boolean, effective boolean. Effective value = manual override, otherwise resolved rule, otherwise false. Built-in PiP defaults are lower priority than user rules; preserve existing last-matching-property-wins semantics. Explicit false is meaningful. Manual enable/disable/toggle persists for the managed window lifetime, including ordinary layout and visibility transitions. Provide reset-to-rule behavior. Do not persist manual state across unrelated window lifetimes or compositor restarts in this feature. Audit reconnect semantics before implementation.

Use one compositor-owned mutation path for IPC, menus and rule reconciliation. Update effective state, scene ordering, damage/frame scheduling and observable IPC state consistently. No per-frame full-stack sorting or polling. Avoid allocation in routine focus/raise paths where practical.

## 4. Scene and rendering

Conceptual priority, highest first: secure surfaces; existing privileged system overlays/menus; Always on Top windows; fullscreen windows; ordinary windows; desktop. This is a relative window-order contract, not permission to reorder unrelated shell or layer-shell surfaces. Preserve existing layer-shell and lock policies.

Audit scene parents, coordinate transforms, clipping, output/workspace visibility, hit testing, transient ownership, effects, fullscreen transitions and every raise/reparent path before choosing implementation. Prefer a stable priority partition or dedicated scene subtree only if compatible with these invariants. Keep focus/MRU ordering separate from render stacking. Rendering and hit testing must agree.

Direct scanout must not bypass visible composited content above a fullscreen surface. If a marked window intersects an output and is visible above its scanout candidate, reject direct scanout unless an already-supported and verified hardware-plane path composes both correctly. Account for actual rendered bounds, clipping and effects. Re-evaluate on visibility, geometry, output and stacking changes. Restore eligibility when the obstruction disappears, subject to all existing checks. No new hardware-plane implementation is required.

## 5. IPC and UI

Proposed wire actions: set_window_always_on_top (id, enabled), toggle_window_always_on_top (id), reset_window_always_on_top (id). Names and schema must follow existing IPC conventions after audit. Expose effective state and override/rule provenance through existing window state/debug/rule queries as appropriate. Add state-change notification using existing event conventions, with no duplicate effective-change events for idempotent requests. Validate target IDs and use existing error handling and authorization. Update describe_ipc, capabilities, CLI parsing/help, protocol serialization and documentation. Preserve backward compatibility for existing clients.

Add a localized checked Always on Top action to relevant window menus, including taskbar/dock and titlebar where supported. Menu state must reflect effective state and handle destroyed targets safely. Consider reset-to-rule in UI if consistent with existing controls; IPC reset is required. No default keyboard shortcut is required.

### 5.1 Titlebar gestures and visual feedback

- Wheel up on eligible titlebar background: maximize a normal window; no-op when already maximized.
- Wheel down: restore a maximized window; minimize a normal window. Evaluate the state at the start of the deliberate scroll gesture; do not cascade restore into minimize from residual events in the same gesture.
- Middle mouse click toggles Always on Top through the same central mutation path as IPC and menus.
- Proposed scope for middle click is titlebar background only, pending owner confirmation; preserve client middle-click, tab actions and window-control buttons. Wheel gestures exclude tabs and controls. Do not intercept client-side decorations as compositor titlebars.
- Audit existing axis routing, discrete and high-resolution wheel input, gesture boundaries, button press/release ownership, drag/grab handling and existing bindings. Consume only handled decoration input; preserve unrelated input. Use existing maximize/restore/minimize operations and layout policy; do not invent fullscreen or tiled-state transitions without audit.
- When effective Always on Top is true, replace the maximize glyph with a variant whose top border uses the active system theme accent color. Apply equivalent treatment to the restore glyph when maximized. Preserve geometry, hit target, hover/pressed behavior and button action. When false, use ordinary glyphs.
- Render the accent from the current theme, not a hardcoded color. Update on effective state changes from any source and theme changes, including inactive windows. Audit glyph caches and decoration invalidation; no per-frame rebuilding.
- Fullscreen or client-decorated windows without compositor controls remain operable through IPC and existing supported menus.

## 6. Automatic PiP rules

Extend existing window-rule configuration with always_on_top = true/false. Use existing identity fields and glob matching; do not create a separate browser detector unless audit demonstrates a missing capability. Prefer combined application identity and verified PiP-specific characteristics. Never match a generic browser title alone.

Target Firefox and derivatives, Chromium/Chrome, Brave, Edge and Vivaldi on native Wayland and Xwayland where supported. Collect actual app_id, title, X11 class/instance and relevant metadata from real browser PiP windows. Do not ship guessed identifiers as verified defaults. Account for localization and metadata arriving after map. Reconcile late metadata without focus stealing or repeated geometry changes; manual overrides must survive rule refresh. Use existing floating and focus policies where possible, and audit whether their timing is sufficient. User rules must be able to disable defaults. Document supported identities and limitations; unknown or ambiguous windows remain ordinary.

## 7. Implementation stages and gates

1. Architecture audit: inspect scene creation, raise paths, fullscreen and scanout eligibility, input routing, window lifecycle, rules, IPC and menu implementations. Record exact files and invariants. Decide scene strategy only after audit.
2. Core state and stacking: central mutation path, priority ordering, transient and tab handling, visibility and focus invariants. Add deterministic tests for ordering and lifecycle.
3. Fullscreen/render/input integration: scanout rejection and recovery, damage, hit testing, pointer constraints and relative motion. Test overlapping and non-overlapping outputs and secure surfaces.
4. IPC and CLI: set/toggle/reset, queries, events, schemas, documentation and negative tests.
5. UI and titlebar input: checked menu action, localization, stale target handling, accessibility, wheel and middle-click routing, accent glyph variants, theme invalidation and regression tests.
6. Rules and PiP defaults: parser/resolver/serialization, precedence, late metadata, verified browser identity fixtures and user opt-out.
7. Qualification: full compositor tests, relevant IPC and headless integration tests, debug and ReleaseSafe builds, real-browser and real-game validation. Review regressions and document evidence before PR readiness.

Commit coherent increments on this branch. Do not merge master without explicit approval. Coordinate with concurrent window/layout work before integration.

## 8. Regression matrix

- Ordinary raise cannot cover marked window; marked windows order deterministically; disabling restores ordinary ordering.
- Fullscreen game stays focused while PiP maps, toggles, moves or closes. PiP remains visible and correctly hit-tested when input policy permits.
- Active pointer lock/confine and relative input remain with game; no synthetic focus or pointer transition caused solely by stacking.
- Scanout blocked for visible overlapping PiP; eligible again after close/minimize/move away, if other conditions permit. Verify on real DRM hardware; headless tests cannot prove hardware scanout.
- Classic, Canvas, Tiling and Scrolling; layout transitions, fullscreen/maximize/restore, minimize, workspace and output migration, hotplug, hidden tabs, transient/modal windows, unmap/destroy and reconnect where applicable.
- Lock and authentication surfaces remain above application windows and retain exclusive input policy.
- Rule true/false, default precedence, user opt-out, late title/app identity, config reload, manual override and reset, non-PiP browser negative fixtures.
- IPC invalid/stale ID, idempotence, state/event consistency, CLI help/schema and menu checked state.
- Real native Wayland and Xwayland browser PiP; localized titles where relevant; fullscreen game with relative pointer input; multi-output behavior.

- Titlebar wheel: normal to maximized, maximized up no-op, maximized down restore, normal down minimize; discrete and high-resolution input, gesture isolation and no accidental restore/minimize cascade.
- Middle click toggles exactly once; tabs, client content, control buttons and active grabs retain their existing behavior.
- Accent maximize/restore glyph reflects effective state from IPC, rules, menu and middle click; theme changes, inactive windows, hover/pressed states and normal glyph restoration. Button action and hit target remain unchanged.
- Audit and test tiled/snapped/fullscreen behavior and client-side decorations; no new layout policy implied.

## 9. Initial source evidence and open decisions

Initial master inspection located Toplevel state and raise delegation in src/Toplevel.zig; owner/transient raising in src/world/focus.zig; window rule parsing, resolution and live/open rule types in src/config/window_rules.zig; window IPC actions in src/ipc/handlers_windows.zig; protocol and data in src/ipc/protocol.zig and src/ipc/protocol_data.zig; CLI in src/msg/msg_cli.zig; taskbar/dock menus in src/taskbar/window_menu.zig. README already documents a PiP rule example. These are entry points, not a complete dependency audit.

Open decisions: exact scene partition mechanism; transient and tab implementation details; scanout integration points; verified browser identity patterns; final IPC naming; menu coverage and reconnect handling. Resolve through source inspection and tests, not assumptions.

No implementation or runtime qualification is claimed by this design commit.
