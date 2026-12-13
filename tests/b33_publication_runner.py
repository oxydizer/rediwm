"""Run independent B3.3 tests in a disposable candidate worktree."""
import hashlib
from pathlib import Path
import re
import subprocess
import tempfile

PIN = "0bfea65dd0be1ee49adabef6eb89a48529c9ac8a"
FRAGMENT = Path(__file__).with_name("b33_publication_fragment.zig")
ANCHOR = '    const run_files_tests = b.addSystemCommand(&.{"env"});'
STEP = """
    const qa_b33 = b.addTest(.{
        .root_module = files_tests.root_module,
        .filters = &.{"QA B33 "},
    });
    const run_qa_b33 = b.addSystemCommand(&.{"env"});
    run_qa_b33.addArtifactArg(qa_b33);
    run_qa_b33.has_side_effects = true;
    b.step("test-qa-b33", "Independent B3.3 publication tests").dependOn(&run_qa_b33.step);
"""


# Rewrite only known injected diagnostics in the disposable checkout. Real
# service/runtime errors retain error severity and fail the Zig test runner.
FAULT_LOG_REWRITES = (
    (
        'std.log.err("Files job record update for job {d} failed: {s}", .{ summary.id, @errorName(err) });',
        '''if (err == error.QaInjectedUpdate) {
                        std.log.warn("QA injected update for job {d}: {s}", .{ summary.id, @errorName(err) });
                    } else {
                        std.log.err("Files job record update for job {d} failed: {s}", .{ summary.id, @errorName(err) });
                    }''',
    ),
    (
        'std.log.err("Files terminal record publication abandoned for job {d}", .{summary.id});',
        '''if (err == error.QaInjectedUpdate) {
                        std.log.warn("QA injected publication abandonment for job {d}", .{summary.id});
                    } else {
                        std.log.err("Files terminal record publication abandoned for job {d}", .{summary.id});
                    }''',
    ),
    (
        'std.log.err("Files job {d} retirement request failed: {s}", .{ summary.id, @errorName(err) });',
        '''if (err == error.QaInjectedRetirement) {
                        std.log.warn("QA injected retirement for job {d}: {s}", .{ summary.id, @errorName(err) });
                    } else {
                        std.log.err("Files job {d} retirement request failed: {s}", .{ summary.id, @errorName(err) });
                    }''',
    ),
)

EXPECTED_FAULTS = {
    "QA B33 A transient publication failure": (1, 0, 0),
    "QA B33 B bounded publication abandonment": (2, 1, 0),
    "QA B33 C transient retirement failure": (0, 0, 1),
    "QA B33 D abandonment then retirement failure": (2, 1, 1),
    "QA B33 persistent retirement failure retains ownership": (0, 0, 4),
}

def verify_cases(output, names):
    # Zig prints injected diagnostics between the case heading and its OK.
    # Split at each test heading; never search ahead into a different case.
    sections = re.split(r"(?m)(?=^\d+/\d+\s+)", output)
    seen = set()
    for section in sections:
        match = re.match(r"^\d+/\d+\s+\S+\.test\.(QA B33 [^\r\n]*?)\.\.\.", section)
        if not match:
            continue
        name = match.group(1)
        if name not in names or name in seen:
            raise RuntimeError("unexpected or repeated QA B33 test: " + name)
        seen.add(name)
        if not section.rstrip().endswith("OK"):
            raise RuntimeError("named QA B33 test did not end in OK: " + name)
        counts = (
            section.count("QA injected update for job"),
            section.count("QA injected publication abandonment for job"),
            section.count("QA injected retirement for job"),
        )
        if counts != EXPECTED_FAULTS[name]:
            raise RuntimeError(f"{name}: expected faults {EXPECTED_FAULTS[name]}, got {counts}")
    if seen != set(names):
        raise RuntimeError("missing QA B33 named tests: " + ", ".join(sorted(set(names) - seen)))

def git(root, *args):
    return subprocess.check_output(["git", "-C", str(root), *args], text=True).strip()

def main():
    root = Path(git(FRAGMENT.parent, "rev-parse", "--show-toplevel"))
    if git(root, "status", "--porcelain"):
        raise RuntimeError("QA checkout must be clean")
    fragment = FRAGMENT.read_bytes()
    names = re.findall(r'^test "(QA B33 [^"]+)"', fragment.decode(), re.M)
    if len(names) != 5 or len(set(names)) != 5:
        raise RuntimeError("unexpected fixture inventory")
    print("candidate:", git(root, "rev-parse", PIN + "^{commit}"), flush=True)
    print("QA:", git(root, "rev-parse", "HEAD"), flush=True)
    print("fragment SHA256:", hashlib.sha256(fragment).hexdigest(), flush=True)
    with tempfile.TemporaryDirectory(prefix="qa-b33-") as scratch:
        checkout = Path(scratch) / "checkout"
        git(root, "worktree", "add", "--detach", str(checkout), PIN)
        try:
            build = checkout / "build/tests.zig"
            source = build.read_text()
            if source.count(ANCHOR) != 1:
                raise RuntimeError("unsupported Files build layout")
            # The filtered Files test still links terminal C graphics; retain
            # its Zig-exported inflate symbol in this disposable build only.
            # This mirrors the production executable's linked module.
            keepalive = 'test { _ = @import("files/terminal/graphics_inflate.zig"); }\n'
            tests_root = checkout / "src/files_tests.zig"
            # The filtered build must explicitly discover coordinator tests.
            # Importing it through other modules is not enough: Zig can run
            # unrelated unnamed root tests while omitting all QA cases.
            qa_import = 'test { _ = @import("files/io_coordinator.zig"); }\n'
            tests_root.write_text(tests_root.read_text() + keepalive + qa_import)
            build.write_text(source.replace(ANCHOR, STEP + ANCHOR))
            target = checkout / "src/files/io_coordinator.zig"
            if any(name in target.read_text() for name in names):
                raise RuntimeError("candidate already contains fixture")
            with target.open("ab") as output:
                output.write(b"\n" + fragment)
            injected_source = target.read_text()
            for original, replacement in FAULT_LOG_REWRITES:
                if injected_source.count(original) != 1:
                    raise RuntimeError("unsupported candidate diagnostic layout: " + original)
                injected_source = injected_source.replace(original, replacement)
            target.write_text(injected_source)
            result = subprocess.run(
                ["zig", "build", "test-qa-b33", "-Doptimize=Debug"],
                cwd=checkout, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                text=True, errors="replace", timeout=600,
            )
            print(result.stdout, end="")
            if result.returncode:
                print("NOT QUALIFIED: nonzero runner exit", result.returncode)
                return 1
            try:
                verify_cases(result.stdout, names)
            except RuntimeError as err:
                print("NOT QUALIFIED:", err)
                return 1
            print("PASS: all five independent B3.3 cases")
            return 0
        finally:
            git(root, "worktree", "remove", "--force", str(checkout))

if __name__ == "__main__":
    raise SystemExit(main())
