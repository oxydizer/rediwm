"""Check preservation of named executor regressions across LS/master integration."""
import argparse
import re
import subprocess
from collections import Counter

PATH = "src/files/io_operation_executor_tests.zig"
MASTER = "a899da2a5f5ac8934eaffc3bb858bc80e8b92910"
LS = "6ae2500321e95290414585b1de474125e6804eef"

def git(*args):
    return subprocess.check_output(["git", *args], text=True).strip()

def names(revision):
    return Counter(re.findall(r'^test "([^"]+)"\s*\{',
                              git("show", revision + ":" + PATH), re.M))

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("candidate")
    args = parser.parse_args()
    candidate = git("rev-parse", "--verify", args.candidate + "^{commit}")
    print("candidate:", candidate)
    for baseline in (MASTER, LS):
        if subprocess.run(["git", "merge-base", "--is-ancestor", baseline, candidate]).returncode:
            print("NOT QUALIFIED: missing baseline ancestry:", baseline)
            return 2
    required = names(MASTER) | names(LS)
    observed = names(candidate)
    missing = required - observed
    duplicates = {name: count for name, count in observed.items() if count > 1}
    if missing or duplicates:
        print("Missing:", dict(missing))
        print("Duplicates:", duplicates)
        return 1
    print("PASS: preserved", len(required), "named executor regressions")
    print("Name inventory only; test bodies and execution require separate review.")
    return 0

if __name__ == "__main__":
    raise SystemExit(main())
