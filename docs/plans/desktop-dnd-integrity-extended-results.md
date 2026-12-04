# Desktop DnD qualification: extended outbound matrix

Baseline: `6668596aabc66201849649bf78e1fa3a8e132d99`. Operator ran the isolated headless harness under `dbus-run-session`. Harness changes are confined to tests and documentation.

| Direction | Fixture | Operation | Result | Evidence |
|---|---|---|---|---|
| Desktop → Files | Regular file | Move | PASS | `/tmp/rediwm-dnd-ucophza3` |
| Desktop → Files | Regular file | Ctrl-copy | PASS, inode oracle | `/tmp/rediwm-dnd-akv578ru` |
| Desktop → Files | Directory with nested regular file and dangling symlink | Ctrl-copy | PASS | `/tmp/rediwm-dnd-t5d117zz` |
| Files → Desktop | Regular file | Move | FAIL: unintended symlink | `/tmp/rediwm-dnd-eprjhev4` |
| Files → Desktop | Regular file | Ctrl-copy | FAIL: unintended symlink | `/tmp/rediwm-dnd-qgt2mgem` |

`python3 tests/desktop_dnd_integrity.py`: 5 tests, OK. The directory case checked recursive type, byte hashes, symlink targets, source retention, and distinct regular-file inode identities. Reported SHA-256 for nested file: `7fd3d9d90fbd40d6bbead58ef90b07a5ec0720fef92ceb35a593e8681eed9aa9`. No observed ordinary-file data loss.

Pending: directory move; standalone genuine/dangling symlink move/copy; multi-selection; Ctrl timing changes; cancellation/rejection; conflicts/failure and service disconnect. Coordinate calibration has been operator-confirmed for fixtures at (1230,48) and Files target at (600,400); verify per screenshot before each run. Upstream implementation workstream owns production DnD fixes.
