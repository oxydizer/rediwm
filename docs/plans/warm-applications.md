# Warm applications

**Shipped scope on this branch.** Calculator and System Monitor support
opt-in preparation and clean-window retention on Linux. Both default to
Never. See the [user guide](../wiki/Apps-and-Services.md#warm-applications)
and [integration test](../../tests/warm_apps.py). The managed client closes
the old window and reinitializes in the same process. It reports readiness
and PSS through a private socket. Automatic uses a bounded frequency score.
Firefox and other user-selected launchers now have a separate experimental
prelaunch path. They close normally. Always ready queues a new prelaunch
after a revealed app exits cleanly. Automatic remains one-shot. Settings distinguishes their
Wayland responsiveness check from the private readiness acknowledgement.
Freezing remains a proposal. The original design and qualification goals follow.

**Proposal.** Give a plain app launch a chance to show a window that already
has content. Aim for the next display refresh when the buffer fits the target
output. Measure how soon the app accepts input separately.

Start with one opt-in app, RediWM Calculator, and one hidden window per login.
The first click consumes the prepared window. Closing it still exits normally.
This tests the speed benefit before changing what Close means or giving the
compositor control over process suspension.

## Firefox prelaunch check

Three ReleaseSafe pairs used the new compositor implementation with an
offline profile, a local page, a three-second hold, and a private 60 Hz
headless GLES2 output. The first run primed the filesystem and profile.
Every dock click reused the prepared Firefox process. The ordinary close
request ended that process in every pair.

| Trial | Warm content visible | Address-bar response | PSS |
| --- | ---: | ---: | ---: |
| 1 | 10.7 ms | 111.9 ms | 519.6 MiB |
| 2 | 11.5 ms | 95.5 ms | 473.8 MiB |
| 3 | 9.8 ms | 108.7 ms | 475.7 MiB |

The median response was 108.7 ms compared with 755.8 ms for a full restart
with primed files. The first-content median of 10.7 ms is an IPC pixel
observation. This check cannot establish physical display latency. Reproduce
with `python3 tests/warm_applications.py --prelaunch --trials 3 --dwell 3`.
The earlier experiment below used a different mechanism.

## Firefox experiment

**Recommendation.** Pursue a small opt-in pilot. The same Firefox process and
window handled all ten warm clicks. This saved about 757 ms to usable content
with a verified typed response versus restarting Firefox, at a median cost
of 470 MiB of retained PSS. That cost favours a few frequently used apps.
This experiment changes no installed code.

[Benchmark](../../tests/warm_applications.py) · [Reproduction](../../TESTING.md#further-checks) · [Trial data](warm-applications-firefox.json)

### Results on this machine

Firefox 161.0.1, Intel Core i9-12900H, Intel graphics, RediWM ReleaseSafe
at `e8e991a8`, Linux headless GLES2, 1280 × 720 at 60 Hz, scale 1, animations
off. Values are milliseconds from the dock click, rounded to one decimal.
Each pair used the same disposable offline profile and local page. Order
alternated. The initial launch took 1,565 ms with a new profile and unknown
page-cache state. Exclude it from both groups. No verified cold boot was run.

| Observation | Trials | Median | p95 |
| --- | ---: | ---: | ---: |
| Restart after priming, page visible | 10 | 859.9 | 1,211.3 |
| Restart after priming, page visible and address bar responding | 10 | 859.9 | 1,211.3 |
| Warm page visible | 10 | 18.1 | 18.9 |
| Warm address bar focused | 10 | 52.2 | 85.3 |
| Warm page visible and address bar responding | 10 | 102.7 | 135.6 |

Firefox can accept the shortcut while loading. In the restart runs the
page marker appeared last or alongside the typing marker, so both timings
coincided. With ten trials the nearest-rank p95 is the slowest observation.
The median prelaunch took 840 ms to the post-load title signal. Over the
last second of a three-second hold, the browser tree used a median 0.98%
of one core. That short sample includes startup work. PSS covered all ten
processes in each warm trial and excludes any unaccounted GPU allocations.

### What the prototype exercises

A private RediWM session starts Firefox through a desktop entry with an
offscreen placement rule and no focus. A post-load title change crosses
from the local page to Firefox's UI. The fixture then minimizes the window,
moves it into place and clicks a real dock pin. It checks window identity,
live process identity, focus, colour markers and exit before the next trial.
The fixture still exposes the app to shell lists and urgency indicators.
It tests the benefit of retaining a window. Production admission, privacy,
silent launch, adaptive selection, close retention and freezing remain future
work.

The stopwatch starts just before sending the button release. The probe sends
Ctrl+L when the compositor reports focus. A temporary Firefox stylesheet
marks address-bar focus and typing in distinct colours. Only after detecting
focus does the probe send one K. Sending both immediately can deliver the
character to the page. The response requires both the page colour and
Firefox's typing state. This measures a two-step interaction, including
waiting for visual confirmation, with no access to the user's profile.

Each observation follows an IPC frame barrier and samples pixels from a
scene capture. The headless backend and readback add timing uncertainty.
These measurements establish neither a one-refresh physical reveal nor
a sub-50 ms response. A hardware presentation test is still needed.

### Where the 85 ms went

In the ten ordinary pairs, the median per-trial gap from seeing content to
seeing address-bar focus was **34.2 ms**. The subsequent K to visual response
took **50.2 ms**. Report each interval's median independently.

Eight additional trials with Firefox's Wayland client log enabled found
keyboard enter at 0.64 ms and the single xdg configure acknowledged by
0.75 ms. Median configure-to-ack time was 0.015 ms. Firefox dispatched the
L key by 5.4 ms and K about 0.5 ms after the harness sent it. Its typed
response appeared about 49.4 ms after K dispatch, essentially the same as
the 50.4 ms in an already-visible window. Final pixel readback took about
1.2 ms. The wait for the next frame is additional. Attaching a buffer alone
does not identify its content.

| Diagnostic median, ms | Restore | Already visible | Offscreen without minimize |
| --- | ---: | ---: | ---: |
| Ctrl+L then K, through visible response | 102.5 | 88.2 | 102.3 |
| Single K, through the page's input handler | 63.1 | 1.8 | 65.1 |
| Single K, through visible page response | 102.0 | 14.3 | 102.9 |

The direct-input control uses a separate page with an autofocus field. Its
handler timestamps receipt and changes colour only when the field contains
K. The key reached Firefox at 5.6 ms, leaving about 59 ms from client
dispatch to the page's input handler and 38 ms from there to observed pixels.
The already-visible control repeats the action in that same window. It
includes any benefit from earlier use. In the offscreen variant the timer
includes moving the window into place before releasing the pin. Skipping
minimize and the suspended hint gave no clear benefit.

### Does previous use matter?

In six further pairs, the fixture repeated the test in the same Firefox
window after visible use and another three seconds minimized.

| Median, ms | First reveal | Second restore |
| --- | ---: | ---: |
| Address-bar sequence | 101.8 | 68.3 |
| Page input handler | 62.8 | 9.5 |
| Page response visible | 102.7 | 37.4 |

Three separate pairs with eight seconds hidden before the first reveal
still took 102.3 ms for the address-bar sequence. Merely starting earlier
did little in that test. Previous interaction, additional rendered frames
and elapsed time are confounded in the second-restore comparison.

**Next investigation.** Profile Firefox's first activation in a disposable
profile. Compare the parent event queue, dispatch to the content process,
first input handling and subsequent paints with the second restore. The
Wayland trace shows no long focus or configure wait. It cannot identify
which internal Firefox task consumed the time. Keep the first-use and
already-used cases separate when evaluating retention on Close.

## Retention modes

Let users choose a mode per application in Settings. Use the exact desktop
ID for the choice and revalidate the launcher before each prelaunch. Keep
the initial rollout opt-in, with **Never** as the default. Users can later
enable **Automatic** as the default for supported apps and override it
individually.

| Mode | Behaviour |
| --- | --- |
| Automatic | Learn which eligible apps the user opens frequently. Warm the highest-value candidates that fit the current budget. |
| Always ready | Warm selected apps first after login and keep them ready when safely closed. Restore them first when pressure subsides. |
| Never | Use the conventional lifecycle. Skip learning for this feature, prelaunch, retention and freezing. |

An explicit choice overrides the default. Prepare **Always ready** apps
first, evict them last and prefer Warm over Frozen for those apps.
Privacy, silence, readiness, explicit Quit and memory pressure apply in
every mode. Show the actual state and a reason when a choice cannot be
honoured, such as “Waiting for memory” or “App does not support silent
startup”. Switching to Never cancels pending work, forgets that app's
learned score and retires disposable hidden entries. Leave open windows
and ordinary launcher history alone.

## What a click does

| Cache state | What RediWM retains | Plain click in Start or on a dock pin |
| --- | --- | --- |
| Cold | No process held for this app | Launch normally |
| Warm | A responsive client with a usable hidden window | Place, show and focus the existing window |
| Frozen | A previously ready client with execution suspended | Thaw, recheck responsiveness, then reveal |

An open app belongs to the user. It leaves the cache **before** focus or input
is delivered. Minimized windows and windows on other workspaces stay ordinary
open windows, with the usual picker, restore and focus behaviour. Memory
pressure can never evict them.

Use explicit launch intent. Start and dock pins already converge in
[`start_menu/launch.zig`](../../src/start_menu/launch.zig). Start's
[New Window action](../../src/start_menu/menu_windows.zig) also calls
`launchResult`, so an empty argument list alone cannot select a cache hit.
Preserve New Window, private browsing, file and URL opens, desktop actions,
shell commands and existing IPC semantics. Keep their arguments and activation
rules intact. Add trusted desktop icon support through the same decision
point once its separate launch path can preserve those checks.

| Race | Decision |
| --- | --- |
| Click while queued | Cancel the queued job and launch normally. |
| Click during initialisation | Give this launch to the user immediately, even if it already mapped. Continue as an ordinary foreground startup. Coalesce repeated clicks and record a warm miss. |
| Click during freeze | Record the reveal request and reconcile with the manager's actual state. Undo a late freeze before focusing. |
| Click during eviction | Cancel if close has yet to be sent. Otherwise wait for exit or make a surviving window accessible. |
| Child dies before reveal | Invalidate its entry. Retry a pending user launch cold once, with no automatic prelaunch retry loop. |

## First implementation

1. **Schedule after login.** Store the default and per-app retention modes
   in `config/`. A server-owned controller starts work after
   [session startup](../../src/session/startup.zig) has dispatched autostart,
   the desktop has presented and the live app catalogue is ready. Defer for
   user activity, low memory or battery saver. Require an active, unlocked
   session with a usable output. Never run in the greeter. Start one job at
   a time, using events and one-shot deadlines. Skip an already running,
   restoring, autostarted or pending app. Leave ambiguous entries cold.
2. **Launch silently.** Initially accept only the known direct Wayland
   Calculator executable and its expected desktop entry. Reject overridden
   commands, wrappers, terminal launches, D-Bus activation and Xwayland.
   Reuse desktop validation, argv, working directory, child environment,
   `app_scope.place` and session child tracking. Omit focus tokens, launch
   placeholders, progress cursor, launch events and history writes. Count a
   real user launch once, whether it hits the cache or misses.
3. **Prove ownership before the initial configure.** Keep a launch generation,
   owned desktop ID, validated command identity and live child handle. Match
   the Wayland client's credentials to that exact direct child while it is
   alive, then bind the entry to that client and toplevel lifetime. An app ID,
   title, PID number alone or [placeholder heuristic](../../src/placeholder_match.zig)
   cannot authorize hiding a window. Treat an unrelated window normally.
   Keep [session services](../../src/session/services.zig) as the sole reaper.
4. **Let the client draw privately.** Start with the existing disabled
   `frame_tree`. Allow the xdg configure, acknowledgement and buffer commit.
   Skip placeholder matching in [initial placement](../../src/toplevel/placement.zig).
   Split [the map handler](../../src/toplevel/lifecycle.zig) so the window
   can stay mapped with `in_world = false`, outside `world.toplevels`.
   Audit commit, identity, parent, popup and activation paths too. Some
   publish changes independently of map. Keep the entry out of public window
   lookup and clear it on unmap, destroy, disconnect or child exit, including
   early returns for windows outside the world.
5. **Check readiness.** Keep the entry in an internal `Warming` state until
   it passes the checks below. Hidden surfaces may receive no
   [frame callbacks](https://wayland.app/protocols/wayland#wl_surface:request:frame).
   Avoid an artificial render loop. Wait for readiness before sending the
   [xdg suspended hint](../../src/toplevel/chrome_actions.zig).
   [App Kit](../../src/app_kit/window_render.zig) skips drawing while suspended.
   Time out incompatible clients and skip them for the rest of the session.
6. **Reveal once.** Revalidate the entry, client, lock, authorization dialog,
   output and launch intent. Clear suspension, apply current placement rules
   on the requested workspace and output, then use the shared world admission,
   foreign handle, IPC and focus paths once. Skip the grow and fade on a hit.
   Damage the revealed bounds and request a frame. If the scale, size or
   content has become unsuitable, wait for a matching buffer and count the
   delay. Never claim an old screenshot as a successful reveal.

While hidden, exclude the window and its descendants from input, grabs,
urgency, tiling, layout history, running indicators, window counts, Alt+Tab,
previews, overview, foreign handles, capture, IPC window events and output
pixels. A modal, second window, permission prompt or unexpected background
activity disqualifies the app. Stop warming it. If it needs attention, make
the whole group accessible together when the session is unlocked.
Never leave a save prompt trapped behind a hidden owner.

Cancel queued work on lock or session deactivation. Discard pending focus
requests and require a fresh user action after unlock. On timeout, removal
from the list or a changed desktop command, retire only the original
disposable instance through graceful close. Keep tracking it until exit or
handoff to the user. Ignore stale callbacks from a previous generation.

## Proving readiness

Require a live main window, usable content for the target output and a
bounded response from the app's UI thread **after** initialisation. Bind
the exchange to the verified client, launch generation, window and a one-use
request ID. Use the monotonic clock to measure the round trip. A mapped
splash, a buffer commit or a Wayland pong alone cannot qualify the app.

* For Calculator, add an optional App Kit acknowledgement dispatched by the
  normal input event loop after the first content commit. Test with a client
  that paints once and then stops processing input. It must stay Warming.
* For Firefox, require a cooperating browser integration. After Firefox's
  [delayed startup signal](https://github.com/mozilla-firefox/firefox/blob/main/browser/base/content/browser-init.js),
  have the normal browser UI queue handle a challenge, check the address bar
  is usable and confirm that no startup dialog blocks input. Record the
  round-trip latency. Establish the pass threshold against an already
  interactive Firefox on the same hardware. A missing integration, stale
  reply or missed deadline makes Firefox ineligible for Warm.
* Invalidate readiness on a hang, blocking dialog, changed surface or lost
  connection. Recheck stale evidence on demand and always after thaw. Count
  this time in the click latency. Avoid a periodic heartbeat. If a user has
  already clicked, continue that launch in the foreground.

Validate the signal in a disposable browser profile by focusing the address
bar and measuring the first test character actually painted. Include a case
where the browser replies to protocol pings while the UI is blocked. Track
false readiness reports. Never inject input or read address-bar text in a
user's session.

## Silent background operation

Establish silence before launching or accepting a window back into the
cache. Keep it silent until user activation or exit, including during thaw.
A cooperating app can suppress its own side effects. Otherwise require
enforceable per-instance controls before admitting it. If those controls are
unavailable, leave the app cold.

* **Audio.** Prevent playback before the first sample reaches a device.
  [Current per-stream mute](../../src/audio/pipewire.zig) acts on existing
  streams and PID metadata may be absent. Never mute the whole app by name,
  change the user's volume or replay suppressed audio on reveal.
* **Notifications.** Exclude warm-only activity from toasts, sounds, history,
  replacement updates and IPC events. [Normal mute rules](../../src/notifications/manager.zig)
  can still store history. Filter by verified sender before posting or use
  app cooperation, including with an external notification daemon. Never
  suppress unrelated notifications from a visible instance.
* **Focus.** Block activation, urgency, popup grabs and workspace changes
  from hidden clients. A prompt that needs attention ends retention. Provide
  an entry in the window picker without taking focus or raising the prompt
  over the user's work.

Test from process start using a [private audio sink](../../tests/audio_mute_fade.py)
and [private notification bus](../../tests/notifications.py). Request a tone,
a notification and activation before the first map and again after retention.
Assert silence, no notification record and unchanged focus. Confirm that an
unrelated visible client still works and nothing suppressed plays on reveal.

## When Close can keep an app warm

Track startup, close retention and freezing as separate capabilities of
each supported app. Start with only the first. **Quit** releases the app and
suppresses further warming for this login, including in Always ready.

**Private windows always follow real close.** Never intercept their close
to hide or freeze them, keep a snapshot, learn from a private launch or
recreate the window. Require a trustworthy, current per-window indication
from the browser before treating any browser window as non-private. Missing
or ambiguous information means normal close. Exclude the entire shared
process group from caching while any private window remains. Prevent any
automatic refill triggered by a private close. Leave ordinary windows that
share the browser process running.

* Add retention first to a cooperating app that can confirm the last window
  is disposable and reset it to a clean launch state. For Calculator, test
  that a previous calculation never flashes on reopen. Make this an optional
  App Kit capability. An unanswered or declined request follows normal close.
* Route eligible compositor close gestures through that decision. Leave
  [`sendClose`](../../src/toplevel/focus_close.zig) available for real close.
  [xdg-shell close](https://wayland.app/protocols/xdg-shell#xdg_toplevel:event:close)
  lets the client ask to save or decline. Honour client-side close, unmap,
  destroy, Quit, force close and logout. Never relaunch to undo an exit.
* On accepted retention, withdraw the window from the world without faking
  a protocol unmap. Detach input, hand off focus, retire previews and both
  foreign handles, end existing capture, damage old bounds and issue one
  public close event. Invalidate stale window references. Only readmit a
  clean buffer. User work that cannot be safely discarded stays out.
* Exclude private sessions, documents with unsaved state, shells, shared
  processes, active playback or recording, calls, downloads, sync jobs,
  inhibitors and apps that must answer external requests. Treat unknown
  activity as a reason to withhold permission. Hidden apps can still use
  the network, CPU and GPU, play sound and send notifications.

**Firefox is a separate experiment.** Use a disposable profile and a private
session bus. Test profile already running, remote URL delivery from another
app, multiple restored windows, startup prompts, private windows, audio and
downloads. Firefox can [forward commands by profile](https://github.com/mozilla-firefox/firefox/blob/main/toolkit/components/remote/nsRemoteService.cpp)
and [restore signed-in tabs](https://support.mozilla.org/en-US/kb/restore-previous-session).
A link must reach the requested tab exactly once in a visible browser, even
if it arrives before the first icon click. If that cannot be guaranteed,
leave that profile cold. Never substitute a test profile for the user's
browser. Evaluate prelaunch alone before considering any close or freeze policy.

Verify private close in all three modes using two private windows and an
ordinary window. Set a test cookie on a local test site in private browsing,
close both private windows and verify the surfaces are gone and reopening
private browsing cannot see the cookie. Firefox ties [private cookie lifetime
to the last private window](https://support.mozilla.org/en-US/kb/private-browsing-use-firefox-without-history).
The ordinary window must remain usable. Repeat with the only window private
and with the browser integration disconnected.

## Adaptive retention

Reserve capacity for eligible Always ready selections first. Rank Automatic
candidates by recent frequency and measured time saved over a filesystem-cached
launch per MiB of proportional memory. An unused preload loses priority.
Give a new candidate a conservative estimate until measurements are available.

[Launcher pins and recents](../../src/start_menu/history.zig) do not measure
frequency. Count successful, non-private user opens once, including warm hits.
Exclude prelaunch, retries, restores, programmatic opens and ambiguous privacy
status. Persist only bounded, decaying per-app counters keyed with
[`app_key`](../../src/app_key.zig) after the user enables learning. Never
record window titles, URLs, arguments or individual launch times. Provide a
reset for learning that leaves explicit mode choices intact.

| Approximate RAM | Illustrative starting target once enabled |
| --- | --- |
| 8 GB | Off by default |
| 16 GB | One or two frequent apps |
| 32 GB | A few frequent apps, including heavier ones if affordable |
| 64 GB and up | Most eligible frequent apps within budget |

These are starting points. A constrained 64 GB machine may retain zero apps.
Bound both total retained bytes and the number of entries. Before each start,
reserve the estimated startup peak and leave headroom for foreground work.

### Memory accounting

Use **proportional set size (PSS)** for the retained RAM budget, per-app
display and ranking. Sum `Pss` once per distinct verified process belonging
to the entry, including browser content, GPU and utility processes. Shared
pages contribute only their proportional share. For example, two processes
sharing a 20 MiB library exclusively contribute 10 MiB each for those pages.
Count Warm and Frozen equally. Track `SwapPss` and GPU allocations separately.
PSS estimates attribution and cannot predict exactly how much an exit frees.

* Extend [System Monitor's process reader](../../src/system_monitor/proc.zig)
  to read Linux [`smaps_rollup`](https://docs.kernel.org/filesystems/proc.html)
  off the compositor thread. Reuse [the memory fixture](../../tests/memory_retention.py)
  as a cross-check. Sample at readiness, retention, membership changes and
  budget decisions. Validate process lifetime and generation on completion.
  If a member is missing, shared across entries or unreadable, mark the total
  incomplete. Keep a conservative reservation and halt automatic expansion.
  Verify with two fixture processes sharing a mapping and one exiting mid-read.
* Use `memoryTotals`, session limits and scope
  [`memory.current`](https://docs.kernel.org/admin-guide/cgroup-v2.html#memory-interface-files)
  as independent pressure and safety checks. Never add a scope charge to
  PSS or substitute summed RSS. Without usable pressure signals disable
  automatic expansion.

### Pressure response

1. On a [Linux memory pressure event](https://docs.kernel.org/accounting/psi.html#monitoring-for-pressure-thresholds)
   or a scope limit warning, stop new work and cancel queued preloads.
2. If pressure continues, release unused Automatic preloads first, then the
   lowest-ranked Automatic entries and finally disposable Always ready apps.
   On severe pressure drain all safe entries.
   Thaw before requesting graceful exit. Recheck actual freed memory after
   exit. If an app refuses or prompts, preserve it and make it accessible.
   Never force-close to meet a budget.
3. Resume one at a time only after a quiet interval and a higher headroom
   threshold than the one that stopped admission. Use platform event sources
   and one-shot deadlines. No idle sampling loop.

## Optional process freezing

Freezing controls CPU consumption. Eviction releases memory. A client that
honours the [xdg suspended hint](https://wayland.app/protocols/xdg-shell#xdg_toplevel:enum:state)
may already be cheap enough to keep running.

[`app_scope.place`](../../src/session/app_scope.zig) currently requests
placement **after spawn**. Early children can escape, and the caller receives
no ownership confirmation. The [Redinit worker](../../src/session/redinit_scopes.zig)
supports adoption. The [bundled protocol](../../src/platform/redinit_client/ctl_proto.zig)
has no freeze or thaw command. A successful launch cannot establish freezer
eligibility.

* Ask the user manager for an exclusive app scope with membership established
  before the app can fork. Extend the existing scope path to return a stable
  identity, capabilities, accounting and asynchronous state changes. Keep
  prelaunch independent of that extension. Never freeze a shared session,
  PID tree inferred from names, or a scope with visible clients.
* Add Redinit support behind capability detection. For systemd use the
  [manager's freeze and thaw operations](https://www.freedesktop.org/software/systemd/man/latest/org.freedesktop.systemd1.html)
  where available. Direct [cgroup v2 freezing](https://docs.kernel.org/admin-guide/cgroup-v2.html#core-interface-files)
  belongs only in a delegated subtree behind `src/platform/`. Confirm
  completion through manager state or `cgroup.events`. Keep unsupported
  systems on Warm or Cold.
* Freeze only a quiescent, disposable app with a known wake path. Bound
  outstanding Wayland traffic and test ping timeouts, queued events, GPU
  fences and external activation. Recheck generation and scope on replies.
  Require manager-side thaw on compositor loss. Thaw on disable, shutdown
  and before eviction. If recovery fails, report the blocked resume and
  avoid starting another instance against the same profile.

## Delivery

1. **One-shot prelaunch.** Extend [the placeholder client](../../tests/placeholder_client.c)
   with the readiness exchange. Use its known fill colour and
   `CLIENT_COMMITTED` message to check the period before and after the
   acknowledgement. Confirm the marker is absent from captures and the public
   window list is unchanged. Click the pin, verify the same process, one open
   event and the marker on screen. Extend the fixture to change colour on a
   keypress to measure response. Check normal close and a cold next launch.
   Exercise delayed map, double click, an unrelated client with the same app
   ID, crash, timeout, lock, reload and output changes. Cover Calculator,
   Start, dock, greeter, session readiness, activation and capture.
2. **Cooperative close.** Test repeated hide and reveal, refusal, save prompts,
   explicit Quit, active capture, no stale pixels and no growth in handles or
   buffers. Recheck hidden eligibility on config and catalogue changes.
3. **Adaptive policy.** Inject PSS, launch counts, pressure and time into
   policy tests. Verify mode changes, learning across logins, reset, priority,
   eviction order, cooldown, no idle wakeups and immunity of user windows.
   Qualify Firefox separately against the cases above.
4. **Freezer.** Use disposable isolated scopes. Exercise early forks,
   denied operations, manager restarts, click during freeze, thaw timeout,
   compositor crash and logout. Confirm unrelated processes keep running.

## Measuring the benefit

### Firefox startup targets

These are illustrative median targets. Reserve these columns for physical
presentation results. The [headless experiment](#firefox-experiment) measures
IPC observations. Lower times are better, including reveals below
8 ms.

| Firefox startup | Illustrative target | Measured median | Measured p95 |
| --- | ---: | ---: | ---: |
| Cold launch | 1,500 ms | — | — |
| Filesystem-cached launch | 600 ms | — | — |
| Warm reveal | 8–16 ms | — | — |
| Warm interactive | Under 50 ms | — | — |

Start every timer at the dock button release that activates Firefox.
For the first three rows, stop at the first presented frame showing the
browser toolbar and the test page's content marker. Exclude placeholders,
blank surfaces and splash screens.

For **Warm interactive**, focus the address bar with Ctrl+L and type a
test character as soon as Firefox receives keyboard focus. Stop when the
character appears in a presented frame. The 50 ms includes the reveal.
Count lost input and timeouts as failed trials. Repeat the input test on
cold and filesystem-cached launches and report their interactive times too.

### Trial conditions

Use the same build, machine, display, profile contents, local test page and
animation settings. Repeat each condition from a controlled starting point.
Keep browser disk caches identical across trials. Record process identity
and page-cache conditions so a quick restart cannot be mistaken for a reveal.

| Condition | Before the timed click |
| --- | --- |
| Cold startup | No app processes. Start from an isolated boot or VM snapshot before the app's files were read. Verify the cold condition with file residency or I/O evidence. |
| Filesystem-cached startup | Prime the same files with an ordinary launch, then quit fully. Confirm all app processes exited and the files remain cached. |
| Warm reveal | Confirm a hidden, responsive window. Verify that the click reuses the original process and window. |
| Frozen resume, when supported | Confirm the same prepared app was frozen. Include thaw and the readiness recheck in timed latency. |

The [existing startup benchmark](../../tests/startup_perf.py) isolates cache
directories. Its `--cold-cache` flag leaves the OS page cache intact. Avoid
[system-wide cache drops](https://docs.kernel.org/admin-guide/sysctl/vm.html#drop-caches)
on a live desktop. Label uncertain trials separately.

Measure from the same icon click to both the first presented frame containing
usable app content and the first visible response to a test keystroke.
Correlate output commits with [presentation feedback](../../src/output/frame.zig).
Report trial counts, median, p95, next-refresh hit rate, readiness failures
and misses. Show the extra time saved by Warm over filesystem-cached startup
for both metrics. Report prelaunch time, PSS, idle CPU, GPU use and
login-to-usable time alongside those savings. Report each refresh rate
separately. One interval is 16.7 ms at 60 Hz and 8.3 ms at 120 Hz. A click
late in that interval has less time, so record whether the reveal reached
the next refresh independently of the elapsed milliseconds.
