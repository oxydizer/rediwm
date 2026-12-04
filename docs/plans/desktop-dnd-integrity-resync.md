# Upstream synchronization and targeted re-audit

Upstream 9dd74c655bcdba3aa29d6f02b25301cfcd0de3c0 merged into test branch at 7e43503ae613e837417d97acf710c97720ce2ef0 via PR 176. Historical baseline e81089aae22858d1236931066fc78b2a83768de7 remains pinned.

Files is authoritative for intended transfer semantics: native move, Ctrl copy, external negotiation per Files, Trash operation, no implicit links. Preserve Desktop layout-only behaviour. Do not reproduce known lifecycle defects merely for parity.

Targeted revalidation at merge checkpoint:
- embedded.zig:538–578 still classifies empty desktop as link, prefers copy there and move for folders, does not consult Ctrl at release. watcher.zig:554–611 still reports success after submission and link dispatch remains.
- client_dnd.zig:171–232 still finishes on errors and before canonical reply. client_clipboard.zig:15–57 still releases optional staging lease on completion. Potential staging race remains unverified live.
- input/drag.zig:14–78 still negotiates Ctrl for client offers; cancellation now also handles hybrid zones before existing Wayland cancellation path.
- io_common.zig now centralizes fsync retry and per-job in-flight counts. io_move.zig:90–133 retains lstat, no-replace rename, collision and cross-device outcomes. Further coordinator/executor audit required.
- TESTING.md, Files AGENTS.md, IPC/input and build infrastructure changed; use current interfaces for harness, not historical line numbers.

Original incident was not data loss (see incident resolution). No builds or live tests performed. No production changes made by audit workstream. Next: trace current coordinator, cleanup, cancellation and terminal job evidence; then implement isolated filesystem oracle and gesture harness.
