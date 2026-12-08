"""RediTerm composes through text-input-v3, what Fcitx5 speaks.

A real input-method-v2 peer shows a preedit at the cursor and commits into
the PTY. The caret rectangle follows the cursor, focus changes and tab
switches re-activate the input method, and clearing the preedit restores
the row exactly (partial repaints leave nothing behind).
"""
import subprocess
import time

from PIL import Image, ImageChops

from input_protocols import compile_client
from ipc_client import stop_process
from xwayland_support import wait_for

ENTER, CTRL, SHIFT, KEY_T = 28, 29, 42, 20


class InputMethod:
    def __init__(self, tmp, env):
        compile_client(tmp)
        self.log = tmp / "ime.log"
        with self.log.open("w") as out:
            self.process = subprocess.Popen([str(tmp / "protocol-client"), "ime"], env=env,
                                            stdin=subprocess.PIPE, stdout=out, stderr=out, text=True)
        wait_for(lambda: "ready" in self.text(), "IME peer did not start")
        self.send("method")

    def text(self):
        return self.log.read_text()

    def send(self, command):
        before = self.text().count(f"ack {command}\n")
        self.process.stdin.write(command + "\n")
        self.process.stdin.flush()
        wait_for(lambda: self.text().count(f"ack {command}\n") > before,
                 lambda: f"IME {command.split(' ', 1)[0]}: {self.text()[-1500:]}")

    def count(self, name):
        return sum(1 for line in self.text().splitlines() if line == name or line.startswith(name + " "))


def check_ime(ipc, tmp, work, launch, windows, env):
    method = InputMethod(tmp, env)
    try:
        _check(ipc, tmp, work, launch, windows, method)
    except Exception:
        print("ime.log:\n" + method.text()[-3000:])
        raise
    finally:
        stop_process(method.process)


