"""Run identical QA driver against a disposable clean Git worktree.

Linux only. No mounts, no privileged operations. Run from the QA checkout.
"""
import argparse
import os
from pathlib import Path
import re
import signal
import hashlib
import subprocess
import tempfile
import time

from shared_filesystem_a11 import Fixture, assess
from shared_filesystem_verdict import Verdict

DRIVER = Path(__file__).with_name("shared_filesystem_a11_driver.zig")
STEP = """
    const qa_a11 = b.addTest(.{
        .root_module = files_tests.root_module,
        .filters = &.{"QA A11 independent recursive cross-device driver"},
    });
    const run_qa_a11 = b.addSystemCommand(&.{"env"});
    run_qa_a11.addArtifactArg(qa_a11);
    run_qa_a11.has_side_effects = true;
    b.step("test-qa-a11", "Independent A11 driver").dependOn(&run_qa_a11.step);
"""
ANCHOR = '    const run_files_tests = b.addSystemCommand(&.{"env"});'


def git(root, *args):
    return subprocess.check_output(["git", "-C", str(root), *args], text=True).strip()


def run_case(worktree, source_parent, destination_parent, action, optimize, identical=False, absent_tree=False):
    with tempfile.TemporaryDirectory(prefix="qa-a11-", dir=source_parent) as source, \
         tempfile.TemporaryDirectory(prefix="qa-a11-", dir=destination_parent) as destination, \
         tempfile.TemporaryDirectory(prefix="qa-a11-control-") as control:
        try:
            fixture = Fixture(source, destination, identical=identical, absent=action == "absent", absent_tree=absent_tree)
        except OSError as exc:
            print("INCONCLUSIVE fixture:", exc)
            return Verdict.INCONCLUSIVE
        permission = Path(control) / "permission"
        ready = Path(control) / "ready"
        env = dict(os.environ, REDIWM_QA_A11_READY=str(ready), REDIWM_QA_A11_PERMISSION=str(permission), REDIWM_QA_A11_SOURCE=source,
                   REDIWM_QA_A11_DESTINATION=destination, REDIWM_QA_A11_ACTION=action)
        checkpoints = []
        with tempfile.TemporaryFile(mode="w+t") as log:
            try:
                process = subprocess.Popen(["zig", "build", "test-qa-a11", "-Doptimize=" + optimize],
                                           cwd=worktree, env=env, stdout=log,
                                           stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                                           start_new_session=True)
            except OSError as exc:
                print("INCONCLUSIVE execution:", exc)
                return Verdict.INCONCLUSIVE
            deadline = time.monotonic() + 600
            try:
                while process.poll() is None:
                    if time.monotonic() >= deadline:
                        print("INCONCLUSIVE execution timeout")
                        return Verdict.INCONCLUSIVE
                    if not checkpoints and ready.exists():
                        snapshot = fixture.snapshot()
                        observations = (snapshot.source, snapshot.destination, *snapshot.guards)
                        if any(e.state == "unknown" for e in observations):
                            checkpoints.append(Verdict.INCONCLUSIVE)
                        else:
                            same = (snapshot == fixture.before and
                                    fixture.namespace() == fixture.namespace_before)
                            checkpoints.append(Verdict.PASS if same else Verdict.FAIL)
                        pending = permission.with_suffix(".pending")
                        with pending.open("x") as decision:
                            decision.write("Y" if checkpoints[-1] == Verdict.PASS else "N")
                        os.replace(pending, permission)
                    time.sleep(0.02)
            except OSError as exc:
                print("INCONCLUSIVE observer:", exc)
                return Verdict.INCONCLUSIVE
            finally:
                if process.poll() is None:
                    try:
                        os.killpg(process.pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                    process.wait()
            log.seek(0)
            output = log.read()
        if Verdict.FAIL in checkpoints:
            return Verdict.FAIL
        if Verdict.INCONCLUSIVE in checkpoints:
            return Verdict.INCONCLUSIVE
        print(output)
        terminal = re.findall(r"QA_A11 terminal=(\w+) conflict=(true|false) leaf=(\w+)", output)
        retired = output.count("QA_A11 retired=1") == 1
        if process.returncode or len(terminal) != 1 or not retired:
            return Verdict.INCONCLUSIVE
        state, conflict, leaf = terminal[0]
        if conflict == "true" and checkpoints != [Verdict.PASS]:
            return Verdict.INCONCLUSIVE
        report = {"completed": "completed", "cancelled": "cancelled",
                  "completed_with_errors": "failed", "failed": "failed"}.get(state)
        if action == "skip" and state == "completed" and conflict == "true" and leaf == "skipped":
            report = "skipped"
        after = fixture.snapshot()
        verdict = assess(fixture.before, after, action=action, report=report,
                         retired=True, terminal=True, quiescent=True,
                         conflict_seen=conflict == "true", identical=identical,
                         absent=action == "absent")
        namespace = fixture.assess_namespace(action)
        if Verdict.FAIL in (verdict, namespace):
            verdict = Verdict.FAIL
        elif Verdict.INCONCLUSIVE in (verdict, namespace):
            verdict = Verdict.INCONCLUSIVE
        print(action, "identical=" + str(identical), "absent_tree=" + str(absent_tree),
              optimize, verdict.value)
        return verdict


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("revision")
    parser.add_argument("--source-parent", default="/tmp")
    parser.add_argument("--destination-parent", default="/dev/shm")
    parser.add_argument("--optimize", choices=["Debug", "ReleaseSafe"], default="Debug")
    args = parser.parse_args()
    root = Path(git(Path(__file__).parent, "rev-parse", "--show-toplevel"))
    revision = git(root, "rev-parse", "--verify", args.revision + "^{commit}")
    print("revision:", revision)
    print("driver sha256:", hashlib.sha256(DRIVER.read_bytes()).hexdigest())
    with tempfile.TemporaryDirectory(prefix="qa-a11-build-") as scratch:
        worktree = Path(scratch) / "checkout"
        git(root, "worktree", "add", "--detach", str(worktree), revision)
        try:
            build = worktree / "build/tests.zig"
            content = build.read_text()
            if content.count(ANCHOR) != 1:
                raise RuntimeError("unsupported Files test build layout")
            build.write_text(content.replace(ANCHOR, STEP + ANCHOR))
            test = worktree / "src/files/io_operation_executor_tests.zig"
            with test.open("a") as output:
                output.write("\n" + DRIVER.read_text())
            results = [run_case(worktree, args.source_parent, args.destination_parent,
                                action, args.optimize, identical, absent_tree)
                       for action, identical, absent_tree in [("skip", False, False), ("cancel", False, False),
                           ("replace", False, False), ("absent", False, False), ("absent", False, True),
                           ("skip", True, False), ("copy", False, False)]]
        finally:
            git(root, "worktree", "remove", "--force", str(worktree))
    return 1 if Verdict.FAIL in results else 2 if Verdict.INCONCLUSIVE in results else 0


if __name__ == "__main__":
    raise SystemExit(main())
