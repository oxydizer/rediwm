# Scheduling and compositor latency

## Where a pointer event can wait

The main Wayland thread dispatches input (`src/input/motion.zig`) and output
frame events (`src/output/frame.zig`). It builds and commits frames. RediWM
does not have a separate application-level KMS loop to elevate. Prioritizing
only this thread can reduce time waiting to run. It cannot make an outstanding
storage request or a driver wait finish sooner.

Desktop scans and launches already use `desktop/watcher.zig`. Transfers
use `desktop/transfers.zig` and the Files service. The Trash observer
publishes atomically in `desktop/trash_monitor.zig`. These are separate
from input dispatch. Worker queues still use mutexes, so avoid holding
one while launching, scanning or writing. Startup services and early
workers can precede the asynchronous RTKit reply. This is why inherited
Linux scheduling is normalized at entry, before creating them.

A specific blocking path was `session/layout_autosave.zig` calling
`workspace_persistence.zig` on the event loop. Edits arm a ten-second
timer. Leaving tiled mode can also trigger the save. A changed snapshot
caused directory creation, write, file sync and rename on this thread.
The compositor now serializes the live layout and hands owned bytes to
a lazy worker. One active and one pending snapshot bound queue growth.
Only a successful rename advances the worker's hash. Teardown waits for
the final snapshot, so slow storage can still delay exit. Explicit named
saves and in-memory serialization still run on the compositor thread.

## Policy and precedents

