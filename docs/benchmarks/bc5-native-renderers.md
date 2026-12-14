# BC5: Native GLES2 and Vulkan comparison

## Result

On the tested RX 6700 XT, GLES2 remains faster in measured GPU p95 time, while Vulkan delivers comparable physical presentation cadence. This is a qualification screen, not a general ranking of graphics APIs.

## Method

Native DRM, one fixed-refresh SDR output at 164.958 Hz, scale 1, full-resolution backdrop capture and paired 25-lookup Gaussian on both renderers. Eight sessions, 24 workloads: GLES2/Vulkan and Vulkan/GLES2, regular and traced Debug builds. Each workload runs 26 seconds after two seconds of warm-up. GLES2 is the reference. Timing values below are medians of the two regular-build trial percentiles, not pooled frame percentiles. Presentation and storage use traced trials.

Reproduce from an active text VT with `scripts/taskbar-backdrop-renderers.sh`. Retain metadata.json, summary.csv, paired.csv and session logs. See [capture plan](../plans/taskbar-backdrop-capture.md).

Original archive: bc5-native-renderers-20261213-232116-fk6i8I.tar.gz
SHA-256 of supplied archive: bfef1943403f2a97d4ebcee97613afbad3fc9c8e5f04f0cc0cc5f2758eeb1bfc

Regular binary SHA-256: 067b6a7e88dab022c7faf11efd12850f3860c120944b35ca4a317f2571fa0787
Traced binary SHA-256: 59f087eef81a3d595f838edd870247c2db69e7fe02f54fae3bc3cb6fcfd805c5

## Measured timing (ms)

| Workload | Renderer | CPU p50 | CPU p95 | CPU p99 | GPU p50 | GPU p95 | GPU p99 |
|---|---|---:|---:|---:|---:|---:|---:|
| Overlap | GLES2 | .350671 | .519799 | .574830 | .249740 | .513460 | .525360 |
| Overlap | Vulkan | .088615 | .542388 | .550308 | .660215 | .698060 | .917540 |
| Popup | GLES2 | .559500 | .618679 | .648886 | .524300 | .576200 | .578400 |
| Popup | Vulkan | .604196 | .653080 | .711807 | .685880 | .747030 | .759165 |
| Menu | GLES2 | .447727 | 1.127066 | 1.182041 | .129920 | .503720 | .517660 |
| Menu | Vulkan | .486756 | 1.186609 | 1.205596 | .243510 | .655810 | .689300 |

Vulkan GPU p95 is 36.0%, 29.6%, and 30.2% higher respectively; CPU p95 is 4.3%, 5.6%, and 5.3% higher. Absolute GPU p95 differences are .18460, .17083, and .15209 ms. The refresh period is approximately 6.062 ms; GPU elapsed time is not the complete frame budget.

## Physical presentation and storage

| Workload | GLES2 Hz | Vulkan Hz | GLES2 missed | Vulkan missed | GLES2 peak bytes | Vulkan peak bytes |
|---|---:|---:|---:|---:|---:|---:|
| Overlap | 164.918 | 164.880 | 2 | 4 | 8778768 | 8778772 |
| Popup | 164.803 | 164.957 | 8 | 0 | 20842928 | 20842932 |
| Menu | 154.179 | 154.202 | 259 | 258 | 20842928 | 20842932 |

Cadence and peak storage are medians of traced trials; misses are sums across both directions. Presentation p95 is 6.063 ms for all six combinations. Menu cadence counts animation bursts, not intentional gaps. Both renderers have zero dropped GPU queries, zero failed tracked allocations and zero measured steady-motion allocations. Menu allocation counts total 26 per renderer across traced trials. Across all sessions Vulkan overlap has two skipped and one late input; GLES2 popup has five skipped and two late inputs. Do not attribute all presentation misses to rendering. Storage is tracked logical internal image storage, not total GPU memory.

## Audit history (reported qualification checkpoints)

The preceding headless audit identified instrumentation overhead and redundant descriptor work. The optional wlroots hook reduced measured queue calls from four to three while retaining the standalone end marker for coverage of later work. Median CPU p50 instrumentation overhead fell from 57 to 12 microseconds in the paired headless screen; p95 depended on order. The eight-entry frame-local descriptor cache increased reuse from 21.5% to 46.9%, reducing allocations from 54.7 to 37.3 per frame. Attachment synchronization and upload-image teardown fixes cleared reproduced Khronos diagnostics in the targeted capture and two-output replay. Retained RADV captures reportedly showed twelve invalidations, four flushes, no recorded DCC decompressions and 0.53–0.64% barrier attribution. These are earlier audit results, not measurements extracted from the native CSV archive.

## Limits and disposition

Only two trial directions per build, one GPU and one physical output. Renderer-specific timer scopes constrain attribution; overlap GLES2 GPU p50 varies sharply by order (0.00024 ms in AB), so median timing is not a robust speedup claim. Normal inter-submit gaps remain unquantified. Shared autonomous menu cadence remains a separate investigation. The owner accepted single-output performance and subsequently reported successful installed-package Vulkan visual use after rebase. Physical mixed-refresh multi-output qualification remains open. Native measurements predate the rebase; do not relabel them as final ReleaseSafe measurements. No production defaults are changed by this report.
