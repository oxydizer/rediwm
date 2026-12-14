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

## D3.6d — native mean/median performance comparison (PASS)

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

### Native results (2026-12-14)

Eight sessions, 24 workload records, two AB/BA repeats, 20 seconds per
workload. All 52,784 requested movement inputs were delivered, with zero
late or skipped inputs and zero dropped GPU samples.

Matched median-minus-mean differences (median of four pairs, ms):

| Workload | CPU p95 | GPU p95 | CPU p99 |
|---|---:|---:|---:|
| Overlap | -0.000886 | -0.000080 | -0.009202 |
| Popup | -0.005225 | +0.000680 | -0.019904 |
| Menu | +0.002718 | +0.000060 | +0.077267 |

The GPU p95 differences are below one microsecond. Continuous-motion
reblur counts match. Menu CPU p99 increases by about 77 microseconds
in the matched median; retain this caveat. No material GPU regression
was measured. Retain the five-point median. This regular-build run
does not measure physical presentation intervals or texture allocations.
Earlier traced BC5 results provide separate evidence, not measurements
of the mean/median difference. Earlier headless idle/drag/swap/reveal
results remain historical evidence.

Archive: bc7-d36d-native.tar.gz
SHA-256: 42852f8f59cd22e745bcd38070d46b0432298d91012ee65051557d3e2b3322b5
Binary SHA-256: f6564caa8e7c2841645d487eef508fd53f131e30c687e45fd141186ff90e8900

The remaining native visual gate will be combined with installed-package
ReleaseSafe qualification after the final Debug regression.

## D3.6e — final integration status

BC7.3a passed on both renderers. Native visual confirmation of the
border-crossing foreground and surface flicker scenario and physical
mixed-refresh output remain open. No production algorithm change in
this checkpoint.

## BC7.4 and BC7.5 — final qualification (2026-12-14)

Owner reports PASS for final Debug build, regression suite and shader
verification. Installed-package visual qualification on GLES2 and Vulkan
passed six of seven checks per renderer: border-crossing stability,
foreground adaptation, foreground flicker, overlapping glass, popup
animation and continuous window movement.

Auto-hide/reveal failed on both renderers. Popup anchoring appears to use
the output edge or hidden taskbar geometry rather than the revealed
rectangle. Track separately in [issue #288](https://github.com/oxydizer/rediwm/issues/288).
The owner explicitly excludes this defect from the material workstream
and accepts proceeding without its fix. Master reproduction and root
cause remain unverified; this is a qualification exception, not a PASS
for auto-hide. Physical mixed-refresh output qualification remains open.
