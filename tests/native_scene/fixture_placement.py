"""Output-relative placement for probes with an exact pixel or input contract."""


def place(settings, app_id, x, y, *, output=None):
    # Never position a transient sharing its parent's app ID. Its owner and
    # modal status must determine placement, including after a remap.
    # These rules specify raw client pixels, without a server rim.
    settings.write(f'\n[[window_rules]]\napp_id = "{app_id}"\ndialog = false\ndecorations = "client"\nx = {x}\ny = {y}\n')
    if output is not None:
        settings.write(f'output = "{output}"\n')


def scanout(settings, scenario):
    if scenario in ("dual", "settings", "hotplug", "stacked"):
        # The live modes are asserted by check_dual. Place only the seam
        # client, leaving the initial-fullscreen probe on its requested head.
        primary = "NATIVE-3" if scenario == "settings" else "NATIVE-1"
        x, y = (1, -1) if scenario == "stacked" else (320 - 2, 1)
        place(settings, "native.fixture.seam", x, y, output=primary)
    elif scenario in ("scanout", "seat", "seat-active", "gpu"):
        # Clipped first buffer, translucent overlap, then disjoint damage.
        place(settings, "native.fixture.base", -1, -1)
        place(settings, "native.fixture.overlay", 1, 1)
        place(settings, "sample", 40, 40)
    elif scenario == "capture":
        # Keep output and window cursor coordinates identical.
        place(settings, "rediwm.capture-fixture", 0, 0)
        place(settings, "capture.cover", 0, 0)
    elif scenario.startswith("rotation-") or scenario == "input":
        place(settings, "sample", 40, 40)
    if scenario in ("input", "acceleration"):
        place(settings, "rediwm.pointer-constraints", 0, 0)
