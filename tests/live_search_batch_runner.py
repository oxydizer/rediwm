"""Run existing independent LS qualification controls at one immutable revision.

A passing run is preliminary: the native reconciliation matrix is not yet included.
"""
import argparse
import json
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parent.parent
TESTS = ROOT / "tests"


def git(*args):
    return subprocess.check_output(["git", "-C", str(ROOT), *args], text=True).strip()


def run(label, command, cwd, output, marker=None, classified=False):
    log = output / (label + ".log")
    try:
        with log.open("x") as stream:
            result = subprocess.run(command, cwd=cwd, stdout=stream,
                                    stderr=subprocess.STDOUT, check=False)
        code = result.returncode
        passed = code == 0 and (marker is None or marker in log.read_text(errors="replace"))
        verdict = "PASS" if passed else "FAIL" if classified and code == 1 else "NOT QUALIFIED"
    except OSError as exc:
        code, verdict = None, "NOT QUALIFIED"
        print(label, exc, flush=True)
    record = {"group": label, "verdict": verdict, "exit": code, "log": str(log)}
    print(json.dumps(record), flush=True)
    return record


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("revision")
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()
    revision = git("rev-parse", "--verify", args.revision + "^{commit}")
    if git("status", "--porcelain"):
        parser.error("QA checkout must be clean")
    qa_revision = git("rev-parse", "HEAD")
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=False)
    records = []
    def harness(label, script, *extra, **kwargs):
        records.append(run(label, [sys.executable, str(TESTS / script), *extra],
                           ROOT, output, **kwargs))
    harness("A-inventory", "live_search_reconciliation_check.py", revision,
            marker="PASS: preserved")
    harness("B-a11", "shared_filesystem_a11_runner.py", revision,
            "--optimize", "Debug", classified=True)
    for case in ("projection", "cancel"):
        harness("C-" + case, "live_search_projection_runner.py", revision,
                "--case", case, "--optimize", "Debug", marker="PASS: " + case)
    harness("D-oracle-only", "live_search_mutation_oracle.py")
    records.append({"group": "D-native-matrix", "verdict": "NOT IMPLEMENTED"})
    with tempfile.TemporaryDirectory(prefix="qa-ls-batch-") as scratch:
        checkout = Path(scratch) / "checkout"
        git("worktree", "add", "--detach", str(checkout), revision)
        try:
            records.append(run("E-build", ["zig", "build"], checkout, output))
            records.append(run("E-files", ["zig", "build", "test-files", "--summary", "all"],
                               checkout, output))
        finally:
            git("worktree", "remove", "--force", str(checkout))
    report = {"candidate": revision, "qa_revision": qa_revision,
              "optimize": "Debug", "groups": records, "complete": False}
    (output / "summary.json").write_text(json.dumps(report, indent=2) + "\n")
    return 1 if any(r["verdict"] == "FAIL" for r in records) else 2


if __name__ == "__main__":
    raise SystemExit(main())
