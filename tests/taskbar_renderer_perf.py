#!/usr/bin/env python3
"""Compare full-resolution paired Gaussian on GLES2 and Vulkan from a text VT."""

import argparse
import csv
import math
import os
from pathlib import Path
from tempfile import TemporaryDirectory

from taskbar_backdrop_perf import binary_info, build_client, check, run_session, summary_row, write_json


RENDERERS = ('gles2', 'vulkan')
OUTPUT_FIELDS = ('name', 'buffer_width', 'buffer_height', 'scale', 'transform', 'refresh_hz')
METRICS = (
    'output_commits', 'glass_reblurs', 'gpu_samples_dropped',
    'cpu_frame_p50_ms', 'cpu_frame_p95_ms', 'cpu_frame_p99_ms',
    'gpu_elapsed_p50_ms', 'gpu_elapsed_p95_ms', 'gpu_elapsed_p99_ms',
    'presentation_p50_ms', 'presentation_p95_ms', 'presentation_p99_ms',
    'presentation_cadence_hz', 'presentation_missed_refreshes',
    'storage_peak_bytes', 'storage_allocations', 'storage_releases', 'storage_failed_allocations',
    'input_requested', 'input_sent', 'input_late', 'input_skipped', 'input_ipc_p95_ms',
)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--out', type=Path, required=True, help='new results directory')
    parser.add_argument('--binary', type=Path, required=True, help='regular Debug compositor')
    parser.add_argument('--trace-binary', type=Path, required=True, help='Debug compositor built with -Dframe-trace=true')
    parser.add_argument('--backend', choices=('drm', 'headless'), default='drm', help='use headless for a runner smoke test')
    parser.add_argument('--seconds', type=float, default=12)
    parser.add_argument('--warmup', type=float, default=2)
    parser.add_argument('--repeats', type=int, default=1, help='forward/reverse pairs per build')
    args = parser.parse_args()
    if args.backend == 'drm' and os.environ.get('XDG_SESSION_TYPE') != 'tty':
        parser.error('DRM takes the display. Run from an active text VT (XDG_SESSION_TYPE=tty).')
    if (not math.isfinite(args.seconds) or args.seconds <= 0 or
            not math.isfinite(args.warmup) or args.warmup < 0 or args.repeats < 1):
        parser.error('duration and repeats must be positive, and warm-up must be nonnegative')
    binaries = [(args.binary.resolve(), False), (args.trace_binary.resolve(), True)]
    for binary, _ in binaries:
        if not binary.is_file():
            parser.error(f'missing build: {binary}')
    if args.out.exists():
        parser.error(f'choose a new results directory: {args.out}')

    args.bc4 = args.quick = args.timer_audit = False
    args.out.mkdir(parents=True)
    write_json(args.out / 'metadata.json', dict(backend=args.backend, seconds=args.seconds, warmup=args.warmup,
        repeats=args.repeats, renderers=RENDERERS, mode='full', kernel='paired',
        render_node=os.environ.get('WLR_RENDER_DRM_DEVICE'), builds=[binary_info(*build) for build in binaries]))

    expected_output = None
    with TemporaryDirectory(prefix='rediwm-renderer-perf-') as tmp, \
            (args.out / 'summary.csv').open('w') as summary, (args.out / 'paired.csv').open('w') as paired:
        fixture = Path(tmp)
        build_client(fixture)
        summary_writer = None
        pair_writer = csv.writer(paired)
        pair_writer.writerow(('traced', 'repeat', 'order', 'workload', 'metric', 'gles2', 'vulkan', 'vulkan_minus_gles2'))
        for binary, traced in binaries:
            series = 'trace' if traced else 'timing'
            for repeat in range(1, args.repeats + 1):
                for order, renderers in (('AB', RENDERERS), ('BA', RENDERERS[::-1])):
                    rows = {}
                    for renderer in renderers:
                        args.renderer = renderer
                        label = f'{series}-{repeat}-{order}-{renderer}'
                        print(label, flush=True)
                        run = run_session(args, binary, 'full', 'paired', args.out / label, fixture / 'client', traced)
                        output = {key: run['output'][key] for key in OUTPUT_FIELDS}
                        if expected_output is None:
                            expected_output = output
                        check(output == expected_output, f'output changed across trials: {output} vs {expected_output}')
                        rows[renderer] = {}
                        for measurement in run['measurements']:
                            row = summary_row(run, measurement, repeat, order)
                            rows[renderer][row['workload']] = row
                            if summary_writer is None:
                                summary_writer = csv.DictWriter(summary, fieldnames=row.keys())
                                summary_writer.writeheader()
                            summary_writer.writerow(row)
                        summary.flush()
                    check(rows['gles2'].keys() == rows['vulkan'].keys(), 'renderer workloads differ')
                    for workload, base in rows['gles2'].items():
                        candidate = rows['vulkan'][workload]
                        for metric in METRICS:
                            before, after = base[metric], candidate[metric]
                            if before is not None and after is not None:
                                pair_writer.writerow((traced, repeat, order, workload, metric, before, after, after - before))
                    paired.flush()
    print(f'Results: {args.out / "summary.csv"}')


if __name__ == '__main__':
    main()
