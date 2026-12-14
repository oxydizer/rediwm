#!/usr/bin/env python3
"""Measure backdrop kernels and timing overhead from a dedicated text VT."""

from __future__ import annotations

import argparse
import csv
import hashlib
import json
import math
import os
from pathlib import Path
import re
from statistics import median
import subprocess
import tempfile
import time

from desktop_zoom import build_client
from frame_latency import BURST_PERIODS, percentile, session_env, trace_rows
from ipc_client import IPCClient
from taskbar_backdrop import bar_box
from taskbar_contrast import ROOT, Options, Profile, Run, Session, check, wait_until

MODES = ('reduced', 'half', 'full', 'filtered')
KERNELS = ('original', 'paired')
STORAGE = re.compile(r'scene storage tex=(\d+) bytes=(\d+) (ok=[01]|release)')
HARDWARE_VSYNC = 0x1 | 0x2  # WLR_OUTPUT_PRESENT_VSYNC | WLR_OUTPUT_PRESENT_HW_CLOCK


def write_json(path, data):
    path.write_text(json.dumps(data, indent=2) + '\n')


def log_slice(path, start, end=None):
    with path.open('rb') as log:
        log.seek(start)
        data = log.read() if end is None else log.read(end - start)
    return data.decode(errors='replace')


def storage_window(before, during):
    live = {texture: int(size) for texture, size, _ in STORAGE.findall(before)}
    starting_bytes = peak = sum(live.values())
    allocations = releases = failed = 0
    for texture, size, event in STORAGE.findall(during):
        live[texture] = int(size)
        peak = max(peak, sum(live.values()))
        allocations += event.startswith('ok=')
        releases += event == 'release'
        failed += event == 'ok=0'
    return dict(start_bytes=starting_bytes, end_bytes=sum(live.values()), peak_bytes=peak,
                allocations=allocations, failed_allocations=failed, releases=releases)


def presentation_window(text, physical, moving, refresh_hz, bursts):
    _, presented = trace_rows(text, 0)
    hardware = [row for row in presented if row['flags'] & HARDWARE_VSYNC == HARDWARE_VSYNC]
    rows = hardware if physical else presented
    reported_periods = [row['refresh'] for row in rows if row['refresh'] > 0]
    reported_refresh_hz = 1e9 / median(reported_periods) if reported_periods else None
    if physical and moving:
        check(reported_refresh_hz is not None, 'hardware feedback supplied no refresh period during motion')
        check(math.isclose(reported_refresh_hz, refresh_hz, rel_tol=.01),
              f'output metadata {refresh_hz:g} Hz differs from hardware feedback {reported_refresh_hz:g} Hz')
    intervals = []
    missed = 0
    missed_in_bursts = 0
    for previous, current in zip(rows, rows[1:]):
        gap = current['when'] - previous['when']
        refresh = current['refresh'] or previous['refresh'] or 1e9 / refresh_hz
        if gap <= 0:
            continue
        lost = max(0, round(gap / refresh) - 1)
        if gap < refresh * BURST_PERIODS:
            missed_in_bursts += lost
        if not bursts or gap < refresh * BURST_PERIODS:
            intervals.append(gap / 1e6)
            missed += lost
    if physical and moving:
        check(intervals, 'no hardware-clock vsync intervals during motion')
    return dict(hardware_vsync=len(hardware), presented=len(presented), interval_samples=len(intervals),
                cadence_hz=1000 / (sum(intervals) / len(intervals)) if intervals else None,
                reported_refresh_hz=reported_refresh_hz, missed_refreshes=missed if moving else None,
                missed_refreshes_in_bursts=missed_in_bursts if moving else None,
                **{f'p{p}_ms': percentile(intervals, p) if intervals else None for p in (50, 95, 99)})


def sleep_until(deadline_ns):
    time.sleep(max(0, (deadline_ns - time.monotonic_ns()) / 1e9))


