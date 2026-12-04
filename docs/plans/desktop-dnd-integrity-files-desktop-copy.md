# Files → Desktop Ctrl+copy baseline: reproduced

## Environment
User's private headless compositor, audit branch `test/desktop-dnd-integrity`, runner at `69b12839770e88496d9b0d0ce2acf9f42c23c1bf`. Command: `dbus-run-session -- python3 tests/desktop_dnd_qualification.py files-copy`. Evidence root: `/tmp/rediwm-dnd-qgt2mgem`. Source hit Files window 1 at (518,264); target hit Desktop at (1100,300); user confirmed calibration. Runner held Ctrl during the drag.

## Result
**Confirmed baseline regression.**
- Expected: copy, source remains and destination is a regular file with identical content.
- Actual source: regular file, 32 bytes, SHA-256 `88e4a45bd2ea9013a6a34ffb7cbb5d84c661917bf27809e00b5c818221ab2168`, unchanged.
- Actual destination: symbolic link to `/tmp/rediwm-dnd-qgt2mgem/files/integrity-fixture.txt`.
- Files I/O observer saw no qualifying copy job and timed out; runner failed with `AssertionError: Desktop created an implicit symlink instead of a transfer`.
- Compositor and Files launched; Desktop target hit-test succeeded. No source deletion occurred.

## Conclusion
Both default Files→Desktop move and Ctrl-copy currently create implicit symlinks on the tested baseline. Neither starts the expected Files I/O job. The source remains intact in both tests. This is a second independent red case; no production fix is present in this audit branch.

Evidence is retained locally under `/tmp/rediwm-dnd-qgt2mgem/` (screenshots, protocol/client log, job events, compositor log and disposable fixtures); logs are not uploaded here.
