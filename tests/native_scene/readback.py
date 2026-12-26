"""Measure the renderer in the full-pixel smoke suite and exercise a late failure."""
from pathlib import Path
import subprocess


def build(runtime):
    library = Path(runtime) / "readback.so"
    subprocess.run(["cc", "-shared", "-fPIC", "-Wall", "-Wextra", "-Werror",
                    Path(__file__).with_suffix(".c"), "-ldl", "-o", library], check=True)
    return library


def verify(trace, api, failure):
    messages = trace.read_text()
    assert messages.count("rejected BGRA") <= 1, messages[-1000:]
    areas = [tuple(map(int, line.split()[2:])) for line in messages.splitlines()
             if line.startswith(f"readback {api} ")]
    full = (0, 0, 320, 240)
    patch = (1, 1, 1, 1)
    assert areas and areas[0] == full, messages[-1000:]
    if failure:
        assert areas[-1] == patch and "frame failed, using Pixman" in messages, messages[-1000:]
        print(f"{api} passed: pixel comparison after a failed partial GPU frame")
    else:
        assert "using Pixman" not in messages, messages[-1000:]
        assert areas.count(full) == 1 and areas.count(patch) >= 2, areas
        pixels = sum(width * height for _, _, width, height in areas)
        print(f"{api} passed: {pixels} readback pixels across {len(areas)} transfers")
