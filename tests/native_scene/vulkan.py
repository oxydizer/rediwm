"""Separate positive Vulkan qualification from the no-driver fallback."""
from pathlib import Path
import subprocess
import sys

out = Path(sys.argv[1]).resolve()
binary = out.parent / "native-desktop-vulkan/bin/rediwm-native-desktop"


def check(script, *args, fallback=False):
    scene = [] if script == "kms.py" else [out]
    run = subprocess.run([sys.executable, script, *scene, *args], stdout=subprocess.PIPE,
                         stderr=subprocess.STDOUT, text=True, timeout=120)
    messages = run.stdout.splitlines()
    selected = [line for line in messages if line.startswith("native Vulkan renderer:")]
    software = [line for line in messages if "using Pixman" in line]
    if run.returncode or (fallback and (selected or not software)) or (not fallback and (software or not selected)):
        print("\n".join(messages[-40:]), file=sys.stderr)
        raise AssertionError((script, run.returncode, selected, software))
    for line in messages:
        if line.startswith("native Vulkan") or "passed:" in line or "unwind passed" in line:
            print(line)


check("smoke.py", "--nested", "--desktop", binary)
check("outer.py", "--desktop", binary, "--interop", *sys.argv[2:])
check("outer.py", "--desktop", binary, "--security", "--contrast", *sys.argv[2:])
check("outer.py", "--desktop", binary, "--no-vulkan", fallback=True)
check("kms.py", out.parent / "native-kms-vulkan/bin/rediwm-native-desktop")
