"""Run the independent projection test in a disposable candidate checkout."""
import argparse
import hashlib
from pathlib import Path
import re
import subprocess
import tempfile

FRAGMENT = Path(__file__).with_name("live_search_projection_fragment.zig")
NAME = "QA live search projection retains surviving selection across removal and replay"
ANCHOR = '    const run_files_tests = b.addSystemCommand(&.{"env"});'
TEST_ROOT_ANCHOR = 'test {\n    _ = @import("files/thumb_decode.zig");'
TEST_ROOT_INSERT = 'test {\n    _ = @import("files/app_search.zig");\n    _ = @import("files/thumb_decode.zig");'
STEP = """
    const qa_projection = b.addTest(.{
        .root_module = files_tests.root_module,
        .filters = &.{"QA live search projection retains surviving selection across removal and replay"},
    });
    const run_qa_projection = b.addSystemCommand(&.{"env"});
    run_qa_projection.addArtifactArg(qa_projection);
    run_qa_projection.has_side_effects = true;
    b.step("test-qa-projection", "Independent projection test").dependOn(&run_qa_projection.step);
"""


def git(root, *args):
    return subprocess.check_output(["git", "-C", str(root), *args], text=True).strip()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("revision")
    parser.add_argument("--case", choices=["projection", "cancel"], default="projection")
    parser.add_argument("--optimize", choices=["Debug", "ReleaseSafe"], default="Debug")
    args = parser.parse_args()
    root = Path(git(FRAGMENT.parent, "rev-parse", "--show-toplevel"))
    revision = git(root, "rev-parse", "--verify", args.revision + "^{commit}")
    name = NAME if args.case == "projection" else "QA LS cancellation preserves worker retirement and unrelated conflict"
    module = "app_search" if args.case == "projection" else "io_manager"
    fragment = (FRAGMENT if args.case == "projection" else FRAGMENT.with_name("live_search_cancel_fragment.zig")).read_bytes()
    print("revision:", revision, flush=True)
    print("fragment sha256:", hashlib.sha256(fragment).hexdigest(), flush=True)
    print("optimize:", args.optimize, flush=True)
    with tempfile.TemporaryDirectory(prefix="qa-ls-projection-") as scratch:
        checkout = Path(scratch) / "checkout"
        git(root, "worktree", "add", "--detach", str(checkout), revision)
        try:
            build = checkout / "build/tests.zig"
            source = build.read_text()
            if source.count(ANCHOR) != 1:
                raise RuntimeError("unsupported Files test build layout")
            build.write_text(source.replace(ANCHOR, STEP.replace(NAME, name) + ANCHOR))
            tests_root = checkout / "src/files_tests.zig"
            imports = tests_root.read_text()
            if imports.count(TEST_ROOT_ANCHOR) != 1:
                raise RuntimeError("unsupported Files test root layout")
            tests_root.write_text(imports.replace(TEST_ROOT_ANCHOR, TEST_ROOT_INSERT.replace("app_search", module), 1))
            target = checkout / f"src/files/{module}.zig"
            if name in target.read_text():
                raise RuntimeError("candidate already contains QA test")
            with target.open("ab") as output:
                output.write(b"\n" + fragment)
            result = subprocess.run(
                ["zig", "build", "test-qa-projection", "-Doptimize=" + args.optimize],
                cwd=checkout, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                text=True, errors="replace", check=False,
            )
            print(result.stdout, end="")
            if result.returncode:
                print("NOT QUALIFIED: build or test failed")
                return 1
            matches = re.findall(r"^.*test\." + re.escape(name) + r"\.\.\.OK\s*$",
                                 result.stdout, re.MULTILINE)
            if len(matches) != 1:
                print(f"INCONCLUSIVE: expected exactly one passing named test; observed {len(matches)}")
                return 2
            print("PASS: " + args.case)
            return 0
        finally:
            git(root, "worktree", "remove", "--force", str(checkout))


if __name__ == "__main__":
    raise SystemExit(main())
