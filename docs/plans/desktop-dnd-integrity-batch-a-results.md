# Batch A — inbound external negotiation and withdrawal, first live run

Operator run on 2026-12-04, QA runner commit `80890fa80a6b01e609975d71633d93efcb002dbf`. Isolated `dbus-run-session` + headless compositor per scenario. Source: Files (518,264); external target (190,350); Desktop re-entry endpoint (1100,300). All cases used disposable private fixtures.

**Summary: 8 PASS, 2 FAIL, of ten cases.** Unit suites each passed 6/6; `git diff --check` and Python compilation passed. The wrapper returned exit code 1 because two live cases failed.

| Source gesture | External mode | Result | Evidence |
|---|---|---|---|
| Files move | Reject | PASS | `/tmp/rediwm-dnd-nkjgwghk` |
| Files move | Copy-only | PASS | `/tmp/rediwm-dnd-e5r61skp` |
| Files move | Disconnect | PASS | `/tmp/rediwm-dnd-hwhr1v5j` |
| Files move | Leave Desktop, release over reject | PASS | `/tmp/rediwm-dnd-4momamdy` |
| Files move | Leave Desktop, return and drop | **FAIL** | `/tmp/rediwm-dnd-hqe03xv2` |
| Files Ctrl-copy | Reject | PASS | `/tmp/rediwm-dnd-ulw1t733` |
| Files Ctrl-copy | Copy-only | PASS | `/tmp/rediwm-dnd-mlrksiew` |
| Files Ctrl-copy | Disconnect | PASS | `/tmp/rediwm-dnd-i83356tv` |
| Files Ctrl-copy | Leave Desktop, release over reject | PASS | `/tmp/rediwm-dnd-we3xntmm` |
| Files Ctrl-copy | Leave Desktop, return and drop | **FAIL** | `/tmp/rediwm-dnd-vsyrhl2i` |

Batch directory: `/tmp/rediwm-dnd-batch-a-nrsc_amc`; case logs `05.log` and `10.log`, full machine-readable `results.json`. Filesystem manifests in each case's `before.json` and `after.json`; logs `files.log`, `external.log`, `jobs.jsonl`; metadata in `run.json`.

## Interpretation and qualification limits

- Eight explicit PASS results include the test-only external-client URI negotiation and unchanged native-source/destination assertions. Copy-only fixture receives a URI list but does not copy actual contents; these do not independently establish a completed file transfer.
- Both re-entry cases exited nonzero, but the operator's consolidated summary does **not** include the underlying error, after-manifest or negotiated action. Do not classify these as confirmed implicit symlinks, data loss or protocol failure until reviewing retained `05.log`, `10.log` and case artifacts. The previously established implicit-symlink baseline is a plausible cause, not new evidence for these two cases.
- The harness demands that the rejecting target explicitly logs a negotiation and departure; these positive cases also demand an expected terminal Files job, independent filesystem results, and correct action. Whether each of these assertions ran for the two failures requires the individual logs.
- Next: inspect existing case logs (no re-run) to distinguish an expected production defect from test fixture/timing/calibration issues, then complete remaining Batch A coverage: move-capable external target and unsupported combinations.
- No production changes, master merge, or actual data-loss finding.
