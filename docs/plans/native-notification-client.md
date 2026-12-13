# Native asynchronous notification client

Issue: [#283](https://github.com/oxydizer/rediwm/issues/283).
Status: preparation only. Implementation deferred until owner clearance after the weekly quota refresh. This work does not block the Desktop notification migration.

## Objective and scope

Replace notify-send subprocesses in Files and the Desktop external-daemon route with one reusable asynchronous D-Bus client. RediWM already has a native compositor notification daemon (src/notifications/manager.zig). Retain it and the embedded Desktop direct manager route. Do not redesign the daemon, UI, filesystem authorization, job admission, or notification ownership. No dependency on shared filesystem safety, live search or private file-transfer protocol work.

## Design rule: reuse first

Use existing transport, asynchronous opener, event loops, lifecycle owners, capacity notification and recovery primitives wherever their contracts permit. Prefer a small shared client and thin producer adapters. Do not introduce a dedicated thread, new event-loop abstraction, service framework, new D-Bus library or elaborate module hierarchy by default. Any additional infrastructure requires evidence that existing infrastructure cannot meet the requirements. Determine file layout from actual responsibilities.

## Existing source evidence (preliminary)

- src/files/io_coordinator_notify.zig: master snapshot uses up to eight notify-send children, nonblocking reaping and shutdown cleanup.
- src/notifications/manager.zig: existing daemon, direct postNotification, history, presentation and session services.
- src/dbus/README.md and connection_calls.zig: bounded transport, asynchronous replies, capacity observer, close/disconnect contracts. Synchronous openSession uses poll during startup and is unsuitable on producer paths.
- src/dbus/opener.zig: asynchronous opener with explicit Hello and cancellation.
- src/media/client.zig: reference for capacity and callback ownership; reuse applicable primitives rather than copying media-specific discovery.
- src/files/AGENTS.md and io_coordinator.zig: Files service can outlive windows; coordinator has its own poll loop.

These observations are preliminary, not qualification of the integration branch. Pin and inspect the actual baseline after the Desktop migration.

## Invariants

1. Notification failure cannot alter a filesystem job outcome.
2. No blocking connect, authentication, reply wait or daemon-dependent work on compositor or filesystem worker paths.
3. No notification callbacks or delivery under filesystem publication leases.
4. Messages own all retained data; no borrowed job records, temporary formatting buffers or UI references.
5. Bound outstanding messages, bytes, requests, deadlines, retries and shutdown work.
6. Never replay uncertain delivery or fall back to another route after uncertain delivery.
7. Preserve admission-based notification ownership, correlation, localization, and success/cancel/partial/failure/unknown-outcome semantics.
8. Delivery is independent of window lifetime.
9. No new mandatory runtime dependency or idle polling.
10. Standard protocol works with built-in and external daemons; acknowledgement is not proof of display.

## Protocol and delivery

Implement org.freedesktop.Notifications.Notify at /org/freedesktop/Notifications, signature susssasa{sv}i, reply u. Initial scope: app name, icon, summary, body, required hints and timeout. Preserve existing producer content and expiration behavior. Terminal notifications use replacement ID zero and no actions. Validate UTF-8 and sizes; verify reply correlation, provenance and shape. Interactive actions, progress and replacement tracking are excluded.

Separate producer decision, queue admission, transport submission and daemon acknowledgement. Terminal outcomes include rejected/not submitted, acknowledged, and uncertain. Retry only when transport evidence proves no submission occurred and the original deadline permits it. A timeout, lost reply or ambiguous submission error is uncertain. Classify verified bus rejection separately from ambiguous daemon errors. Do not promise exactly-once delivery.

Use existing capacity notifications to resume work, not periodic polling. Distinguish absent daemon from disconnected bus; do not reconnect a healthy bus merely because the service is absent. Target the well-known service name under the existing routing policy. Recovery is bounded and demand-driven.

Queue limits must cover owned data, encoded transport buffers and callback state. Reject new work explicitly on saturation; do not silently evict admitted work or coalesce independent jobs. Initial discussion suggested 32 outstanding messages, eight in flight, 8 KiB payload, 256 KiB aggregate, five-second queue residence, three-second reply timeout, 250 ms to four-second reconnect backoff and one-second shutdown drain. These are illustrative candidates, not approved defaults. Derive actual limits from workload and lifecycle evidence.

## Batch A: mandatory evidence before implementation

A1. Pin integration baseline; inspect Files and Desktop terminal ownership, publication leases, routing, coordinator/service idle conditions, last-window closure and shutdown. Identify existing lifecycle owner for notifications and verify direct manager calls execute outside leases on the correct thread.

A2. Audit opener cancellation, Hello, submission failure atomicity, reply sender/correlation, capacity wakeup, timeout, disconnect and destruction contracts. Establish which failures prove non-submission. Do not assume a returned error is safe to retry. Verify Linux and FreeBSD support.

A3. Compare existing event-loop owners and existing wake/reaper facilities first. If necessary, evaluate a private loop driven by an existing owner, then a dedicated notification thread. Reject transport-wide event-loop refactoring unless evidence establishes necessity and owner approves scope. Measure completion bursts and resource costs. Define bounded shutdown including cancellation, callback retirement and any join; a drain timer alone is insufficient. Prefer lazy initialization; idle retirement only if justified.

A4. Define independent QA oracle for logical producer decisions, client submissions/classifications and actual daemon receipts. Finalize resource limits, integration contract and acceptance matrix. Record source references and unresolved blockers. Obtain implementation clearance.

## Implementation batches (after A and owner clearance)

B. Minimal shared message model and encoder; ownership and wire tests.
C. Shared asynchronous client using existing transport; bounded queue, recovery and shutdown; private-bus fault tests.
D. Thin Files lifecycle adapter, independent of windows; no job lifetime dependency on daemon availability.
E. Replace Files subprocess producer; preserve terminal decisions and localized content.
F. Replace Desktop external-daemon subprocess route; retain direct manager route and no fallback after uncertain delivery.
G. Independent QA and full Debug qualification.
H. Remove obsolete subprocess tracking only where unused; document contracts and dependencies.

Use focused commits and restartable checkpoints. No merge authorization implied.

## Qualification

Use a controllable private-bus daemon and independently count producer decisions, transport submissions and daemon receipts. Test built-in and external delivery; absent daemon and absent bus; slow authentication and replies; queue and transport saturation; daemon receipt followed by lost reply; daemon restart on healthy bus; session bus restart; malformed or wrong-provenance replies; last-window closure; headless service shutdown; concurrent independent jobs; Desktop-originated duplicate suppression; localized success, cancel, partial, failure and unknown outcomes; allocation failure; repeated connection failures; idle wakeups; shutdown during authentication and reply dispatch; external routing; notify-send absent; Linux and FreeBSD lifecycle behavior. Add deterministic submission-error and shutdown-race tests based on A2/A3. Native FreeBSD qualification must not be claimed without evidence.

Measure producer enqueue latency, coordinator latency, compositor frame timing, memory, descriptors, threads, idle wakeups and complete shutdown duration. Subprocess elimination is expected; do not claim other performance gains without measurements.

## Self-review and open decisions

The initial design prematurely selected a private notification thread and seven-file layout. Withdraw both defaults. Existing event-loop integration must be investigated first. Other unresolved findings: shutdown deadline must include retirement; retry safety needs transport proof; daemon absence differs from bus loss; resource limits lack workload evidence; direct manager context needs verification; reply provenance and error semantics need audit; permanent resource cost may outweigh transient subprocess cost; independent receipt oracle is mandatory.

Architecture direction accepted for planning. Implementation readiness pending A1–A4. Keep the solution small; extend existing infrastructure only when a demonstrated requirement demands it.
