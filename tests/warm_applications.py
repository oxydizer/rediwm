#!/usr/bin/env python3
"""Firefox warm-start experiment in disposable headless RediWM sessions.

    python3 tests/warm_applications.py --trials 5 --out /tmp/warm-apps.json

Linux, native Wayland Firefox, Pillow, psutil and a ReleaseSafe build.
Measures frame-paced IPC pixel observations, not physical presentation.
The initial launch primes the filesystem and profile. It is not a cold boot.
"""

import argparse
import json
import math
import os
import re
from pathlib import Path
import shutil
import statistics
import tempfile
import time

import psutil

from desktop_zoom import wait_for
from frame_latency import percentile
from ipc_client import IPCClient, ROOT, spawn_compositor, stop_process
from ui_driver import UIDriver


DESKTOP_ID = "firefox.desktop"
READY = "RediWM warm probe"
PAGE_COLOUR = 0x19AD70
FOCUSED = 0x1952EF
TYPED = 0xEB4532
PAGE_TYPED = 0xAB249B
ESCAPE, BACKSPACE = 1, 14
LEFT_BUTTON = 0x110
CTRL, KEY_L, KEY_K = 29, 38, 37

CONFIG = """[compositor]
xwayland = false
desktop_mode = "canvas"
focus_zoom = "keep"
dock_enabled = true
dock_pinned_apps = ["firefox.desktop"]
mini_map_enabled = false
[desktop]
enabled = false
[animations]
enabled = false
[[window_rules]]
backend = "xdg"
maximized = false
y = 8
"""


def setup(home, firefox):
    """Only the disposable profile loads this stylesheet. Both cases use it."""
    profile = home / "profile"
    (profile / "chrome").mkdir(parents=True)
    prefs = {
        "browser.shell.checkDefaultBrowser": False,
        "browser.aboutwelcome.enabled": False,
        "browser.startup.homepage_override.mstone": "ignore",
        "browser.startup.page": 0,
        "browser.sessionstore.resume_from_crash": False,
        "browser.tabs.warnOnClose": False,
        "browser.search.suggest.enabled": False,
        "browser.urlbar.suggest.searches": False,
        "browser.urlbar.suggest.topsites": False,
        "datareporting.policy.dataSubmissionEnabled": False,
        "media.volume_scale": "0.0",
        "dom.webnotifications.enabled": False,
        "toolkit.legacyUserProfileCustomizations.stylesheets": True,
        "network.proxy.type": 1,
        "network.proxy.http": "127.0.0.1",
        "network.proxy.http_port": 1,
        "network.proxy.ssl": "127.0.0.1",
        "network.proxy.ssl_port": 1,
    }
    (profile / "user.js").write_text("".join(
        f'user_pref("{key}", {json.dumps(value)});\n' for key, value in prefs.items()))
    # A real address-bar state change, distinguishable without OCR or a remote
    # debugging service. A shortcut alone must never produce the typed marker.
    (profile / "chrome/userChrome.css").write_text(f"""
        #urlbar-input:focus {{ background: #{FOCUSED:06x} !important; }}
        #urlbar[usertyping] #urlbar-input:focus {{ background: #{TYPED:06x} !important; }}
    """)
    page = home / "probe.html"
    write_page(page, False)
    apps = home / "data/applications"
    apps.mkdir(parents=True)
    command = [firefox, "--no-remote", "--new-instance", "-offline", "-profile",
               str(profile), "--width", "960", "--height", "540", page.as_uri()]
    (apps / DESKTOP_ID).write_text(
        "[Desktop Entry]\nName=Firefox\nType=Application\nStartupWMClass=firefox\nExec="
        + " ".join(json.dumps(arg) for arg in command) + "\n")


def write_page(page, direct):
    # The diagnostic control changes a strip only on a real input event.
    field = f"""<input autofocus style="width:100%; height:60px"
        oninput="if(this.value==='k') {{document.title='probe-input-'+Date.now();
            this.style.background='#{PAGE_TYPED:06x}'}}
            else {{document.title='{READY}';this.style.background=''}}">""" if direct else ""
    page.write_text(f"""<!doctype html><title>Loading</title>
        <style>body {{ background: #{PAGE_COLOUR:06x} }}</style>
        {field}
        <script>onload = () => setTimeout(() => document.title = "{READY}", 0)</script>""")