def _check(ipc, tmp, work, launch, windows, method):
    def read(name):
        path = work / name
        return path.read_bytes() if path.exists() else None

    def run(command):
        ipc.type_text(command)
        ipc.key_down_up(ENTER)

    def focused():
        return ipc.query("get_text_input").get("focused") or {}

    def caret():
        state = focused()
        return state.get("cursor_rectangle") if state.get("enabled") else None

    def settled():
        # The input method's commit must answer the caret's latest state:
        # the compositor drops a reply to an older one.
        seen = []

        def same():
            seen.append(caret())
            time.sleep(0.25)
            return seen[-1] if seen[-1] and len(seen) > 1 and seen[-1] == seen[-2] else None
        return wait_for(same, "the caret rectangle did not settle")

    # A UTF-8 locale, or readline turns the commit's bytes into Meta keys.
    app = launch(extra_env={"LANG": "C.UTF-8", "LC_ALL": "C.UTF-8"})
    ipc.wait_for("window_mapped", app_id="rediwm-terminal")
    win = windows()[0]
    ipc.focus_window(win["id"])
    ipc.wait_for("window_geometry_settled", window_id=win["id"])
    box = ipc.get_window_debug(win["id"])["client_box"]
    ipc.move_cursor(box["x"] + 40, box["y"] + box["height"] // 2)
    run("clear; printf ready > ime-ready.txt")
    wait_for(lambda: read("ime-ready.txt") == b"ready", "the shell did not start")

    # The tab enables text input as a terminal, at its cursor.
    wait_for(lambda: method.count("activate") > 0, "RediTerm did not enable text input")
    wait_for(caret, "no caret rectangle")
    state = focused()
    assert state["content_purpose"] in (13, "terminal"), state
    assert state["surrounding_bytes"] == 0, state
    start = caret()
    ipc.type_text("printf %s ")
    moved = wait_for(lambda: (r := caret()) and r["x"] > start["x"] and r, "the caret rectangle did not follow the cursor")
    assert moved["y"] == start["y"] and moved["height"] == start["height"], (start, moved)
    cell = (moved["x"] - start["x"]) / len("printf %s ")
    assert 4 <= cell <= 30, (start, moved)

    # A preedit is drawn on the cursor's row only, and clearing it restores
    # the row exactly.
    shot = tmp / "ime.png"

    def capture():
        time.sleep(0.7)  # The client's caret glide settles.
        ipc.wait_for_frame()
        shot.unlink(missing_ok=True)
        ipc.screenshot(path=str(shot), window_id=win["id"])
        with Image.open(shot) as image:
            return image.convert("RGB")

    before = capture()
    method.send("preedit-text 拼音")
    composing = capture()
    changed = ImageChops.difference(before, composing).getbbox()
    assert changed, "the preedit was not drawn"
    scale = before.width / box["width"]
    assert changed[3] - changed[1] <= (moved["height"] + 2) * scale, (changed, moved)
    method.send("preedit-text ")
    cleared = capture()
    assert ImageChops.difference(before, cleared).getbbox() is None, "clearing the preedit left pixels behind"

    # The commit is typed into the PTY, after what the keyboard typed.
    method.send("preedit-text 中")
    method.send("commit-text 中文")
    run(" > ime-commit.txt")
    wait_for(lambda: read("ime-commit.txt") == "中文".encode(), lambda: f"commit wrote {read('ime-commit.txt')!r}")
    print("PASS: RediTerm draws the preedit at the cursor and types IME commits")

    # Focus loss disables the input. Without that, the input method is never
    # activated again when the window comes back.
    activations = method.count("activate")
    deactivations = method.count("deactivate")
    other = launch("-e", "sh", "-c", "while [ ! -e ime-other-done ]; do sleep .05; done")
    second = wait_for(lambda: len(windows()) == 2 and next(w for w in windows() if w["id"] != win["id"]),
                      "the second window did not map")
    ipc.focus_window(second["id"])
    wait_for(lambda: method.count("deactivate") > deactivations, "focus loss did not deactivate the IME")
    wait_for(lambda: method.count("activate") > activations and focused().get("window_id") == second["id"],
             "the second window did not enable text input")
    activations = method.count("activate")
    (work / "ime-other-done").touch()
    ipc.wait_for("window_closed", window_id=second["id"])
    assert other.wait(timeout=5) == 0
    ipc.focus_window(win["id"])
    wait_for(lambda: method.count("activate") > activations and focused().get("window_id") == win["id"],
             "the IME was not activated again after focus returned")
    ipc.type_text("printf %s ")
    settled()
    method.send("commit-text 再")
    run(" > ime-again.txt")
    wait_for(lambda: read("ime-again.txt") == "再".encode(), "a commit after refocus did not arrive")

    # A new tab is a new target: the input method starts over there, and
    # the commit goes to the selected shell.
    activations = method.count("activate")
    ipc.key(CTRL, True)
    ipc.key(SHIFT, True)
    ipc.key_down_up(KEY_T)
    ipc.key(SHIFT, False)
    ipc.key(CTRL, False)
    wait_for(lambda: method.count("activate") > activations, "a new tab did not re-enable text input")
    run("printf %s \"$$\" > ime-tab-pid.txt")
    wait_for(lambda: read("ime-tab-pid.txt"), "the new tab's shell did not start")
    ipc.type_text("printf %s ")
    settled()
    # A reply to the previous method state must not reach the new shell.
    method.send("stale")
    method.send("commit-text 标签")
    activations = method.count("activate")
    run(" > ime-tab.txt; exit")
    wait_for(lambda: read("ime-tab.txt") == "标签".encode(), "the commit did not reach the new tab")
    # Back on the first tab, which composes again.
    wait_for(lambda: method.count("activate") > activations, "closing the tab did not re-target text input")
    print("PASS: RediTerm re-activates the IME after focus changes and per tab")

    run("exit")
    ipc.wait_for("window_closed", window_id=win["id"])
    assert app.wait(timeout=5) == 0
