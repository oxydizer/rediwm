#!/usr/bin/env python3
"""Measure backdrop modes on a physical display from a dedicated text VT."""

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


def presentation_window(text, physical, moving):
    _, presented = trace_rows(text, 0)
    hardware = [row for row in presented if row['flags'] & HARDWARE_VSYNC == HARDWARE_VSYNC]
    rows = hardware if physical else presented
    intervals = []
    missed = 0
    for previous, current in zip(rows, rows[1:]):
        gap = current['when'] - previous['when']
        refresh = current['refresh'] or previous['refresh']
        if refresh and 0 < gap < refresh * BURST_PERIODS:
            intervals.append(gap / 1e6)
            missed += max(0, round(gap / refresh) - 1)
    if physical and moving:
        check(intervals, 'no hardware-clock vsync intervals during motion')
    return dict(hardware_vsync=len(hardware), presented=len(presented), interval_samples=len(intervals),
                missed_refreshes_in_bursts=missed,
                **{f'p{p}_ms': percentile(intervals, p) if intervals else None for p in (50, 95, 99)})


def move_window(ipc, window, left, right, y, seconds):
    """A deterministic four-second round trip, paced at 60 IPC updates per second."""
    started = time.monotonic()
    skipped = 0
    steps = round(seconds * 60)
    for step in range(steps):
        delay = started + step / 60 - time.monotonic()
        if delay < -1 / 60:
            skipped += 1
            continue
        time.sleep(max(0, delay))
        phase = step % 240
        x = left + round((right - left) * min(phase, 240 - phase) / 120)
        ipc.action('move_window_to', {'id': window, 'x': x, 'y': y})
    time.sleep(max(0, started + seconds - time.monotonic()))
    return dict(sent=steps - skipped, skipped=skipped)


def measure(ipc, path, name, workload, traced, physical):
    ipc.get_perf()  # Collect ready queries from warm-up before taking the counter baseline.
    ipc.reset_perf()
    start = path.stat().st_size
    now = time.monotonic()
    inputs = workload()
    elapsed = time.monotonic() - now
    perf = ipc.get_perf()
    end = path.stat().st_size
    moving = name != 'idle'
    check(perf['output_failed_commits'] == 0, f'{name}: an output commit failed')
    check(not moving or perf['glass_reblurs'] > 0, f'{name}: no backdrop reblurs')
    work = perf['frame_work']
    if physical and moving and not traced:
        check(work['gpu_timing_available'] and work['gpu_elapsed']['samples'] > 0,
              f'{name}: no GPU timer samples')
    result = dict(workload=name, seconds=elapsed, inputs=inputs, perf=perf, log_offsets=[start, end])
    if traced:
        text = log_slice(path, start, end)
        result['presentation'] = presentation_window(text, physical, moving)
        result['storage'] = storage_window(log_slice(path, 0, start), text)
    return result