def environment(home, runtime):
    return dict(HOME=str(home), XDG_CONFIG_HOME=str(home / "config"),
                XDG_DATA_HOME=str(home / "data"), XDG_DATA_DIRS=str(home / "data"),
                XDG_CACHE_HOME=str(home / "cache"), XDG_STATE_HOME=str(runtime / "state"),
                DBUS_SESSION_BUS_ADDRESS=f"unix:path={runtime}/missing-session",
                DBUS_SYSTEM_BUS_ADDRESS=f"unix:path={runtime}/missing-system",
                PULSE_SERVER=f"unix:{runtime}/missing-pulse", PIPEWIRE_RUNTIME_DIR=str(runtime),
                MOZ_ENABLE_WAYLAND="1", GDK_BACKEND="wayland", MOZ_CRASHREPORTER_DISABLE="1",
                REDIWM_APP_SCOPES="0", REDIWM_SESSION_FD="", REDIWM_LOGIN_SESSION="",
                DISPLAY="", XAUTHORITY="", LANG="C.UTF-8")


def window(ipc):
    windows = ipc.get_windows()
    if len(windows) != 1 or windows[0]["backend"] != "xdg":
        raise RuntimeError(f"Expected one native Firefox window, got {windows}")
    return windows[0]


def process_tree(app):
    return [app, *app.children(recursive=True)]


def retained_cost(app, dwell):
    """Use proportional memory once per process. Flag incomplete samples."""
    # Let startup workers settle before measuring the last second of the hold.
    interval = min(1.0, dwell)
    time.sleep(dwell - interval)
    try:
        start = time.monotonic()
        cpu = {p: sum(p.cpu_times()[:2]) for p in process_tree(app)}
    except (psutil.AccessDenied, psutil.NoSuchProcess):
        cpu = {}
    time.sleep(interval)
    after = process_tree(app)
    elapsed = time.monotonic() - start
    busy = None
    if set(cpu) == set(after):
        try:
            busy = sum(sum(p.cpu_times()[:2]) - cpu[p] for p in after)
        except (psutil.AccessDenied, psutil.NoSuchProcess):
            pass
    pss = []
    for process in after:
        try:
            pss.append(process.memory_full_info().pss)
        except (psutil.AccessDenied, psutil.NoSuchProcess):
            pass
    complete = len(pss) == len(after) and set(after) == set(process_tree(app))
    return {"processes": len(after), "pss_processes": len(pss),
            "pss_mib": round(sum(pss) / 2**20, 1) if complete else None,
            "cpu_percent_one_core": round(100 * busy / elapsed, 2) if busy is not None else None}


def markers(ipc):
    # Sample a single vertical strip through both browser chrome and the page.
    pixels = ipc.sample_pixels(460, 0, 1, 420)["pixels"]
    return {colour for colour in (PAGE_COLOUR, FOCUSED, TYPED, PAGE_TYPED)
            if pixels.count(0xff000000 | colour) >= 3}


def prepare(ipc, row, dwell, offscreen):
    start = time.monotonic_ns()
    ipc.launch(DESKTOP_ID)
    ipc.wait_for("window_mapped", timeout_ms=15000)
    parked = window(ipc)
    output = ipc.get_outputs()[0]
    if parked["is_focused"] or parked["x"] < output["logical_width"]:
        raise RuntimeError(f"Prelaunch was not offscreen and unfocused: {parked}")
    # The title makes a round trip from a post-load content task through the
    # browser UI. Only the timed keyboard response establishes interactivity.
    wait_for(lambda: READY in (window(ipc)["title"] or ""), "No post-load title")
    row["preload_ms"] = since(start)
    ipc.wait_for("window_geometry_settled", window_id=parked["id"])
    current = window(ipc)
    if (current["id"] != parked["id"] or current["is_focused"] or
            current["x"] < output["logical_width"]):
        raise RuntimeError("Prelaunch window moved, gained focus or was replaced")
    if not offscreen:
        ipc.minimize(parked["id"])
        place(ipc, parked["id"])
    app = psutil.Process(parked["pid"])
    row.update(retained_cost(app, dwell))
    current = window(ipc)
    hidden = current["x"] >= output["logical_width"] if offscreen else current["is_minimized"]
    if not hidden or current["is_focused"] or current["id"] != parked["id"] or markers(ipc):
        raise RuntimeError("Prelaunched window leaked into the desktop or changed")
    return parked["id"], app


def place(ipc, window_id):
    ipc.action("move_window_to", {"id": window_id, "x": 24, "y": 8})


def since(start):
    return round((time.monotonic_ns() - start) / 1e6, 3)


