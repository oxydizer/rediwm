# Files → Desktop DnD baseline: reproduced

## Environment

User's private headless-compositor qualification on `test/desktop-dnd-integrity`, commit `69b12839770e88496d9b0d0ce2acf9f42c23c1bf`, December 4, 2026.

Command: `dbus-run-session -- python3 tests/desktop_dnd_qualification.py files-move`.

Disposable fixture root: `/tmp/rediwm-dnd-eprjhev4`. Source coordinate `(518,264)` hit Files window 1. Destination `(1100,300)` hit `target_type: desktop`. Both coordinates confirmed before release.

## Result

**Confirmed baseline regression, not ordinary source deletion.**

- Source: `files/integrity-fixture.txt`, 32-byte regular file, SHA-256 `88e4a45bd2ea9013a6a34ffb7cbb5d84c661917bf27809e00b5c818221ab2168`.
- After default drag, original remained a regular 32-byte file with unchanged digest.
- Destination: `desktop/integrity-fixture.txt` became a symbolic link to `/tmp/rediwm-dnd-eprjhev4/files/integrity-fixture.txt`, not a moved regular file.
- Files I/O subscription observed no qualifying move job; the test timed out before its filesystem oracle raised `AssertionError: Desktop created an implicit symlink instead of a transfer`.
- The compositor started, Files opened, and `hit_test` confirmed the Desktop target. No actual deletion was observed.
- User reported `zig build test-files && zig build test && zig build` passed, and all four Python oracle self-tests passed in the previous qualification.

## Evidence retained on user's machine

`/tmp/rediwm-dnd-eprjhev4/` contains `before.png`, `after.png`, `jobs.jsonl`, `files.log`, and `runtime/compositor.log` along with disposable source and Desktop fixtures. This repository does **not** contain those logs; they remain on the user's machine.

## Scope and follow-up

This establishes **one** native Files→Desktop default-move regression on the tested branch. It does not yet qualify Ctrl-copy, Desktop→Files, cancellation, folder/Home, Trash, multi-selection, or candidate production fixes. Default behavior must use Files I/O move semantics and preserve regular-file type/content; implicit symlink is a failure. No production changes in this audit branch.