def move_window(ipc, window, left, right, y, seconds, rate=60):
    """Follow the same four-second round trip at every requested rate."""
    started = time.monotonic_ns()
    finish = started + round(seconds * 1e9)
    period_ns = 1e9 / rate
    steps = round(seconds * rate)
    events = []
    skipped = late = late_dispatch = ipc_over_budget = 0
    for step in range(steps):
        deadline = started + round(step * period_ns)
        next_deadline = min(finish, started + round((step + 1) * period_ns))
        sleep_until(deadline)
        dispatched = time.monotonic_ns()
        if dispatched >= next_deadline:
            skipped += 1
            continue
        phase = (step / rate) % 4
        x = left + round((right - left) * min(phase, 4 - phase) / 2)
        ipc.action('move_window_to', {'id': window, 'x': x, 'y': y})
        acknowledged = time.monotonic_ns()
        events.append((deadline, dispatched, acknowledged))
        late += acknowledged >= next_deadline
        late_dispatch += dispatched - deadline >= period_ns / 2
        ipc_over_budget += acknowledged - dispatched >= period_ns
    sleep_until(finish)
    round_trips = [(acknowledged - dispatched) / 1e6 for _, dispatched, acknowledged in events]
    return dict(rate_hz=rate, requested=steps, sent=len(events), skipped=skipped, late=late,
                late_dispatch=late_dispatch, ipc_over_budget=ipc_over_budget,
                input_limited=bool(skipped or late),
                ipc_p95_ms=percentile(round_trips, 95) if events else None,
                events_ns=events)


def animate_menu(ipc, seconds):
    """Trigger reveal and close bursts and let the compositor schedule their frames."""
    started = time.monotonic_ns()
    for step in range(math.ceil(seconds)):
        sleep_until(started + step * 1_000_000_000)
        if step % 2:
            ipc.close_panel('start_menu')
        else:
            ipc.open_start_menu()
    sleep_until(started + round(seconds * 1e9))


def measure(ipc, path, name, workload, traced, physical, refresh_hz, timer_enabled=True, audit=False):
    if timer_enabled:
        ipc.get_perf()  # Collect ready queries from warm-up before taking the counter baseline.
        ipc.reset_perf()
    # Both IPC stats commands arm GPU timing. The off trial uses windowed
    # trace timestamps for CPU timing and retains lifetime counters as raw data.
    start = path.stat().st_size
    now = time.monotonic()
    inputs = workload()
    elapsed = time.monotonic() - now
    perf = ipc.get_perf()
    end = path.stat().st_size
    moving = name != 'idle'
    bursts = name == 'menu_animation'
    check(perf['output_failed_commits'] == 0, f'{name}: an output commit failed')
    check(not moving or bursts or perf['glass_reblurs'] > 0, f'{name}: no backdrop reblurs')
    if bursts:
        check(perf['anim_frames_scheduled'] > 0, f'{name}: no autonomous animation frames')
    work = perf['frame_work']
    if timer_enabled and ((physical and moving and not traced) or audit):
        check(work['gpu_timing_available'] and work['gpu_elapsed']['samples'] > 0,
              f'{name}: no GPU timer samples')
    if not timer_enabled:
        check(work['gpu_elapsed']['samples'] == 0 and work['gpu_samples_dropped'] == 0,
              f'{name}: GPU timer ran in the uninstrumented session')
    result = dict(workload=name, seconds=elapsed, inputs=inputs, perf=perf, log_offsets=[start, end])
    if traced:
        text = log_slice(path, start, end)
        result['presentation'] = presentation_window(text, physical, moving, refresh_hz, bursts)
        result['storage'] = storage_window(log_slice(path, 0, start), text)
        if audit:
            frames, _ = trace_rows(text, 0)
            durations = [(frame['end'] - frame['start']) / 1e6 for frame in frames
                         if frame.get('end', 0) > frame['start']]
            check(durations, 'timer audit requires a trace build with frame end timestamps')
            result['trace_cpu'] = dict(samples=len(durations),
                                       **{f'p{p}_ms': percentile(durations, p) for p in (50, 95, 99)})
    return result


