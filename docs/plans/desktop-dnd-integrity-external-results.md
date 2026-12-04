# Desktop DnD: external Wayland target qualification

Recorded 2026-12-04. Test-only QA branch `test/desktop-dnd-integrity` at `50055351df42fb682e3d55f4acf11f25e3b805f2`. Six operator-run cases, each in a private headless compositor and `dbus-run-session`, targeting the standalone test client `tests/desktop_dnd_target_client.c`. The client was compiled at run time by `tests/desktop_dnd_qualification.py`.

| Case | Result | Evidence |
|---|---|---|
| `desktop-move --external reject` | PASS | `/tmp/rediwm-dnd-cxp7cf3h` |
| `desktop-copy --external reject` | PASS | `/tmp/rediwm-dnd-fn7upfsb` |
| `desktop-move --external copy-only` | PASS | `/tmp/rediwm-dnd-ick9mb8v` |
| `desktop-copy --external copy-only` | PASS | `/tmp/rediwm-dnd-ocf3bakq` |
| `desktop-move --external disconnect` | PASS | `/tmp/rediwm-dnd-p4th8wuz` |
| `desktop-copy --external disconnect` | PASS | `/tmp/rediwm-dnd-vllmbnou` |

All commands exited 0. Each logged source hit at Desktop (1230,48), target hit at external client window ID 2 (550,350). All logged identical 32-byte regular original (SHA-256 `88e4a45bd2ea9013a6a34ffb7cbb5d84c661917bf27809e00b5c818221ab2168`) still present, with no destination entry. The negative qualification checks preserved initial source/destination/referent manifests and observed no new Files service job within five seconds.

The `reject` test client requires `enter`, offered `text/uri-list`, explicit `reject` and `leave` without `drop` or `finish`. `disconnect` requires `enter`, offered URIs and a successful client exit without `drop` or `finish`. `copy-only` requires `enter`, explicit accept, action 1 (copy), one drop, URI contents matching the disposable source path, and one `finish`. It does **not** write a destination file: this tests protocol negotiation and payload delivery, not external-app file copying.

Before qualification, operator `git diff --check`, `py_compile`, `desktop_dnd_integrity.py` (6/6) and `desktop_dnd_action_tests.py` (6/6) all passed. The external native client compiled and ran in all six cases.

## Scope

- No production code changed. This qualification is only for Desktop → external client with a single disposable regular file.
- The five-second negative observation window does not exclude later asynchronous effects, though no such effect was observed.
- The copy-only client consumes a URI, not file contents. It does not independently copy files.
- Files → Desktop modifier transitions, conflict handling, staging and the previously observed inbound implicit-symlink/dangling-symlink defects still need separate qualification.
