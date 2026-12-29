#!/usr/bin/env python3
"""Taking a Border control back in Clint, by Undo and by the same control
again. Real button events from the private libinput fixture, simulated KMS."""
import os
from pathlib import Path
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from native_scene.chrome_parity import Chrome, GREEN, RED, run


def undo(desk: Chrome):
    """One control is one step for Undo, from and to every layout."""
    a, b = desk.window("undo-a", RED, 100, 120), desk.window("undo-b", GREEN, 700, 200)
    first = desk.settle()

    def click(slot):
        time.sleep(0.65)  # two controls within 600 ms are one step, as in Classic
        after = desk.click(*desk.rim(a, slot))
        assert desk.focused() == b, "a control moved the focus"
        return after

    tiled = click("left")
    assert tiled[a]["placement"] == "manual"
    assert desk.undo() == first, "a snap is undone"
    assert desk.undo() == first, "in one step"
    maximized = click("top")
    assert maximized[a]["is_maximized"]
    assert desk.undo() == first, "a maximize is undone"
    click("top")
    snapped = click("right")
    assert snapped[a]["placement"] == "manual" and not snapped[a]["is_maximized"]
    assert desk.undo() == maximized, "back to the maximize it was snapped from"
    assert click("top") == snapped, "which then came from that tile, as in Classic"
    assert click("right") == first
    assert click("left") == tiled
    click("top")
    assert desk.undo() == tiled, "back to the tile it was maximized from"
    assert click("left") == first, "which still knows where the window floated"


if __name__ == "__main__":
    os.environ.setdefault("REDIWM_TEST_BACKEND", "clint")
    for case in [(undo,)]:
        if len(sys.argv) < 2 or case[0].__name__ in sys.argv[1:]:
            run(*case)