* [KWin](https://github.com/KDE/kwin/blob/master/src/utils/realtime.cpp)
  requests minimum RR with reset-on-fork where supported. Its
  [Wayland startup](https://github.com/KDE/kwin/blob/master/src/main_wayland.cpp)
  lowers ambient CAP_SYS_NICE. RediWM needs no newly installed capability.
* [Mutter's KMS setup](https://github.com/GNOME/mutter/blob/main/src/backends/native/meta-kms.c)
  prefers conventional high priority for modesetting and normal priority
  without it, with a debug override. Its
  [native thread code](https://github.com/GNOME/mutter/blob/main/src/backends/native/meta-thread.c)
  handles both high priority and real time through RTKit.
* [RTKit](https://github.com/heftig/rtkit/blob/master/rtkit-daemon.c)
  uses reset-on-fork for both forms of elevation, with authorization,
  per-user limits and a canary. A direct scheduler call lacks that watchdog.
  RediWM requests the kernel's minimum RR through RTKit, then directly,
  then tries negative nice (target −5) through RTKit and directly. Normal
  scheduling remains usable on refusal. Check the startup log for the
  effective result. The greeter skips elevation.
* [Linux scheduler inheritance](https://man7.org/linux/man-pages/man7/sched.7.html)
  resets real time and negative nice for newly created children. Exec
  preserves scheduling, so restart requires verified demotion and no
  unresolved realtime request. Both RT paths require a SIGXCPU guard and
  a hard runtime limit of at most 200 ms, respecting lower existing and
  broker limits. The soft limit is at most half the hard limit.
  [RLIMIT_RTTIME](https://man7.org/linux/man-pages/man2/getrlimit.2.html)
  covers continuous RT CPU consumption and is inherited by launched programs.
  A blocked compositor can stall without tripping it.
* [FreeBSD rtprio_thread](https://github.com/freebsd/freebsd-src/blob/main/sys/kern/kern_resource.c)
  reports the calling thread's class and native priority with thread ID
  zero. Nice is process-wide. The
  [native interface](https://github.com/freebsd/freebsd-src/blob/main/sys/sys/rtprio.h)
  does not establish equivalent child reset and continuous-runtime protection.
  RediWM reports the policy and leaves it unchanged. Only the diagnostic
  code was cross-compiled here. Native FreeBSD verification remains open.

## Ananicy-cpp compatibility (Classic, issue #815)

Ananicy-cpp can move real-time tasks to the root cgroup when its
`cgroup_realtime_workaround` option is enabled. That can remove the
compositor from the session that logind uses for power actions.
The [CachyOS rule configuration](https://github.com/CachyOS/ananicy-rules/blob/master/ananicy.conf)
describes this risk, including problems with polkit.

Classic now makes a startup-only, asynchronous systemd `GetUnit` query
for `ananicy-cpp.service`, then reads `ActiveState` if the unit is loaded.
Neither request loads or starts a service. Each has a one-second timeout.
An active, transitioning or otherwise unverified loaded unit suppresses
both RTKit and direct RR, but keeps the existing negative-nice fallback.
An absent or inactive unit leaves the ordinary scheduling order intact.
The startup log gives the reason for an RR suppression.

This is deliberately conservative. The [upstream configuration](https://gitlab.com/ananicy-cpp/ananicy-cpp/)
can use a default path or `ANANICY_CPP_CONF`. Versions and distributions
can differ (including `/etc/ananicy.d/ananicy-cpp.conf` and
`/etc/ananicy.d/ananicy.conf`). The current file does not prove what the
daemon loaded when it started. An active daemon therefore suppresses RR
even if an administrator has disabled its workaround. RediWM never alters
the daemon configuration, re-parents processes, or bypasses logind/polkit.

For an older RediWM build, a system administrator can verify the actual
Ananicy-cpp configuration path and change
`cgroup_realtime_workaround = false`, then restart Ananicy-cpp and start
a fresh desktop login. A process already moved from its session is not
repaired by the config edit. The new automatic check still chooses
conventional scheduling while the service is active.

For a manually started daemon, a different unit name, an unavailable
system bus, or a daemon started after login, the startup query cannot
establish its activity. Set `REDIWM_DISABLE_REALTIME=1` in the compositor
process environment before starting a fresh session to suppress both RR
paths explicitly. This does not suppress the nice fallback. The check
does not monitor service changes after startup and introduces no polling.
Clint does not currently use this Classic scheduling-elevation path.

## Linux observations

Private headless GLES2 sessions on Linux 7.3.6-zen, scale 1, Mesa iris.
In three ReleaseSafe trials per build, the test hook held the first autosave
sync for 250 ms when switching from tiling to Canvas. A second IPC client
sent one pointer request once the hook signaled it had entered sync.
Both builds used RR 1 through RTKit. Before the worker, replies took
252.8, 252.5 and 252.9 ms. With the worker, they took 2.3, 2.7 and
3.5 ms. The new thread ran at normal priority and nice 0 each time.
This isolates the impact of one delayed write. The elapsed times include
the mode change and test instrumentation.

The table compares scheduling modes on the same pre-worker ReleaseSafe
frame-trace build. Each cell is the p99 pointer IPC round trip in ms,
about 480 sequential requests over four seconds per cell. The input
probe and load generator ran in separate processes. Background build
activity varied. Treat these short runs as exploratory.

| Workload | Normal | Nice −5 | RR 1 |
| --- | ---: | ---: | ---: |
| No added load | 0.673 | 0.604 | 0.572 |
| Repeated creation and deletion of 100,352 empty files | 0.607 | 0.681 | 0.451 |
| 64 KiB writes with fdatasync and 1 ms pauses | 0.675 | 0.644 | 0.612 |
| Repeated 128 MiB allocations and releases | 0.660 | 0.615 | 0.438 |
| Three busy processes pinned to the event thread's CPU | 1.860 | 1.812 | 0.189 |

With the CPU pinned, 3, 0 and 1 intervals between committed frame starts
exceeded 25 ms respectively. Headless cadence includes damage scheduling
and synchronous presentation. These counts cannot establish physical
deadline misses. A separate Debug run during parallel Zig builds gave
p99 of 1.289, 1.279 and 0.827 ms respectively. An 80 ms process pause
produced a maximum request time over 80 ms with every policy.

Across all three policies the sampled workers ran at normal nice 0 or
batch nice 19. A desktop entry launched after the scheduling decision
reported normal nice 0 with empty effective and ambient capabilities.
A separate unprivileged RTKit fixture exercised the platform tests for
thread and fork inheritance and busy-loop demotion at a 20 ms soft limit
with a 40 ms hard limit. Direct privileged tests skip on this account.

## Reproduction and limits

Run the comparison in [TESTING.md](../../TESTING.md) and
`python3 tests/workspaces.py --persistence-only`. The latter holds the
first workspace file sync in a private compositor, exercises pointer IPC
and layout changes, then checks the latest snapshot after shutdown.

The metadata workload did not reproduce deletion of hundreds of gigabytes
of populated caches. Allocation churn did not force reclaim or swapping.
To attribute a real incident, correlate input and presentation gaps on a
spare DRM session with scheduler wake-to-run delay, blocked stacks, I/O
and memory pressure, and GPU commit times. Compare repeated runs under
the same refresh, renderer and load. The existing event and paced probes
measure different things, so report each separately.
