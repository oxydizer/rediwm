#!/usr/bin/env python3
"""D3.6d: paired native five-point mean/median comparison on GLES2.

Uses one Debug binary, identical full-resolution paired Gaussian capture, and
an AB/BA order for each repeat. Native DRM requires an active text VT.
Vulkan is deliberately excluded: its mean selector is not implemented.
The earlier headless idle comparison remains independent evidence.
"""

import argparse
import csv
import math
import os
from pathlib import Path
from statistics import median
from tempfile import TemporaryDirectory

from taskbar_backdrop_perf import binary_info, build_client, check, run_session, summary_row, write_json

ROOT = Path(__file__).resolve().parents[1]
METHODS = ('median', 'mean')
OUTPUT_FIELDS = ('name', 'buffer_width', 'buffer_height', 'scale', 'transform', 'refresh_hz')
METRICS = (
    'cpu_frame_p50_ms', 'cpu_frame_p95_ms', 'cpu_frame_p99_ms',
    'gpu_elapsed_p50_ms', 'gpu_elapsed_p95_ms', 'gpu_elapsed_p99_ms',
    'taskbar_cpu_p95_ms', 'output_commits', 'glass_reblurs',
    'taskbar_paints', 'gpu_samples_dropped',
    'input_sent', 'input_late', 'input_skipped',
)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--out', type=Path, required=True, help='new results directory')
    parser.add_argument('--binary', type=Path, default=ROOT / 'zig-out/bin/rediwm')
    parser.add_argument('--backend', choices=('drm', 'headless'), default='drm')
    parser.add_argument('--seconds', type=float, default=20)
    parser.add_argument('--warmup', type=float, default=2)
    parser.add_argument('--repeats', type=int, default=2, help='AB/BA pairs')
    args = parser.parse_args()
    if args.backend == 'drm' and os.environ.get('XDG_SESSION_TYPE') != 'tty':
        parser.error('DRM comparison requires an active text VT (XDG_SESSION_TYPE=tty)')
    if not math.isfinite(args.seconds) or args.seconds <= 0 or not math.isfinite(args.warmup) or args.warmup <= 0 or args.repeats < 1:
        parser.error('seconds, warmup and repeats must be positive')

    args.binary = args.binary.resolve()
    if not args.binary.is_file():
        parser.error(f'missing compositor: {args.binary}')
    if args.out.exists():
        parser.error(f'choose a new results directory: {args.out}')

    # Reuse the established BC5 input and timing fixture, without altering
    # its native presentation or kernel comparisons.
    args.renderer = 'gles2'
    args.bc4 = False
    args.timer_audit = False
    args.quick = True
    args.renderer_screen = False
    args.out.mkdir(parents=True)
    write_json(args.out / 'metadata.json', dict(
        experiment='D3.6d', backend=args.backend, renderer='gles2',
        capture='full', gaussian='paired', methods=METHODS,
        seconds=args.seconds, warmup=args.warmup, repeats=args.repeats,
        render_node=os.environ.get('WLR_RENDER_DRM_DEVICE'),
        build=binary_info(args.binary, False),
    ))

    deltas = {}
    expected_output = None
    with TemporaryDirectory(prefix='rediwm-d36d-client-') as tmp, \
            (args.out / 'summary.csv').open('w', newline='') as summary, \
            (args.out / 'paired.csv').open('w', newline='') as paired:
        fixture = Path(tmp)
        build_client(fixture)
        summary_writer = None
        pair_writer = csv.writer(paired)
        pair_writer.writerow(('repeat', 'order', 'workload', 'metric', 'mean', 'median', 'median_minus_mean'))
        for repeat in range(1, args.repeats + 1):
            for order, methods in (('AB', METHODS), ('BA', METHODS[::-1])):
                runs = {}
                for method in methods:
                    label = f'{repeat}-{order}-{method}'
                    print(label, flush=True)
                    run = run_session(args, args.binary, 'full', 'paired',
                                      args.out / label, fixture / 'client', False,
                                      contrast_method=method)
                    output = {key: run['output'][key] for key in OUTPUT_FIELDS}
                    if expected_output is None:
                        expected_output = output
                    check(output == expected_output, f'output changed: {output} vs {expected_output}')
                    runs[method] = {}
                    for measurement in run['measurements']:
                        row = summary_row(run, measurement, repeat, order)
                        row['method'] = method
                        work = measurement['perf']['frame_work']['taskbar_cpu']
                        row['taskbar_cpu_p95_ms'] = work['p95_ms'] if work['samples'] else None
                        row['taskbar_paints'] = measurement['perf'].get('taskbar_paints')
                        runs[method][row['workload']] = row
                        if summary_writer is None:
                            summary_writer = csv.DictWriter(summary, fieldnames=row.keys())
                            summary_writer.writeheader()
                        summary_writer.writerow(row)
                    summary.flush()
                check(runs['median'].keys() == runs['mean'].keys(), 'workload mismatch')
                for workload, reference in runs['mean'].items():
                    candidate = runs['median'][workload]
                    for metric in METRICS:
                        before, after = reference[metric], candidate[metric]
                        if before is None or after is None:
                            continue
                        delta = after - before
                        pair_writer.writerow((repeat, order, workload, metric, before, after, delta))
                        if not reference['input_skipped'] and not candidate['input_skipped'] and \
                                not reference['input_late'] and not candidate['input_late']:
                            deltas.setdefault((workload, metric), []).append(delta)
                paired.flush()

    print('Paired medians (input-complete trials only):')
    for (workload, metric), values in sorted(deltas.items()):
        print(f'  {workload:18} {metric:24} n={len(values)} delta={median(values):+.6f}')
    print(f'Results: {args.out}')


if __name__ == '__main__':
    main()