def client_trace(log, offset, wall_ns, end_ms):
    """Read only this action's Firefox client log. Keep timings only.

    libwayland 1.26 prints HH:MM:SS.us. Align its wall clock to the local
    click, using the minute wrap for these short trials.
    """
    events = {}
    configures = {}
    with open(log.name, "rb") as stream:
        stream.seek(offset)
        for raw in stream:
            line = raw.decode(errors="replace")
            match = re.match(r"\[\d\d:\d\d:(\d\d\.\d+)\]", line)
            if not match:
                continue
            ms = round((float(match[1]) * 1000 - wall_ns / 1e6 % 60000) % 60000, 3)
            if ms > end_ms:
                continue
            if re.search(r"wl_keyboard[#@]\d+\.enter\(", line):
                events.setdefault("enter_ms", ms)
            key = re.search(r"wl_keyboard[#@]\d+\.key\(\d+, \d+, (\d+), 1\)", line)
            if key and int(key[1]) in (KEY_L, KEY_K):
                name = "shortcut_ms" if int(key[1]) == KEY_L else "character_ms"
                events.setdefault(name, ms)
            config = re.search(r"xdg_surface[#@](\d+)\.(ack_configure|configure)\((\d+)\)", line)
            if config:
                ident = config[1], config[3]
                if config[2] == "configure":
                    configures[ident] = ms
                    events.setdefault("configure_ms", ms)
                elif ident in configures:
                    events.setdefault("ack_ms", ms)
                    events.setdefault("ack_delay_ms", round(ms - configures[ident], 3))
            if re.search(r"wl_surface[#@]\d+\.attach\(wl_buffer", line):
                events.setdefault("buffer_attach_ms", []).append(ms)
    if "character_ms" not in events:
        raise RuntimeError("No timestamped Wayland key event. Diagnostics need HH:MM:SS.us client logs.")
    events["configures"] = len(configures)
    return events


def prelaunch(ipc, proc, home, row, dwell):
    """Use the installed warm-app path. The hidden window has no public ID."""
    start = time.monotonic_ns()
    ipc.open_control_center()
    ui = UIDriver(ipc)
    ui.wait_settled("control_center")
    settings = next(w for w in ipc.get_windows() if w["app_id"] == "rediwm-settings")
    wait_for(lambda: any("Prelaunched" in (w.get("label") or "") for w in ui.widgets()),
             "Firefox did not reach prelaunch state", timeout=25)
    row["session_to_prelaunch_ms"] = since(start)
    if ipc.get_focused_window()["id"] != settings["id"]:
        raise RuntimeError("Firefox stole focus")
    ipc.close_window(settings["id"])
    ipc.wait_for("window_closed", window_id=settings["id"])
    profile = str(home / "profile")
    browser, = [p for p in psutil.Process(proc.pid).children() if profile in p.cmdline()]
    row.update(retained_cost(browser, dwell))
    ipc.wait_for_frame()
    if ipc.get_windows() or ipc.get_focused_window() or markers(ipc):
        raise RuntimeError("The prelaunch appeared before activation")
    return None, browser


