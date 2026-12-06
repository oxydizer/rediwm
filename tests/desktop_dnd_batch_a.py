#!/usr/bin/env python3
"""Batch A: inbound external negotiation and withdrawal, isolated per case."""
import argparse
import json
from pathlib import Path
import subprocess
import sys
import tempfile

RUNNER = Path(__file__).with_name("desktop_dnd_qualification.py")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bin-dir", type=Path)
    parser.add_argument("--a2", action="store_true", help="external move/unsupported action cases")
    parser.add_argument("--a3", action="store_true", help="independent external drag producers")
    args = parser.parse_args()
    if args.a2 and args.a3:
        parser.error("choose one batch")
    cases = []
    for direction in ("move", "copy"):
        for mode in ("reject", "copy-only", "disconnect"):
            cases.append([f"files-{direction}", "--external", mode,
                          "--start", "518", "264", "--end", "190", "350"])
        for gesture in ("leave-release", "reenter"):
            cases.append([f"files-{direction}", "--gesture", gesture,
                          "--external", "reject", "--start", "518", "264",
                          "--end", "1100", "300", "--outside", "190", "350"])
    if args.a2:
        cases = []
        for origin, start, end in (
            ("desktop", ("1230", "48"), ("550", "350")),
            ("files", ("518", "264"), ("190", "350")),
        ):
            for direction in ("move", "copy"):
                for mode in ("move-only", "ask-only"):
                    cases.append([f"{origin}-{direction}", "--external", mode,
                                  "--start", *start, "--end", *end])
    if args.a3:
        cases = []
        for direction, end in (("desktop-copy", ("600", "400")),
                               ("files-copy", ("1100", "300"))):
            for producer, gesture in (("source-copy", "normal"),
                                      ("source-move", "normal"),
                                      ("source-copy", "escape")):
                cases.append([direction, "--producer", producer, "--gesture", gesture,
                              "--start", "190", "350", "--end", *end])
    batch = "A3" if args.a3 else "A2" if args.a2 else "A"
    root = Path(tempfile.mkdtemp(prefix=f"rediwm-dnd-batch-{batch.lower()}-"))
    results = []
    print("Batch evidence:", root, flush=True)
    for index, case in enumerate(cases, 1):
        cmd = ["dbus-run-session", "--", sys.executable, str(RUNNER), *case]
        if args.bin_dir:
            cmd += ["--bin-dir", str(args.bin_dir.resolve())]
        log = root / f"{index:02d}.log"
        print(f"[{index}/{len(cases)}] {' '.join(case)}", flush=True)
        with log.open("w") as stream:
            result = subprocess.run(cmd, stdout=stream, stderr=subprocess.STDOUT)
        output = log.read_text(errors="replace")
        evidence = next((line.partition(": ")[2] for line in output.splitlines()
                         if line.startswith("Evidence directory: ")), None)
        record = {"case": case, "exit_status": result.returncode,
                  "log": str(log), "evidence": evidence}
        results.append(record)
        (root / "results.json").write_text(json.dumps(results, indent=2) + "\n")
        print("PASS" if result.returncode == 0 else "FAIL", evidence or log, flush=True)
    print(f"\nBatch {batch} summary")
    for result in results:
        print("PASS" if result["exit_status"] == 0 else "FAIL",
              " ".join(result["case"]), result["evidence"] or result["log"])
    passed = sum(r["exit_status"] == 0 for r in results)
    print(f"{passed}/{len(results)} passed; evidence: {root}")
    return int(passed != len(results))


if __name__ == "__main__":
    sys.exit(main())
