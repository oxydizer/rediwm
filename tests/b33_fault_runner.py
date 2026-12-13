"""Independent fault qualification in a disposable pinned worktree."""
import hashlib
from pathlib import Path
import re
import subprocess
import tempfile

PIN = "69c78b13de6a139c50b07e8f6d736167a12da9d4"
FRAGMENT = Path(__file__).with_name("b33_fault_fragment.zig")
ANCHOR = '    const run_files_tests = b.addSystemCommand(&.{"env"});'
STEP = """
    const qa_fault = b.addTest(.{
        .root_module = files_tests.root_module,
        .filters = &.{"QA B33 fault "},
    });
    const run_qa_fault = b.addSystemCommand(&.{"env"});
    run_qa_fault.addArtifactArg(qa_fault);
    run_qa_fault.has_side_effects = true;
    b.step("test-qa-fault", "Independent B3.3 fault tests").dependOn(&run_qa_fault.step);
"""

def git(root, *args):
    return subprocess.check_output(["git", "-C", str(root), *args], text=True).strip()

def main():
    root = Path(git(FRAGMENT.parent, "rev-parse", "--show-toplevel"))
    if git(root, "status", "--porcelain"):
        raise RuntimeError("QA checkout must be clean")
    fragment = FRAGMENT.read_bytes()
    names = re.findall(r'^test "(QA B33 fault [^"]+)"', fragment.decode(), re.M)
    if len(names) != 1:
        raise RuntimeError("unexpected fixture inventory")
    print("candidate:", git(root, "rev-parse", PIN + "^{commit}"), flush=True)
    print("QA:", git(root, "rev-parse", "HEAD"), flush=True)
    print("fragment SHA256:", hashlib.sha256(fragment).hexdigest(), flush=True)
    with tempfile.TemporaryDirectory(prefix="qa-b33-fault-") as scratch:
        checkout = Path(scratch) / "checkout"
        git(root, "worktree", "add", "--detach", str(checkout), PIN)
        try:
            build = checkout / "build/tests.zig"
            source = build.read_text()
            if source.count(ANCHOR) != 1:
                raise RuntimeError("unsupported Files build layout")
            build.write_text(source.replace(ANCHOR, STEP + ANCHOR))
            tests_root = checkout / "src/files_tests.zig"
            tests_root.write_text(tests_root.read_text() +
                '\ntest { _ = @import("files/terminal/graphics_inflate.zig"); }\n'
                'test { _ = @import("files/io_coordinator_notify.zig"); }\n')
            target = checkout / "src/files/io_coordinator_notify.zig"
            source = target.read_text()
            guard = '    if (@import("builtin").is_test and self.sink == null) return;'
            if source.count(guard) != 1:
                raise RuntimeError("unsupported notification guard")
            # Substitute only executable path, not spawn/reap logic.
            helper = Path(scratch) / "notify-send"
            helper.write_text("#!/bin/sh\ncase \"$3\" in\n slow) exec /usr/bin/sleep 60;;\n fail) exit 7;;\n *) exit 0;;\nesac\n")
            helper.chmod(0o700)
            if source.count('"notify-send",') != 1:
                raise RuntimeError("unsupported spawn layout")
            target.write_text(source.replace(guard, "").replace('"notify-send",', '"' + str(helper) + '",'))
            import os
            env = dict(os.environ, QA_B33_HELPER=str(helper))
            with target.open("ab") as output:
                output.write(b"\n" + fragment)
            result = subprocess.run(
                ["zig", "build", "test-qa-fault", "-Doptimize=Debug"],
                cwd=checkout, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                text=True, errors="replace", timeout=600,
            )
            print(result.stdout, end="")
            if result.returncode or any(len(re.findall(
                r"(?ms)^\d+/\d+\s+\S+\.test\." + re.escape(name) + r"\.\.\.(?:(?!^\d+/\d+ ).)*?OK\s*$",
                result.stdout)) != 1 for name in names):
                print("NOT QUALIFIED: fault case missing, failed or nonzero exit")
                return 1
            for marker in ("notifier capacity exhausted", "notification child failed", "notification shutdown:", "notification spawn failed"):
                if marker not in result.stdout:
                    print("NOT QUALIFIED: missing diagnostic", marker)
                    return 1
            print("PASS: independent notifier fault controls")
            return 0
        finally:
            git(root, "worktree", "remove", "--force", str(checkout))

if __name__ == "__main__":
    raise SystemExit(main())