def activate(ipc, row, retained, log, offscreen):
    box = UIDriver(ipc).find("pin_" + DESKTOP_ID, panel="dock")["global_box"]
    ipc.move_cursor(box["x"] + box["width"] // 2, box["y"] + box["height"] // 2)
    ipc.pointer_button(LEFT_BUTTON, True)
    trace = log if retained else None
    offset = os.stat(log.name).st_size if trace else None
    start = time.monotonic_ns()
    if retained and offscreen:
        # Include the move in the measured interval. Unlike minimize, this
        # variant never sends xdg suspended and keeps the client offscreen.
        place(ipc, retained[0])
    ipc.pointer_button(LEFT_BUTTON, False)
    ipc.wait_for("window_mapped", timeout_ms=15000)
    shown = window(ipc)
    ipc.wait_for("window_focused", window_id=shown["id"])
    row["focus_ms"] = since(start)
    app = psutil.Process(shown["pid"])
    if retained and (retained[0] not in (None, shown["id"]) or app != retained[1] or not retained[1].is_running()):
        raise RuntimeError("Dock spawned another Firefox instead of restoring the original")
    row.update(pid=app.pid, window_id=shown["id"], reused=bool(retained))

    response(ipc, row, start, trace, offset)
    return app


def response(ipc, row, start, trace, offset):
    direct = row["case"].startswith("direct")
    wall_ns = time.time_ns() - (time.monotonic_ns() - start)
    if direct:
        row["send_k_ms"] = since(start)
        ipc.key_down_up(KEY_K)
    else:
        # Sending both immediately can deliver K to the document instead.
        row["send_shortcut_ms"] = since(start)
        ipc.key(CTRL, True)
        ipc.key_down_up(KEY_L)
        ipc.key(CTRL, False)
    frames = []
    while since(start) < 15000:
        ipc.wait_for_frame()
        barrier = since(start)
        seen = markers(ipc)
        observed = since(start)
        if trace:
            frames.append([barrier, observed])
        if PAGE_COLOUR in seen and row["case"] not in ("visible", "direct_visible"):
            row.setdefault("visible_ms", observed)
        if (PAGE_TYPED if direct else TYPED) in seen:
            if "send_k_ms" not in row:
                raise RuntimeError("Typed marker before test key")
            if PAGE_COLOUR in seen:
                row["interactive_ms"] = observed
                row["key_to_response_ms"] = round(observed - row["send_k_ms"], 3)
                if "visible_ms" in row:
                    row["visible_to_response_ms"] = round(observed - row["visible_ms"], 3)
                    if row["case"].startswith("warm"):
                        row["visible_to_address_ms"] = round(row["address_focus_ms"] - row["visible_ms"], 3)
                if trace:
                    row["frames_ms"] = frames
                    row["wayland"] = client_trace(trace, offset, wall_ns, observed)
                    if direct:
                        stamp = wait_for(
                            lambda: re.search(r"probe-input-(\d+)", window(ipc)["title"] or ""),
                            "No timestamp from the test page")
                        row["dom_input_ms"] = round(int(stamp[1]) - wall_ns / 1e6, 3)
                return
        elif not direct and FOCUSED in seen and "address_focus_ms" not in row:
            row["address_focus_ms"] = observed
            row["send_k_ms"] = since(start)
            ipc.key_down_up(KEY_K)
    raise TimeoutError(f"Missing Firefox content, focus or typed marker: {row}")


def reset_input(ipc, direct):
    if direct:
        ipc.key_down_up(BACKSPACE)
    else:
        ipc.key_down_up(ESCAPE)
        ipc.key_down_up(ESCAPE)
        ipc.click_at(460, 350)
    time.sleep(.5)
    if markers(ipc) != {PAGE_COLOUR}:
        raise RuntimeError("Address bar did not reset before visible control")
    if direct:
        wait_for(lambda: READY in (window(ipc)["title"] or ""), "Stale input timestamp")


def controls(ipc, log, row, retained, args):
    # Repeat on the same visible window, then restore the already-used window.
    direct = row["case"] == "direct"
    reset_input(ipc, direct)
    control = {"case": "direct_visible" if direct else "visible"}
    offset = os.stat(log.name).st_size
    response(ipc, control, time.monotonic_ns(), log, offset)
    row["control"] = control
    if not args.offscreen:
        reset_input(ipc, direct)
        ipc.minimize(retained[0])
        time.sleep(args.dwell)
        if not window(ipc)["is_minimized"] or markers(ipc):
            raise RuntimeError("The second minimize did not hide the window")
        repeat = {"case": row["case"] + "_again"}
        activate(ipc, repeat, retained, log, False)
        row["repeat"] = repeat


def trial(args, home, runtime, row):
    warm = row["case"] in ("warm", "direct")
    rules = "x = 1950\nfocus = false\n" if warm and not args.prelaunch else "x = 24\nfocus = true\n"
    config = CONFIG
    if warm and args.prelaunch:
        config = config.replace("[compositor]", '[compositor]\nwarm_prelaunch_apps = ["firefox.desktop"]')
    runtime.mkdir(mode=0o700)
    env = environment(home, runtime)
    env["LC_ALL"] = "C"
    if args.diagnose and warm:
        env["WAYLAND_DEBUG"] = "client"
        write_page(home / "probe.html", row["case"] == "direct")
    proc, log = spawn_compositor(runtime, binary=args.binary, renderer="gles2",
                                 config_content=config + rules, env_extra=env)
    try:
        with IPCClient(runtime, timeout=15) as ipc:
            ipc.wait_for("wallpaper_presented", timeout_ms=15000)
            ipc.wait_for("catalog_published", timeout_ms=15000)
            output = ipc.get_outputs()[0]
            if (output["logical_width"], output["logical_height"]) != (1280, 720):
                raise RuntimeError("This fixture needs the standard 1280 x 720 headless output")
            if ipc.get_windows():
                raise RuntimeError("Expected an empty private desktop")
            if warm and args.prelaunch:
                retained = prelaunch(ipc, proc, home, row, args.dwell)
            else:
                retained = prepare(ipc, row, args.dwell, args.offscreen) if warm else None
            app = activate(ipc, row, retained, log if args.diagnose else None, args.offscreen)
            if args.diagnose and warm:
                controls(ipc, log, row, (row["window_id"], app), args)
            if window(ipc)["id"] != row["window_id"]:
                raise RuntimeError("Unexpected window replacement")
            clients = process_tree(app)
            ipc.close_window(row["window_id"])
            ipc.wait_for("window_closed", window_id=row["window_id"])
            _, alive = psutil.wait_procs(clients, timeout=10)
            if alive:
                raise RuntimeError(f"Firefox processes survived close: {alive}")
    finally:
        stop_process(proc)
        log.close()


def summarize(rows):
    result = {}
    valid = [row for row in rows if "failure" not in row]
    valid += [row[name] for row in valid for name in ("control", "repeat") if name in row]
    for case in dict.fromkeys(row["case"] for row in valid):
        trials = [row for row in valid if row["case"] == case]
        metrics = {}
        for name in ("visible_ms", "interactive_ms", "address_focus_ms", "preload_ms", "session_to_prelaunch_ms",
                     "pss_mib", "cpu_percent_one_core", "dom_input_ms", "enter_ms",
                     "configure_ms", "ack_ms", "ack_delay_ms", "shortcut_ms", "character_ms",
                     "visible_to_address_ms", "key_to_response_ms", "visible_to_response_ms"):
            samples = [value for row in trials
                       if (value := row.get(name, row.get("wayland", {}).get(name))) is not None]
            if samples:
                metrics[name] = {"n": len(samples), "median": round(statistics.median(samples), 3),
                                 "p95": percentile(samples, 95)}
        result[case] = metrics
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=ROOT / "zig-out/release-safe/bin/rediwm")
    parser.add_argument("--firefox", default="firefox")
    method = parser.add_mutually_exclusive_group()
    method.add_argument("--prelaunch", action="store_true",
                        help="use the compositor's prelaunch feature instead of the offscreen experiment")
    method.add_argument("--offscreen", action="store_true",
                        help="leave prelaunch offscreen instead of minimizing it before the click")
    parser.add_argument("--diagnose", action="store_true",
                        help="trace warm restores and compare already-visible and direct typing controls")
    parser.add_argument("--trials", type=int, default=5, help="pairs after the initial priming run")
    parser.add_argument("--dwell", type=float, default=2.0, help="seconds to retain before clicking")
    parser.add_argument("--out", type=Path, help="write all timings and the summary to JSON")
    args = parser.parse_args()
    firefox = shutil.which(args.firefox)
    if not firefox or not args.binary.is_file():
        parser.error("Firefox and a built RediWM binary are required")
    if args.trials < 1 or not math.isfinite(args.dwell) or args.dwell <= 0:
        parser.error("trials and dwell must be positive")
    os.umask(0o077)
    for name in ("WAYLAND_SOCKET", "XDG_ACTIVATION_TOKEN", "DESKTOP_STARTUP_ID"):
        os.environ.pop(name, None)
    report = {"backend": "headless GLES2, frame-paced IPC pixels",
              "initial": "unprimed profile, uncontrolled OS page cache",
              "binary": str(args.binary), "dwell_seconds": args.dwell,
              "diagnose": args.diagnose, "offscreen": args.offscreen,
              "prelaunch": args.prelaunch, "trials": []}
    cases = ["initial"]
    for pair in range(args.trials):
        other = "direct" if args.diagnose else "cached"
        cases.extend(("warm", other) if pair % 2 else (other, "warm"))
    with tempfile.TemporaryDirectory(prefix="rediwm-warm-") as directory:
        home = Path(directory)
        setup(home, str(Path(firefox).absolute()))
        for index, case in enumerate(cases):
            row = {"case": case}
            report["trials"].append(row)
            try:
                trial(args, home, home / str(index), row)
            except Exception as error:
                row["failure"] = f"{type(error).__name__}: {error}"
                break
            print(json.dumps({key: value for key, value in row.items()
                              if key not in ("frames_ms", "wayland", "control", "repeat")}), flush=True)
    report["summary"] = summarize(report["trials"])
    if args.out:
        args.out.write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps(report["summary"], indent=2))
    if "failure" in row:
        raise SystemExit(row["failure"])


if __name__ == "__main__":
    main()
