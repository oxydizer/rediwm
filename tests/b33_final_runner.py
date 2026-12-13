"""Independent final-files qualification in a disposable pinned worktree."""
import hashlib
from pathlib import Path
import re
import subprocess
import tempfile

PIN = "69c78b13de6a139c50b07e8f6d736167a12da9d4"
FRAGMENT = Path(__file__).with_name("b33_final_files.zig")
DESKTOP = FRAGMENT.with_name("b33_final_desktop.zig")
ANCHOR = '    const run_files_tests = b.addSystemCommand(&.{"env"});'
STEP = """
    const qa_final_files = b.addTest(.{
        .root_module = files_tests.root_module,
        .filters = &.{"QA B33 final "},
    });
    const run_qa_final_files = b.addSystemCommand(&.{"env"});
    run_qa_final_files.addArtifactArg(qa_final_files);
    run_qa_final_files.has_side_effects = true;
    b.step("test-qa-final-files", "Independent B3.3 final-files tests").dependOn(&run_qa_final_files.step);
"""

def git(root, *args):
    return subprocess.check_output(["git", "-C", str(root), *args], text=True).strip()

def main():
    root = Path(git(FRAGMENT.parent, "rev-parse", "--show-toplevel"))
    if git(root, "status", "--porcelain"):
        raise RuntimeError("QA checkout must be clean")
    fragment = FRAGMENT.read_bytes()
    names = re.findall(r'^test "(QA B33 final-files [^"]+)"', fragment.decode(), re.M)
    if len(names) != 2:
        raise RuntimeError("unexpected fixture inventory")
    print("candidate:", git(root, "rev-parse", PIN + "^{commit}"), flush=True)
    print("QA:", git(root, "rev-parse", "HEAD"), flush=True)
    print("fragment SHA256:", hashlib.sha256(fragment).hexdigest(), flush=True)
    with tempfile.TemporaryDirectory(prefix="qa-b33-final-files-") as scratch:
        checkout = Path(scratch) / "checkout"
        git(root, "worktree", "add", "--detach", str(checkout), PIN)
        try:
            build = checkout / "build/tests.zig"
            source = build.read_text()
            if source.count(ANCHOR) != 1:
                raise RuntimeError("unsupported Files build layout")
            ui_anchor = "    const run_ui_tests = b.addSystemCommand(&.{\"env\"});"
            ui_step = STEP.replace("qa_final_files", "qa_final_desktop").replace("final-files", "final-desktop").replace("files_tests.root_module", "ui_tests_module")
            if source.count(ui_anchor) != 1:
                raise RuntimeError("unsupported UI build layout")
            build.write_text(source.replace(ANCHOR, STEP + ANCHOR).replace(ui_anchor, ui_step + ui_anchor))
            with (checkout / "src/desktop/transfers.zig").open("ab") as output:
                output.write(b"\n" + DESKTOP.read_bytes())
            print("desktop fragment SHA256:", hashlib.sha256(DESKTOP.read_bytes()).hexdigest(), flush=True)
            tests_root = checkout / "src/files_tests.zig"
            tests_root.write_text(tests_root.read_text() +
                '\ntest { _ = @import("files/terminal/graphics_inflate.zig"); }\n'
                'test { _ = @import("files/io_coordinator.zig"); }\n')
            target = checkout / "src/files/io_coordinator.zig"
            with target.open("ab") as output:
                output.write(b"\n" + fragment)
            failed = False
            for target_name, fixture in (("test-qa-final-files", FRAGMENT), ("test-qa-final-desktop", DESKTOP)):
                cases = re.findall(r'^test "(QA B33 final [^"]+)"', fixture.read_text(), re.M)
                result = subprocess.run(
                    ["zig", "build", target_name, "-Doptimize=Debug"],
                    cwd=checkout, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                    text=True, errors="replace", timeout=600,
                )
                print(result.stdout, end="")
                for name in cases:
                    ok = len(re.findall(r"(?m)^\d+/\d+\s+\S+\.test\." + re.escape(name) + r"\.\.\.OK\s*$", result.stdout)) == 1
                    print(("PASS: " if ok else "NOT QUALIFIED: ") + name)
                    failed |= not ok
                failed |= result.returncode != 0 or len(cases) != 2
            print("NOT QUALIFIED: final batch" if failed else "PASS: all four final B3.3 cases")
            return int(failed)
        finally:
            git(root, "worktree", "remove", "--force", str(checkout))

if __name__ == "__main__":
    raise SystemExit(main())