def run_session(args, binary, mode, kernel, destination, client, traced, timer_enabled=True, contrast_method='median'):
    destination.mkdir()
    path = destination / 'compositor.log'
    # Start on the same private configuration and client fixtures as the D5 harness.
    session = Session(Run(binary, client, destination, False), Profile('scale1'), Options(animations=not args.bc4))
    physical = args.backend == 'drm'
    try:
        config = session.config_text()
        (session.dir / 'config.toml').write_text(config)
        (destination / 'config.toml').write_text(config)
        env = session_env(args, session.dir)
        for key in tuple(env):
            if key.startswith('REDIWM_D3_') or key in (
                    'REDIWM_BACKDROP_CAPTURE', 'REDIWM_BACKDROP_GAUSSIAN', 'REDIWM_NO_GLASS'):
                del env[key]
        env.update(WLR_RENDERER=args.renderer, REDIWM_SCALE='1', REDIWM_DESKTOP_BUILTINS='0')
        if physical:
            env.pop('WLR_RENDERER_ALLOW_SOFTWARE', None)
        env['REDIWM_BACKDROP_CAPTURE'] = mode
        env['REDIWM_BACKDROP_GAUSSIAN'] = kernel
        if contrast_method == 'mean':
            check(args.renderer == 'gles2', 'arithmetic-mean baseline is GLES2-only')
            env['REDIWM_D3_CONTRAST_MEAN'] = '1'
        else:
            check(contrast_method == 'median', f'unknown contrast method: {contrast_method}')
        session.log = path.open('w')
        session.process = subprocess.Popen([str(binary)], env=env, stdout=session.log, stderr=session.log)

        def ready_socket():
            check(session.process.poll() is None, f'compositor exited; see {path}')
            return next(session.dir.glob('rediwm-*.sock'), None)

        session.ipc = ipc = IPCClient(wait_until(ready_socket, 'compositor IPC', timeout=30)).connect()
        session.assert_config_loaded()
        ipc.wait_for('wallpaper_presented', timeout_ms=15000)
        session.display = wait_until(lambda: next((p.name for p in session.dir.glob('wayland-*')
                                                   if p.is_socket()), None), 'Wayland socket')
        runtime = ipc.get_runtime()
        check(runtime['renderer'] == args.renderer, f'expected {args.renderer}, got {runtime}')
        if physical:
            check(runtime['backend'] in ('drm', 'multi') and not runtime['nested'], f'expected DRM, got {runtime}')
        outputs = session.outputs()
        check(len(outputs) == 1 and outputs[0]['scale'] == 1, 'use one enabled output at scale 1')
        output = outputs[0]
        refresh_hz = output['refresh_hz']
        check(math.isfinite(refresh_hz) and refresh_hz > 0, f'invalid output refresh metadata: {refresh_hz}')
        if physical:
            check(not output['adaptive_sync_active'] and not output['tearing_active'] and not output['hdr_active'],
                  'use fixed-refresh, tear-free SDR output')
        session.background(0xb0)
        bar = bar_box(session, output)
        width, height = output['logical_width'], output['logical_height']
        left, right = output['x'] + width // 16, output['x'] + width // 2
        window_width, window_height = width * 7 // 16, height // 3
        y = bar['y'] - window_height // 3
        window_boxes = []
        for name, gray, x, top in (('back', 0xd8, left + width // 8, y - 64),
                                    ('middle', 0x78, left + width // 4, y - 32),
                                    ('front', 0x28, left, y)):
            window = session.window(name, gray, decoration='server')
            session.place(window, x, top, window_width, window_height)
            if getattr(args, 'renderer_screen', False):
                window_boxes.append(ipc.get_window_debug(window)['client_box'])
        ipc.focus_window(window)
        session.cursor_to_top(output)
        time.sleep(0.5)

        def move(seconds, rate=60):
            return move_window(ipc, window, left, right, y, seconds, rate)

        measures = []

        def record(name, workload):
            measures.append(measure(ipc, path, name, workload, traced, physical, refresh_hz,
                                    timer_enabled, args.timer_audit))

        log = log_slice(path, 0)
        check(f'backdrop capture: {mode}\n' in log and 'filtered fell back' not in log,
              f'{mode}: compositor did not use the requested mode; see {path}')
        if not args.bc4:
            check(f'backdrop gaussian: {kernel}\n' in log, f'{kernel}: requested kernel unavailable; see {path}')
        check(not traced or STORAGE.search(log), 'the trace binary emitted no scene storage events')
        if timer_enabled:
            ipc.get_perf()  # Enable the GPU timer before warm-up.
        warmup_rate = refresh_hz if args.quick else 60
        move(args.warmup, warmup_rate)
        session.settle()
        if contrast_method == 'mean':
            check('D3 contrast: arithmetic-mean baseline active (median decision off)' in log_slice(path, 0),
                  f'mean control did not activate; see {path}')
        if not args.quick:
            record('idle', lambda: time.sleep(args.seconds))
            record('overlap', lambda: move(args.seconds))
        if not args.bc4:
            if not args.quick:
                move(args.warmup, refresh_hz)
            record('overlap_refresh', lambda: move(args.seconds, refresh_hz))

        if not args.timer_audit:
            record_popup(args, ipc, session, move, record, warmup_rate, refresh_hz)
        result = dict(mode=mode, kernel=kernel, contrast_method=contrast_method, traced=traced,
                      output=output, runtime=runtime, measurements=measures)
        if window_boxes:
            result['scene_geometry'] = dict(taskbar=bar, windows=window_boxes, motion=[left, right, y])
        if args.timer_audit:
            result['timer_enabled'] = timer_enabled
        write_json(destination / 'results.json', result)
        return result
    finally:
        session.close()
        session.discard()


def record_popup(args, ipc, session, move, record, warmup_rate, refresh_hz):
    ipc.open_start_menu()
    wait_until(lambda: ipc.get_shell_state().get('start_menu'), 'open Start menu')
    move(args.warmup, warmup_rate)
    session.settle()
    check(ipc.get_shell_state().get('start_menu'), 'Start menu closed during warm-up')
    if not args.quick:
        record('popup', lambda: move(args.seconds))
        check(ipc.get_shell_state().get('start_menu'), 'Start menu closed during measurement')
    if not args.bc4:
        if not args.quick:
            move(args.warmup, refresh_hz)
        record('popup_refresh', lambda: move(args.seconds, refresh_hz))
        check(ipc.get_shell_state().get('start_menu'), 'Start menu closed during refresh-paced measurement')
        ipc.close_panel('start_menu')
        time.sleep(1)
        renderer_screen = getattr(args, 'renderer_screen', False)
        if renderer_screen and args.warmup:
            animate_menu(ipc, args.warmup)
            ipc.close_panel('start_menu')
            session.settle()
        if renderer_screen or not (args.quick and args.renderer == 'vulkan'):
            record('menu_animation', lambda: animate_menu(ipc, args.seconds))


def summary_row(run, measurement, repeat, order):
    perf = measurement['perf']
    row = dict(renderer=run['runtime']['renderer'], repeat=repeat, order=order, mode=run['mode'],
               kernel=run['kernel'], traced=run['traced'],
               workload=measurement['workload'], seconds=round(measurement['seconds'], 3))
    for name in ('rate_hz', 'requested', 'sent', 'skipped', 'late', 'late_dispatch', 'ipc_over_budget',
                 'input_limited', 'ipc_p95_ms'):
        row[f'input_{name}'] = (measurement['inputs'] or {}).get(name)
    for name in ('output_commits', 'output_skipped_commits', 'missed_frames', 'glass_reblurs', 'anim_frames_scheduled'):
        row[name] = perf.get(name)
    work = perf['frame_work']
    if 'timer_enabled' in run:
        row['timer_enabled'] = run['timer_enabled']
    row['gpu_samples_dropped'] = work['gpu_samples_dropped']
    for name in ('cpu_frame', 'gpu_elapsed'):
        stats = work[name]
        for item in ('samples', 'p50_ms', 'p95_ms', 'p99_ms'):
            row[f'{name}_{item}'] = stats[item] if stats['samples'] else None
    for group, fields in (('presentation', ('hardware_vsync', 'interval_samples', 'reported_refresh_hz',
                                           'cadence_hz', 'missed_refreshes',
                                           'p50_ms', 'p95_ms', 'p99_ms',
                                           'missed_refreshes_in_bursts')),
                          ('storage', ('start_bytes', 'end_bytes', 'peak_bytes', 'allocations', 'releases',
                                       'failed_allocations'))):
        for field in fields:
            row[f'{group}_{field}'] = measurement.get(group, {}).get(field)
    if 'timer_enabled' in run:
        if not run['timer_enabled']:
            for key in ('output_commits', 'output_skipped_commits', 'missed_frames', 'glass_reblurs',
                        'anim_frames_scheduled', 'cpu_frame_samples', 'cpu_frame_p50_ms', 'cpu_frame_p95_ms',
                        'cpu_frame_p99_ms'):
                row[key] = None  # Lifetime counters cannot be paired with a reset window.
        for field in ('samples', 'p50_ms', 'p95_ms', 'p99_ms'):
            row[f'trace_cpu_{field}'] = measurement.get('trace_cpu', {}).get(field)
    return row


def compare_pairs(path, rows, bc4, timer_audit=False):
    def pairing(row):
        return row['traced'], row['repeat'], row['order'], row['workload'], None if bc4 else row['mode']

    def is_baseline(row):
        if timer_audit:
            return not row['timer_enabled']
        return row['mode'] == 'reduced' if bc4 else row['kernel'] == 'original'

    bases = {pairing(row): row for row in rows if is_baseline(row)}
    deltas = {}
    metrics = ('output_commits', 'missed_frames', 'glass_reblurs', 'cpu_frame_p50_ms', 'cpu_frame_p95_ms',
               'cpu_frame_p99_ms', 'gpu_elapsed_p50_ms', 'gpu_elapsed_p95_ms', 'gpu_elapsed_p99_ms',
               'presentation_p50_ms', 'presentation_p95_ms', 'presentation_p99_ms',
               'presentation_cadence_hz', 'presentation_missed_refreshes', 'storage_peak_bytes',
               'storage_allocations', 'storage_releases', 'gpu_samples_dropped', 'input_sent', 'input_late', 'input_skipped')
    if timer_audit:
        metrics += ('trace_cpu_p50_ms', 'trace_cpu_p95_ms', 'trace_cpu_p99_ms')
    for row in rows:
        if is_baseline(row):
            continue
        traced, workload = row['traced'], row['workload']
        base = bases[pairing(row)]
        for metric in metrics:
            if row[metric] is not None and base[metric] is not None:
                key = (traced, workload, row['mode'], metric)
                deltas.setdefault(key, []).append(row[metric] - base[metric])
    with path.open('w') as out:
        writer = csv.writer(out)
        delta = ('median_timer_on_minus_off' if timer_audit else
                 'median_mode_minus_reduced' if bc4 else 'median_paired_minus_original')
        writer.writerow(('traced', 'workload', 'mode', 'metric', 'pairs', delta))
        for key, values in deltas.items():
            writer.writerow((*key, len(values), median(values)))


def binary_info(binary, traced):
    with binary.open('rb') as stream:
        return dict(binary=str(binary), traced=traced, sha256=hashlib.file_digest(stream, 'sha256').hexdigest())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--out', type=Path, required=True, help='new results directory')
    parser.add_argument('--binary', type=Path, default=ROOT / 'zig-out/bin/rediwm')
    parser.add_argument('--trace-binary', type=Path)
    parser.add_argument('--build', action='store_true', help='build both Debug binaries before running')
    profile = parser.add_mutually_exclusive_group()
    profile.add_argument('--bc4', action='store_true', help='repeat the BC4 capture-mode matrix with the 60 Hz workload')
    profile.add_argument('--quick', action='store_true', help='screen paired Gaussian on the requested renderer')
    profile.add_argument('--timer-audit', action='store_true',
                         help='compare timer off/on with full paired Gaussian and refresh-paced overlap')
    parser.add_argument('--renderer', choices=('gles2', 'vulkan'), default='gles2')
    parser.add_argument('--modes', nargs='+', choices=MODES,
                        help='capture modes for the Gaussian pairs (GLES2 default: full filtered; Vulkan default: full)')
    parser.add_argument('--backend', choices=('drm', 'headless'), default='drm', help='headless is for runner smoke tests')
    parser.add_argument('--seconds', type=float, help='workload duration (default: 20; quick: GLES2 12, Vulkan 36)')
    parser.add_argument('--warmup', type=float, help='motion warm-up in seconds (default: 4, quick: 2)')
    parser.add_argument('--repeats', type=int, help='forward/reverse pairs per build (default: 2, quick: 1)')
    args = parser.parse_args()
    vulkan = args.renderer == 'vulkan'
    quick = args.quick
    args.quick = quick or args.timer_audit
    if args.seconds is None:
        args.seconds = (36 if vulkan else 12) if args.quick else 20
    if args.warmup is None:
        args.warmup = 2 if args.quick else 4
    if args.repeats is None:
        args.repeats = 1 if quick else 2
    if args.backend == 'drm' and os.environ.get('XDG_SESSION_TYPE') != 'tty':
        parser.error('DRM takes the display; run from an active text VT (XDG_SESSION_TYPE=tty)')
    if (not math.isfinite(args.seconds) or args.seconds <= 0 or
            not math.isfinite(args.warmup) or args.warmup < 0 or args.repeats < 1):
        parser.error('duration and repeats must be positive, and warm-up must be nonnegative')
    if args.bc4 and args.modes:
        parser.error('--bc4 uses all four capture modes')
    if args.quick and args.modes:
        parser.error('--quick and --timer-audit select their own capture modes')
    if vulkan and (args.bc4 or 'filtered' in (args.modes or ())):
        parser.error('BC4 and filtered capture require GLES2')
    default_modes = ('full',) if vulkan else ('full', 'filtered')
    modes = ('full',) if args.timer_audit else MODES if args.bc4 else tuple(dict.fromkeys(args.modes or default_modes))
    kernels = ('paired',) if args.timer_audit else ('original',) if args.bc4 else KERNELS
    timers = (False, True) if args.timer_audit else (True,)
    trials = [(mode, kernel, timer) for mode in modes for kernel in kernels for timer in timers]
    trace_prefix = ROOT / 'zig-out' / ('bc5-vulkan-trace' if vulkan else 'bc4-trace' if args.bc4 else 'bc6-trace')
    trace_binary = args.trace_binary or trace_prefix / 'bin/rediwm'
    binaries = [(args.binary.resolve(), False), (trace_binary.resolve(), True)]
    if args.out.exists():
        parser.error(f'choose a new results directory: {args.out}')
    if args.build:
        if args.binary.resolve() != ROOT / 'zig-out/bin/rediwm' or args.trace_binary:
            parser.error('--build requires the default binary paths')
        subprocess.run(['zig', 'build'], cwd=ROOT, check=True)
        subprocess.run(['zig', 'build', '-Dframe-trace=true', '-p', str(trace_prefix)], cwd=ROOT, check=True)
    for binary, _ in binaries:
        if not binary.is_file():
            parser.error(f'missing build: {binary}')
    args.out.mkdir(parents=True)
    metadata = dict(backend=args.backend, renderer=args.renderer, quick=quick,
        seconds=args.seconds, warmup=args.warmup,
        repeats=args.repeats, modes=modes, kernels=kernels, render_node=os.environ.get('WLR_RENDER_DRM_DEVICE'),
        builds=[binary_info(binary, traced) for binary, traced in binaries])
    if args.timer_audit:
        metadata['timer_enabled'] = timers
    write_json(args.out / 'metadata.json', metadata)

    rows = []
    with tempfile.TemporaryDirectory(prefix='rediwm-backdrop-client-') as tmp, (args.out / 'summary.csv').open('w') as summary:
        build_client(Path(tmp))
        writer = None
        expected_output = None
        for binary, traced in binaries:
            series = 'trace' if traced else 'timing'
            for repeat in range(1, args.repeats + 1):
                for order, ordered in (('AB', trials), ('BA', trials[::-1])):
                    for mode, kernel, timer_enabled in ordered:
                        label = f'{series}-{repeat}-{order}-{mode}'
                        if not args.bc4:
                            label += f'-{kernel}'
                        if args.timer_audit:
                            label += '-timer-on' if timer_enabled else '-timer-off'
                        print(label, flush=True)
                        run = run_session(args, binary, mode, kernel, args.out / label, Path(tmp) / 'client', traced,
                                          timer_enabled)
                        output = {key: value for key, value in run['output'].items()
                                  if key in ('name', 'buffer_width', 'buffer_height', 'scale', 'transform', 'refresh_hz')}
                        if expected_output is None:
                            expected_output = output
                        check(output == expected_output, f'output changed across trials: {output} vs {expected_output}')
                        for measurement in run['measurements']:
                            row = summary_row(run, measurement, repeat, order)
                            rows.append(row)
                            if writer is None:
                                writer = csv.DictWriter(summary, fieldnames=row.keys())
                                writer.writeheader()
                            writer.writerow(row)
                        summary.flush()
    compare_pairs(args.out / 'paired.csv', rows, args.bc4, args.timer_audit)
    print(f'Results: {args.out / "summary.csv"}')


if __name__ == '__main__':
    main()
