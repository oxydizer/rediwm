# BC7.3 / D3.6 qualification

## BC7.3a — deterministic production integration (2026-12-14)

Owner-run Debug qualification, feature branch commit `80a2ca2b`. Both
`REDIWM_BACKDROP_CAPTURE` and `REDIWM_BACKDROP_GAUSSIAN` were unset, along
with the D3 contrast experimental selectors. The sweep gate also checked
the compositor log for exactly one `backdrop capture: full` and one
`backdrop gaussian: paired` line per session.

| Renderer | Contrast | Backdrop | Fail | Skip |
|---|---:|---:|---:|---:|
| GLES2 | 25 | 5 | 0 | 0 |
| Vulkan | 25 | 5 | 0 | 0 |
| **Total** | **50** | **10** | **0** | **0** |

The plain framed phase sweep's four measured relative luminance values
were identical within each renderer. Plain means were 0.508715 on GLES2
and 0.508716 on Vulkan; framed means were 0.499881 and 0.499875.
These are stability samples, not a cross-renderer pixel-equivalence gate.
Scale 1, scale 1.5, rotation, dual-output contrast and mixed-output
reconfiguration/reconstruction were covered. Physical mixed-refresh output
remains open.

## D3.6d — native mean/median performance comparison (pending)

`tests/taskbar_contrast_perf.py` runs the accepted BC5 fixture on one
regular Debug GLES2 binary with full capture and paired Gaussian in
every session. Each repeat runs median then arithmetic mean and then the
reverse order. It measures refresh-paced window overlap, popup overlap,
and autonomous menu animation. The runner writes metadata, raw sessions,
a per-workload summary and within-pair deltas. Interpret regular CPU and
GPU p50/p95/p99, input delivery and taskbar paint counts; compare
the same workload in the same pair and do not interpret input-limited
runs as clean timing comparisons. Headless data is not native performance.

The arithmetic-mean selector is GLES2-only in `scene_pass_draw.c`:
`!p->vk && contrast_mean_baseline()`. Vulkan always uses the retained
five-point median, so it cannot participate in a meaningful mean-vs-median
A/B using this selector. Vulkan's median integration passed BC7.3a.

Run from an active text VT (without an existing compositor controlling DRM):

```sh
cd ~/Projects/rediwm-taskbar-surface-material
git pull --ff-only
unset REDIWM_BACKDROP_CAPTURE REDIWM_BACKDROP_GAUSSIAN REDIWM_D3_CONTRAST_MEAN REDIWM_D3_CONTRAST_GRID REDIWM_D3_EXPERIMENT REDIWM_D3_GPU
python3 tests/taskbar_contrast_perf.py --out "$HOME/bc7-d36d-native"
```

Record the results before deciding whether D3.6d can close. The earlier
headless D3.6d comparison (idle/drag/swap/reveal) remains valid historical
evidence but does not substitute for native timing.

## D3.6e — final integration status

BC7.3a passed on both renderers. Native visual confirmation of the
border-crossing foreground and surface flicker scenario and physical
mixed-refresh output remain open. No production algorithm change in
this checkpoint.
