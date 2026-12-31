#!/usr/bin/env python3
"""Replay synthetic Type-B touchpad reports against an external pinned checkout.

No download, device access, install, or compositor change. The external
library is compiled from its exact tracked sources into a temporary test
executable. No third-party code is copied into this repository.
"""
import argparse
import os
from pathlib import Path
import shlex
import statistics
import subprocess
import tempfile

UPSTREAM = "256e33c099b09b02492f8145ae86fb73e493220c"
GIT_TIMEOUT = 15
COMPILE_TIMEOUT = 120
REPLAY_TIMEOUT = 30
SOURCES = (
    "src/physics_model.c", "src/resampler.c", "src/tap_click.c",
    "src/engine.c", "src/evdev_decoder.c",
)


def run():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--upstream", required=True, type=Path,
                        help="existing external libtouchpadphysics Git checkout")
    parser.add_argument("--sanitize", choices=("undefined", "address,undefined"),
                        help="optional compiler instrumentation")
    args = parser.parse_args()
    upstream = args.upstream.resolve(strict=True)
    git = ["git", "-C", str(upstream)]
    root = subprocess.check_output(git + ["rev-parse", "--show-toplevel"],
                                   text=True, timeout=GIT_TIMEOUT).strip()
    if Path(root).resolve() != upstream:
        parser.error("--upstream must refer to the checkout root")
    head = subprocess.check_output(git + ["rev-parse", "HEAD"],
                                   text=True, timeout=GIT_TIMEOUT).strip()
    if head != UPSTREAM:
        parser.error(f"expected exact upstream {UPSTREAM}, found {head}")
    if subprocess.check_output(
            git + ["status", "--porcelain", "--untracked-files=no"],
            text=True, timeout=GIT_TIMEOUT).strip():
        parser.error("upstream tracked files are dirty")
    # Refuse extra files even if ignored by upstream Git. A stray header can
    # silently alter a supposedly pinned build; object files are not needed.
    if subprocess.check_output(
            git + ["status", "--porcelain", "--untracked-files=all", "--ignored",
                   "--", "include", "src"], text=True, timeout=GIT_TIMEOUT).strip():
        parser.error("upstream include/src contain extra or modified files; use a clean checkout")
    flags = ["-std=c11", "-Wall", "-Wextra", "-Werror", "-O2", "-UNDEBUG"]
    if args.sanitize:
        flags += ["-g", f"-fsanitize={args.sanitize}", "-fno-omit-frame-pointer"]
    source = Path(__file__).resolve().with_name("touchpadphysics_probe.c")
    cc = shlex.split(os.environ.get("CC", "cc"))
    with tempfile.TemporaryDirectory(prefix="clint-tpp-") as tmp:
        exe = Path(tmp) / "replay"
        subprocess.run(cc + flags + ["-I", str(upstream / "include"), str(source)]
                       + [str(upstream / name) for name in SOURCES]
                       + ["-lm", "-o", str(exe)], check=True, timeout=COMPILE_TIMEOUT)
        result = subprocess.run([str(exe)], check=True, text=True, stdout=subprocess.PIPE,
                                timeout=REPLAY_TIMEOUT)
    print(f"upstream={UPSTREAM} synthetic_immediate_queue_delay_ms=0")
    print(result.stdout, end="")
    rows = {}
    for line in result.stdout.splitlines():
        fields = line.split("\t")
        if len(fields) == 6 and fields[0] in ("pointer", "scroll", "momentum"):
            rows.setdefault((fields[0], int(fields[1])), []).append(float(fields[4]))
    expected = {60: 34, 120: 17, 165: 13, 240: 9}
    for kind in ("pointer", "scroll", "momentum"):
        for hz, count in expected.items():
            values = rows[(kind, hz)]
            if len(values) != count:
                raise RuntimeError(f"incomplete samples {kind} {hz}: {len(values)}")
            print(f"summary kind={kind} hz={hz} samples={count} "
                  f"min_ms={min(values):.3f} median_ms={statistics.median(values):.3f} "
                  f"max_ms={max(values):.3f}")
    if "contracts-PASS" not in result.stdout:
        raise RuntimeError("missing contract receipt")
    print("touchpadphysics-probe-PASS")


if __name__ == "__main__":
    run()