def run_session(args, binary, mode, destination, client, traced):
    destination.mkdir()
    path = destination / 'compositor.log'
    # Start on the same private configuration and client fixtures as the D5 harness.
    session = Session(Run(binary, client, destination, False), Profile('scale1'), Options())
    physical = args.backend == 'drm'
    try:
        config = session.config_text()
        (session.dir / 'config.toml').write_text(config)
        (destination / 'config.toml').write_text(config)
        env = session_env(args, session.dir)
        for key in tuple(env):
            if key.startswith('REDIWM_D3_') or key in ('REDIWM_BACKDROP_CAPTURE', 'REDIWM_NO_GLASS'):
                del env[key]
        env.update(WLR_RENDERER='gles2', REDIWM_SCALE='1', REDIWM_DESKTOP_BUILTINS='0')
        if physical:
            env.pop('WLR_RENDERER_ALLOW_SOFTWARE', None)
        if mode != 'reduced':
            env['REDIWM_BACKDROP_CAPTURE'] = mode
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
        check(runtime['renderer'] == 'gles2', f'expected GLES2, got {runtime}')
        if physical:
            check(runtime['backend'] in ('drm', 'multi') and not runtime['nested'], f'expected DRM, got {runtime}')
        outputs = session.outputs()
        check(len(outputs) == 1 and outputs[0]['scale'] == 1, 'use one enabled output at scale 1')
        output = outputs[0]
        session.background(0xb0)
        bar = bar_box(session, output)
        width, height = output['logical_width'], output['logical_height']
        left, right = output['x'] + width // 16, output['x'] + width // 2
        window_width, window_height = width * 7 // 16, height // 3
        y = bar['y'] - window_height // 3
        for name, gray, x, top in (('back', 0xd8, left + width // 8, y - 64),
                                    ('middle', 0x78, left + width // 4, y - 32),
                                    ('front', 0x28, left, y)):
            window = session.window(name, gray, decoration='server')
            session.place(window, x, top, window_width, window_height)
        ipc.focus_window(window)
        session.cursor_to_top(output)
        time.sleep(0.5)

        def move(seconds):
            return move_window(ipc, window, left, right, y, seconds)

        log = log_slice(path, 0)
        check(f'backdrop capture: {mode}\n' in log and 'filtered fell back' not in log,
              f'{mode}: compositor did not use the requested mode; see {path}')
        check(not traced or STORAGE.search(log), 'the trace binary emitted no scene storage events')
        ipc.get_perf()  # Enable the D5 GPU timer before warm-up.
        move(args.warmup)
        session.settle()
        measurements = [measure(ipc, path, 'idle', lambda: time.sleep(args.seconds), traced, physical)]
        measurements.append(measure(ipc, path, 'overlap', lambda: move(args.seconds), traced, physical))

        ipc.open_start_menu()
        wait_until(lambda: ipc.get_shell_state().get('start_menu'), 'open Start menu')
        move(args.warmup)
        session.settle()
        check(ipc.get_shell_state().get('start_menu'), 'Start menu closed during warm-up')
        measurements.append(measure(ipc, path, 'popup', lambda: move(args.seconds), traced, physical))
        check(ipc.get_shell_state().get('start_menu'), 'Start menu closed during measurement')
        result = dict(mode=mode, traced=traced, output=output, runtime=runtime, measurements=measurements)
        write_json(destination / 'results.json', result)
        return result
    finally:
        session.close()
        session.discard()


def summary_row(run, measurement, repeat, order):
    perf = measurement['perf']
    row = dict(repeat=repeat, order=order, mode=run['mode'], traced=run['traced'],
               workload=measurement['workload'], seconds=round(measurement['seconds'], 3),
               late_inputs=(measurement['inputs'] or {}).get('skipped', 0))
    for name in ('output_commits', 'output_skipped_commits', 'missed_frames', 'glass_reblurs'):
        row[name] = perf.get(name)
    work = perf['frame_work']
    row['gpu_samples_dropped'] = work['gpu_samples_dropped']
    for name in ('cpu_frame', 'gpu_elapsed'):
        stats = work[name]
        for item in ('samples', 'p50_ms', 'p95_ms', 'p99_ms'):
            row[f'{name}_{item}'] = stats[item] if stats['samples'] else None
    for group, fields in (('presentation', ('hardware_vsync', 'interval_samples', 'p50_ms', 'p95_ms', 'p99_ms',
                                           'missed_refreshes_in_bursts')),
                          ('storage', ('start_bytes', 'end_bytes', 'peak_bytes', 'allocations', 'releases',
                                       'failed_allocations'))):
        for field in fields:
            row[f'{group}_{field}'] = measurement.get(group, {}).get(field)
    return row


def compare_pairs(path, rows):
    bases = {(r['traced'], r['repeat'], r['order'], r['workload']): r for r in rows if r['mode'] == 'reduced'}
    deltas = {}
    metrics = ('output_commits', 'missed_frames', 'glass_reblurs', 'cpu_frame_p50_ms', 'cpu_frame_p95_ms',
               'cpu_frame_p99_ms', 'gpu_elapsed_p50_ms', 'gpu_elapsed_p95_ms', 'gpu_elapsed_p99_ms',
               'presentation_p50_ms', 'presentation_p95_ms', 'presentation_p99_ms',
               'presentation_missed_refreshes_in_bursts', 'storage_peak_bytes', 'storage_allocations')
    for row in rows:
        if row['mode'] == 'reduced':
            continue
        traced, workload = row['traced'], row['workload']
        base = bases[traced, row['repeat'], row['order'], workload]
        for metric in metrics:
            if row[metric] is not None and base[metric] is not None:
                key = (traced, workload, row['mode'], metric)
                deltas.setdefault(key, []).append(row[metric] - base[metric])
    with path.open('w') as out:
        writer = csv.writer(out)
        writer.writerow(('traced', 'workload', 'mode', 'metric', 'pairs', 'median_mode_minus_reduced'))
        for key, values in deltas.items():
            writer.writerow((*key, len(values), median(values)))


def binary_info(binary, traced):
    with binary.open('rb') as stream:
        return dict(binary=str(binary), traced=traced, sha256=hashlib.file_digest(stream, 'sha256').hexdigest())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--out', type=Path, required=True, help='new results directory')
    parser.add_argument('--binary', type=Path, default=ROOT / 'zig-out/bin/rediwm')
    parser.add_argument('--trace-binary', type=Path, default=ROOT / 'zig-out/bc4-trace/bin/rediwm')
    parser.add_argument('--backend', choices=('drm', 'headless'), default='drm', help='headless is for runner smoke tests')
    parser.add_argument('--seconds', type=float, default=20)
    parser.add_argument('--warmup', type=float, default=4, help='motion warm-up per scene, in seconds')
    parser.add_argument('--repeats', type=int, default=2, help='number of forward/reverse pairs per build')
    args = parser.parse_args()
    if args.backend == 'drm' and os.environ.get('XDG_SESSION_TYPE') != 'tty':
        parser.error('DRM takes the display; run from an active text VT (XDG_SESSION_TYPE=tty)')
    if (not math.isfinite(args.seconds) or args.seconds <= 0 or
            not math.isfinite(args.warmup) or args.warmup < 0 or args.repeats < 1):
        parser.error('duration and repeats must be positive, and warm-up must be nonnegative')
    binaries = [(args.binary.resolve(), False), (args.trace_binary.resolve(), True)]
    for binary, _ in binaries:
        if not binary.is_file():
            parser.error(f'missing build: {binary}')
    if args.out.exists():
        parser.error(f'choose a new results directory: {args.out}')
    args.out.mkdir(parents=True)
    write_json(args.out / 'metadata.json', dict(backend=args.backend, seconds=args.seconds, warmup=args.warmup,
        repeats=args.repeats, render_node=os.environ.get('WLR_RENDER_DRM_DEVICE'),
        builds=[binary_info(binary, traced) for binary, traced in binaries]))

    rows = []
    with tempfile.TemporaryDirectory(prefix='rediwm-backdrop-client-') as tmp, (args.out / 'summary.csv').open('w') as summary:
        build_client(Path(tmp))
        writer = None
        expected_output = None
        for binary, traced in binaries:
            series = 'trace' if traced else 'timing'
            for repeat in range(1, args.repeats + 1):
                for order, modes in (('AB', MODES), ('BA', MODES[::-1])):
                    for mode in modes:
                        label = f'{series}-{repeat}-{order}-{mode}'
                        print(label, flush=True)
                        run = run_session(args, binary, mode, args.out / label, Path(tmp) / 'client', traced)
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
    compare_pairs(args.out / 'paired.csv', rows)
    print(f'Results: {args.out / "summary.csv"}')


if __name__ == '__main__':
    main()
