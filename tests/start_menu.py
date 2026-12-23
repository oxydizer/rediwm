#!/usr/bin/env python3
"""Headless Start menu regression check. Run after zig build; requires Pillow.
Uses the installed application catalog to exercise cold icon lookup.
Also checks that open/close animations reuse the painted panel instead of
repainting it, including a frozen-clock fixture and a 1.5 scale run.
"""
from pathlib import Path
import os
import subprocess
import tempfile
import time

from PIL import Image, ImageChops

from desktop_zoom import build_client
from ipc_client import IPCClient, IPCError, spawn_compositor, stop_process

from ui_driver import UIDriver

ROOT = Path(__file__).resolve().parents[1]
START = "taskbar/start"
SEARCH = "start_menu/search/search_input"


def wait_for(check, message, timeout=15):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        result = check()
        if result:
            return result
        time.sleep(.03)
    raise AssertionError(message)


def run():
    with tempfile.TemporaryDirectory(prefix="rediwm-start-test-") as directory:
        tmp = Path(directory)
        process, log = spawn_compositor(tmp)
        try:
            with IPCClient(socket_path=tmp, timeout=15) as client:
                client.wait_for("catalog_published", timeout_ms=10000)
                client.wait_for("wallpaper_presented", timeout_ms=10000)

                ui = UIDriver(client)

                def click():
                    ui.panel_click("taskbar", START)

                def key(code):
                    client.key_down_up(code)

                def capture_now(name):
                    path = tmp / (name + ".png")
                    client.screenshot(path=str(path))
                    wait_for(path.exists, f"{name} screenshot was not written")
                    with Image.open(path) as image:
                        return image.convert("RGB").crop((20, 60, 580, 600))

                def panel_stats():
                    res = client.action('get_panel_stats')
                    return res.get("PanelStats", res)

                closed = capture_now("closed")
                start = time.monotonic()
                click()
                client.wait_for("menu_opened", timeout_ms=5000)
                elapsed = time.monotonic() - start
                assert elapsed < 2, f"Start blocked input for {elapsed:.2f}s"
                opened = capture_now("opened")
                assert ImageChops.difference(closed, opened).getbbox(), "menu did not appear"

                # Milestone 1 inspection checks
                widget_tree = client.get_widget_tree("start_menu")
                assert widget_tree.get("panel") == "start_menu", widget_tree
                assert len(widget_tree.get("widgets", [])) > 0, "no widgets in start_menu"

                def viewport():
                    return next(w for w in client.get_widget_tree("start_menu")["widgets"] if w["role"] == "scroll_container")

                area = viewport()["global_box"]
                assert viewport()["content_size"] > area["height"]
                bar_x = area["x"] + area["width"] - 7
                bar_y = area["y"] + 8
                outside_x = area["x"] + area["width"] + 100
                client.move_cursor(bar_x, bar_y)
                client.pointer_button(272, True)
                client.move_cursor(outside_x, bar_y + 30)
                first_offset = viewport()["scroll_offset"]
                assert first_offset > 0, "scrollbar stopped outside the Start menu"
                client.move_cursor(outside_x, bar_y + 60)
                assert viewport()["scroll_offset"] > first_offset
                client.pointer_button(272, False)
                released_offset = viewport()["scroll_offset"]
                client.move_cursor(bar_x, bar_y + 90)
                assert viewport()["scroll_offset"] == released_offset, "scrollbar kept dragging after release"

                # Timer repeats must retain the original keyboard text after
                # the key event's temporary UTF-8 buffer has been reused.
                client.key(33, True)  # Hold 'f' across several repeat ticks.
                time.sleep(0.7)
                client.key(33, False)
                repeated = client.get_shell_state()["start_menu"]["search_text"]
                assert len(repeated) >= 3 and set(repeated) == {"f"}, repr(repeated)
                time.sleep(0.15)
                assert client.get_shell_state()["start_menu"]["search_text"] == repeated, "release did not stop repeat"
                for _ in repeated:
                    key(14)

                # The menu is sized to the output, so aim at its center (the result list).
                menu = client.get_shell_state()["start_menu"]["box"]
                center = (menu["x"] + menu["width"] // 2, menu["y"] + menu["height"] // 2)
                hit = client.hit_test(*center)
                assert hit.get("target_type") in ("panel", "widget", "window", "start_menu"), hit

                key(30)  # Search for 'a', rebuilding and laying out the tree.
                client.wait_for_frame(timeout_ms=2000)
                searched = capture_now("searched")
                assert ImageChops.difference(opened, searched).getbbox(), "search did not repaint"
                assert ImageChops.difference(closed, searched).getbbox(), "search lost the panel"

                key(108)  # Move selection down.
                client.wait_for_frame(timeout_ms=2000)
                selected = capture_now("selected")
                assert ImageChops.difference(searched, selected).getbbox(), "selection did not repaint"

                key(14)  # Clear search, then scroll to load a different set of icons.
                client.move_cursor(*center)
                client.wait_for_frame(timeout_ms=2000)
                hovered = capture_now("hovered")
                client.scroll(0, 180)
                client.wait_for_frame(timeout_ms=2000)
                scrolled = capture_now("scrolled")
                assert ImageChops.difference(hovered, scrolled).getbbox(), "scroll did not repaint"

                # Fast scrolling and query changes must not crash or pile up
                # unbounded speculative icon-prefetch work (icon_service.zig
                # steps 5/6: scroll-direction prefetch + stale-interest
                # cancellation, driven from StartMenu.prefetchAhead).
                client.action("reset_performance_stats")
                for _ in range(4):
                    client.scroll(0, 180)
                    client.scroll(0, -180)
                key(30)  # 'a'
                key(14)  # backspace, clears the query
                key(30)
                client.wait_for_frame(timeout_ms=2000)
                fast_stats = client.get_perf()
                assert fast_stats.get("icon_queue_depth_max", 0) < 200, fast_stats
                fast_repainted = capture_now("after-fast-scroll-query")
                assert fast_repainted is not None  # still renders; did not hang or crash

                key(1)  # Escape clears the search first...
                client.wait_for_frame(timeout_ms=2000)
                assert client.get_shell_state()["start_menu"]["search_text"] is None, "Escape did not clear the search"
                assert client.get_shell_state()["start_menu"]["state"] == "open", "Escape closed over a search"
                key(1)  # ...and closes the menu once there is none.
                client.wait_for("menu_closed", timeout_ms=5000)
                dismissed = capture_now("dismissed")
                assert ImageChops.difference(closed, dismissed).getbbox() is None, "Escape did not close menu"

                click()
                client.wait_for("menu_opened", timeout_ms=5000)
                reopened = capture_now("reopened")
                assert ImageChops.difference(closed, reopened).getbbox(), "menu did not reopen"
                print(f"Start menu open/search/selection/scroll/close/reopen passed; cold open {elapsed:.3f}s")

                # Leave the pointer off the panel so hover does not invalidate it.
                ui.panel_hover("taskbar", START)
                key(1)
                client.wait_for("menu_closed", timeout_ms=5000)

                client.action('reset_panel_stats')
                client.action('set_anim_time', {"ms": 0})
                client.action('open_start_menu')
                assert panel_stats()["paints"] == 1, panel_stats()
                client.action('set_anim_time', {"ms": 110})
                mid = capture_now("anim-mid")
                assert panel_stats()["paints"] == 1, "opening animation repainted content"
                client.action('set_anim_time', {"ms": 220})
                open_frame = capture_now("anim-open")
                assert ImageChops.difference(mid, open_frame).getbbox(), "mid-open matched fully open"
                assert panel_stats()["paints"] == 1, panel_stats()

                client.action('set_anim_time', {"ms": 80})
                capture_now("anim-content-before")
                key(30)
                capture_now("anim-content-after")
                assert panel_stats()["paints"] == 2, "search during animation did not paint"

                # The caret glides to the typed character's offset over
                # caret_motion_ms; land it before the panel-reuse assertions
                # below so they are counting slide frames, not caret frames.
                client.action('set_anim_time', {"ms": 220})
                capture_now("anim-caret-settled")
                assert panel_stats()["paints"] == 3, panel_stats()

                # Escape would clear the search first; close directly instead.
                client.close_panel("start_menu")
                client.action('set_anim_time', {"ms": 250})
                closing = capture_now("anim-closing")
                assert panel_stats()["paints"] == 3, "closing animation repainted content"
                client.action('open_start_menu')  # reverse the in-flight close
                client.action('set_anim_time', {"ms": 400})
                reversed_open = capture_now("anim-reversed")
                assert ImageChops.difference(closing, reversed_open).getbbox(), "reopen did not reverse the close"
                assert panel_stats()["paints"] == 3, "reversed close/open repainted content"

                client.action('set_anim_time', {"ms": 580})  # settle the reversed open
                client.close_panel("start_menu")  # the search is still there
                client.action('set_anim_time', {"ms": 800})
                capture_now("anim-closed")
                # Still three: closing the menu, and a closing panel
                # does not blink, so the caret adds no repaint here.
                assert panel_stats()["paints"] == 3, panel_stats()

                client.action('set_anim_time', {"ms": None})

                client.action('reset_panel_stats')
                client.open_control_center()
                client.wait_for("control_center_opened", timeout_ms=5000)
                # Backlight discovery is asynchronous content, independent of
                # the slide. Settle it before checking presentation-only close.
                wait_for(lambda: not any(w["label"] == "Checking backlight…"
                                        for w in client.get_widget_tree("control_center")["widgets"]),
                         "backlight discovery did not finish")
                cc_stats = panel_stats()
                assert cc_stats["paints"] in (1, 2), cc_stats
                client.close_panel("control_center")
                client.wait_for("control_center_closed", timeout_ms=5000)
                assert panel_stats()["paints"] == cc_stats["paints"], "control center close repainted content"

                print(f"Panel reuse: start/control open+close without extra paints; "
                      f"alloc={cc_stats['allocated_bytes']} reuse={cc_stats['reused_bytes']}")
        except Exception:
            print((tmp / "compositor.log").read_text())
            raise
        finally:
            log.close()
            stop_process(process)

    with tempfile.TemporaryDirectory(prefix="rediwm-start-scale-") as directory:
        tmp = Path(directory)
        # The light around the focused search field repaints the panel for as
        # long as the menu is open. Turn it off to count only the paints that
        # opening and closing cause.
        process, log = spawn_compositor(tmp, scale="1.5", outputs="2",
                                        config_content="[compositor]\ntext_field_focus_trace = false\n")
        try:
            with IPCClient(socket_path=tmp, timeout=15) as client:
                client.wait_for("catalog_published", timeout_ms=10000)
                client.wait_for("wallpaper_presented", timeout_ms=10000)
                outputs = client.get_outputs()
                assert len(outputs) == 2, outputs

                # First open on a fresh compositor is a cold icon cache: rows
                # may show the fallback tile and repaint again as each icon's
                # background decode completes (icon_service.zig). Warm it up
                # once, unmeasured, so the assertions below check steady-state
                # panel reuse rather than progressive icon arrival.
                client.open_start_menu()
                client.wait_for("menu_opened", timeout_ms=5000)
                time.sleep(0.3)  # let background icon decode settle
                client.key_down_up(1)
                client.wait_for("menu_closed", timeout_ms=5000)
                time.sleep(0.1)

                # Sample the slide at fixed times, before a caret blink can
                # invalidate the content on a slow multi-output frame.
                client.action('reset_panel_stats')
                client.action('set_anim_time', {"ms": 0})
                client.open_start_menu()
                client.action('set_anim_time', {"ms": 220})
                client.wait_for("menu_opened", timeout_ms=5000)
                stats = panel_stats()
                assert stats["paints"] == 1, stats
                client.key_down_up(1)
                client.action('set_anim_time', {"ms": 480})
                client.action('set_anim_time', {"ms": None})
                client.wait_for("menu_closed", timeout_ms=5000)
                stats2 = panel_stats()
                assert stats2["paints"] == 1
                print(f"Panel reuse at scale 1.5 on {len(outputs)} outputs: paints={stats['paints']}")
        except Exception:
            print((tmp / "compositor.log").read_text())
            raise
        finally:
            log.close()
            stop_process(process)


def run_super_tap():
    """A standalone Super tap toggles Start; other input cancels the tap."""
    with tempfile.TemporaryDirectory(prefix="rediwm-super-tap-") as directory:
        tmp = Path(directory)
        process, log = spawn_compositor(tmp)
        try:
            with IPCClient(socket_path=tmp, timeout=15) as client:
                client.wait_for("catalog_published", timeout_ms=10000)
                client.wait_for("wallpaper_presented", timeout_ms=10000)

                def menu_state():
                    menu = client.get_shell_state()["start_menu"]
                    return menu["state"] if menu is not None else "closed"

                def tap_super(code):
                    client.key(code, True)
                    client.key(code, False)

                def assert_canceled(label, cancel):
                    assert menu_state() == "closed", menu_state()
                    client.key(125, True)
                    cancel()
                    client.key(125, False)
                    time.sleep(0.1)
                    assert menu_state() == "closed", (
                        f"{label} did not cancel the pending Super tap: {menu_state()}"
                    )

                # Both physical Super keys independently toggle Start.
                for code in (125, 126):
                    tap_super(code)
                    client.wait_for("menu_opened", timeout_ms=5000)
                    tap_super(code)
                    client.wait_for("menu_closed", timeout_ms=5000)

                # A Super chord is a modifier combination, not a standalone tap.
                assert_canceled("Super+A", lambda: (
                    client.key(30, True),
                    client.key(30, False),
                ))

                # A physical pointer click invalidates the pending tap.
                out = next(out for out in client.get_outputs() if out["enabled"])
                client.move_cursor(out["x"] + out["logical_width"] // 2,
                                   out["y"] + out["logical_height"] // 2)

                def click():
                    client.pointer_button(272, True)
                    client.pointer_button(272, False)

                assert_canceled("mouse click", click)

                # Wheel input also invalidates the pending tap.
                assert_canceled("scroll", lambda: client.scroll(0, 40))

                # Gesture begin events must cancel before gesture policy
                # decides whether to consume or forward the gesture.
                def pinch():
                    client.action("pinch", {"phase": "begin", "fingers": 2})
                    client.action("pinch", {"phase": "end"})

                assert_canceled("pinch", pinch)

                def swipe():
                    client.action("swipe", {"phase": "begin", "fingers": 3})
                    client.action("swipe", {"phase": "end"})

                assert_canceled("swipe", swipe)

                def hold():
                    client.action("hold", {"phase": "begin", "fingers": 2})
                    client.action("hold", {"phase": "end"})

                assert_canceled("hold", hold)

                # Pointer movement over the taskbar must cancel even though
                # this location inhibits starting a camera pan.
                bar = UIDriver(client).panel_target("taskbar", "taskbar")["global_box"]
                start = (bar["x"] + bar["width"] * 2 // 5, bar["y"] + bar["height"] // 2)
                finish = (bar["x"] + bar["width"] * 3 // 5, bar["y"] + bar["height"] // 2)
                for point in (start, finish):
                    hit = client.hit_test(*point)
                    assert hit["target_type"] == "taskbar", (point, hit)
                client.move_cursor(*start)
                assert_canceled("pointer movement over taskbar",
                                lambda: client.move_cursor(*finish))

                # A modal power menu retains keyboard ownership.
                client.action("open_power_menu")
                wait_for(
                    lambda: client.get_shell_state()["power_menu"] is not None,
                    "power menu did not open",
                )
                tap_super(125)
                time.sleep(0.1)
                assert menu_state() == "closed", "Super opened Start over the power menu"
                assert client.get_shell_state()["power_menu"] is not None, (
                    "Super unexpectedly dismissed the power menu"
                )
                client.action("close_panel", {"panel": "power_menu"})

                print(
                    "PASS: left/right Super tap, toggle, chord, "
                    "mouse, taskbar motion, scroll, pinch, swipe, hold "
                    "and modal ownership"
                )
        except Exception:
            print((tmp / "compositor.log").read_text())
            raise
        finally:
            log.close()
            stop_process(process)


def run_reopen():
    """Reopening a start menu mid-close must keep it reachable.

    `closeStartMenu` drops `input.open_start_menu` so that keys typed during
    the close slide reach the window underneath. Reopening therefore has to put
    it back, and for a while nothing did: both the start button and the
    `OpenStartMenu` action called `StartMenu.reopen` directly, which reverses
    the slide and nothing else. The menu came back on screen and no keystroke
    could reach it — including the Escape that would have closed it again.
    """
    with tempfile.TemporaryDirectory(prefix="rediwm-start-reopen-") as directory:
        tmp = Path(directory)
        process, log = spawn_compositor(tmp)
        try:
            with IPCClient(socket_path=tmp, timeout=15) as client:
                client.wait_for("catalog_published", timeout_ms=10000)
                client.wait_for("wallpaper_presented", timeout_ms=10000)

                ui = UIDriver(client)

                def start_click():
                    ui.panel_click("taskbar", START)

                def menu():
                    return client.get_shell_state()["start_menu"]

                # Both ways in have to work: the taskbar button
                # (`toggleStartMenu`) and the IPC action.
                for label, reopen in (("start button", start_click),
                                      ("OpenStartMenu", lambda: client.action('open_start_menu'))):
                    client.action('set_anim_time', {"ms": 0})
                    start_click()
                    client.action('set_anim_time', {"ms": 400})
                    client.wait_for("menu_opened", timeout_ms=5000)
                    client.type_text("a")
                    assert menu()["search_text"] == "a", menu()

                    client.close_panel("start_menu")  # starts the close (Escape would clear "a")
                    client.action('set_anim_time', {"ms": 450})  # mid-slide
                    client.wait_for_frame(timeout_ms=2000)
                    assert menu()["state"] == "closing", menu()

                    reopen()
                    client.action('set_anim_time', {"ms": 850})
                    client.wait_for("menu_opened", timeout_ms=5000)
                    client.type_text("b")
                    assert menu()["search_text"] == "ab", (
                        f"keyboard did not reach the menu reopened by {label}: {menu()}"
                    )

                    client.close_panel("start_menu")
                    client.action('set_anim_time', {"ms": 1250})
                    client.wait_for("menu_closed", timeout_ms=5000)
                    client.action('set_anim_time', {"ms": None})
                print("Start menu reopened mid-close stays reachable from both the button and IPC")
        except Exception:
            print((tmp / "compositor.log").read_text())
            raise
        finally:
            log.close()
            stop_process(process)


# Keycodes for the chords the selection tests drive.
KEY = {"super": 125, "a": 30, "c": 46, "v": 47, "x": 45, "backspace": 14,
       "ctrl": 29, "shift": 42, "left": 105, "right": 106, "home": 102, "end": 107}


# Where the search field's text runs inside its frame (ui/widgets/field.zig,
# size md: 12px inset, 16px search icon, 20px gap; 12px inset on the right).
FIELD_TEXT_LEFT = 48
FIELD_TEXT_RIGHT = 12


def caret_field_box(client):
    """Screen-space box of the text area inside the start menu's search field."""
    widget = UIDriver(client).panel_target("start_menu", SEARCH)
    assert widget["role"] == "text_input", widget
    box = widget["global_box"]
    width = box["width"] - FIELD_TEXT_LEFT - FIELD_TEXT_RIGHT
    assert width > 0, box
    return box["x"] + FIELD_TEXT_LEFT, box["y"], width, box["height"]


def run_selection():
    """Text selection, Ctrl+A/C/X/V and mouse selection in the search field.

    Copy and paste are checked against the *real* seat clipboard using
    `wl-copy`/`wl-paste` as ordinary Wayland clients, because that is the only
    thing that proves the compositor's own `wlr_data_source` is visible outside
    it. Those are skipped, with a note, when the tools are not installed.
    """
    with tempfile.TemporaryDirectory(prefix="rediwm-selection-test-") as directory:
        tmp = Path(directory)
        # An opaque selection in a color nothing else in the field uses, so a
        # highlighted pixel is unambiguous. Also proves the [theme] keys parse.
        config = "\n".join(["[theme]",
                            'selection = "rgba(0,255,0,1)"',
                            'selection_fg = "rgba(0,0,0,1)"',
                            ""])
        process, log = spawn_compositor(tmp, config_content=config)
        try:
            with IPCClient(socket_path=tmp, timeout=15) as client:
                client.wait_for("catalog_published", timeout_ms=10000)
                client.wait_for("wallpaper_presented", timeout_ms=10000)

                def chord(code, *mods):
                    for mod in mods:
                        client.key(KEY[mod], True)
                    client.key(code, True)
                    client.key(code, False)
                    for mod in reversed(mods):
                        client.key(KEY[mod], False)
                    time.sleep(.08)

                def query():
                    # An empty query serializes as null, not "".
                    return client.get_shell_state()["start_menu"]["search_text"] or ""

                UIDriver(client).panel_click("taskbar", START)
                client.wait_for_panel_settled("start_menu")

                client.type_text("hello world")
                assert query() == "hello world", query()

                # The caret used to teleport to the end of the query on every
                # keystroke, because buildTree hard-coded it there; typing
                # after Home is what catches that.
                chord(KEY["home"])
                client.type_text("X")
                assert query() == "Xhello world", f"caret did not stay where it was put: {query()!r}"

                # Ctrl+A then a character replaces the whole value.
                chord(KEY["a"], "ctrl")
                client.type_text("Z")
                assert query() == "Z", f"Ctrl+A did not select all: {query()!r}"

                # Shift+arrow builds a selection that Backspace then deletes
                # whole, rather than one character.
                client.type_text("abcdef")
                for _ in range(3):
                    chord(KEY["left"], "shift")
                chord(KEY["backspace"])
                assert query() == "Zabc", f"shift-selection was not deleted as a unit: {query()!r}"

                # The highlight has to actually be drawn.
                chord(KEY["a"], "ctrl")
                client.wait_for_frame(timeout_ms=2000)
                client.wait_for_frame(timeout_ms=2000)
                x, y, w, h = caret_field_box(client)
                res = client.action('sample_pixels', {"x": x, "y": y + h // 2, "width": w, "height": 1})
                pixels = res.get("SamplePixels", res)["pixels"]
                highlighted = [i for i, p in enumerate(pixels) if (p & 0xFFFFFF) == 0x00FF00]
                assert highlighted, "selecting everything drew no highlight"
                assert min(highlighted) < 20, f"highlight does not start at the text: {min(highlighted)}"

                # Text selection is a geometry check within the current field.
                text_x, y, _, h = caret_field_box(client)
                client.move_cursor(text_x, y + h // 2)
                client.pointer_button(272, True)
                for step in range(0, 26, 5):
                    client.move_cursor(text_x + step, y + h // 2)
                client.pointer_button(272, False)
                time.sleep(.15)
                dragged = client.get_widget_tree("start_menu")  # forces a round trip
                assert dragged is not None
                chord(KEY["c"], "ctrl")
                time.sleep(.2)

                display = next(p.name for p in tmp.glob("wayland-*") if not p.name.endswith(".lock"))
                env = dict(os.environ, WAYLAND_DISPLAY=display, XDG_RUNTIME_DIR=str(tmp))
                try:
                    dragged_text = subprocess.run(["wl-paste", "-n"], env=env,
                                                  capture_output=True, timeout=5).stdout.decode()
                except (FileNotFoundError, subprocess.TimeoutExpired):
                    print("Selection: wl-clipboard not installed; clipboard round trip skipped")
                    return
                assert dragged_text and "Zabc".startswith(dragged_text), (
                    f"mouse drag did not select a prefix of the value: {dragged_text!r}"
                )

                # Ctrl+A, Ctrl+C: the compositor's own data source has to be
                # readable by a real client.
                chord(KEY["a"], "ctrl")
                chord(KEY["c"], "ctrl")
                time.sleep(.2)
                copied = subprocess.run(["wl-paste", "-n"], env=env,
                                        capture_output=True, timeout=5).stdout.decode()
                assert copied == "Zabc", f"Ctrl+C did not reach the seat clipboard: {copied!r}"

                # Ctrl+X removes the text and leaves it on the clipboard.
                chord(KEY["a"], "ctrl")
                chord(KEY["x"], "ctrl")
                time.sleep(.2)
                assert query() == "", f"Ctrl+X did not cut: {query()!r}"
                cut = subprocess.run(["wl-paste", "-n"], env=env,
                                     capture_output=True, timeout=5).stdout.decode()
                assert cut == "Zabc", f"Ctrl+X did not reach the seat clipboard: {cut!r}"

                # And Ctrl+V reads someone else's clipboard back in. The read
                # is asynchronous — the text comes down a pipe on the event
                # loop — so it lands a frame or two after the keystroke.
                # With history off by default, an unmarked one-shot offer
                # must still be available for the user's first paste.
                subprocess.run(["wl-copy", "--paste-once", "PASTED"], env=env, timeout=5)
                time.sleep(.3)
                chord(KEY["v"], "ctrl")
                wait_for(lambda: query() == "PASTED", f"Ctrl+V never arrived (query is {query()!r})", timeout=5)
                print("Selection: Ctrl+A/C/X/V against the real seat clipboard, "
                      "shift-selection, drag-select and the highlight all passed")
                (tmp / "rediwm-config.toml").write_text(config + "[compositor]\nclipboard_history = true\n")
                client.reload_config()
                check_clipboard_history(client, tmp, env, chord)
        except Exception:
            print((tmp / "compositor.log").read_text())
            raise
        finally:
            log.close()
            stop_process(process)


def check_clipboard_history(client, tmp, env, chord):
    """Use real seat transfers, including an editor that must receive the paste."""
    from io import BytesIO

    def publish(data, mime="text/plain", *flags):
        subprocess.run(["wl-copy", "--type", mime, *flags], env=env, input=data, check=True, timeout=5)
        time.sleep(.12)

    def read(mime="text/plain"):
        return subprocess.check_output(["wl-paste", "--no-newline", "--type", mime], env=env, timeout=5)

    def picker():
        chord(KEY["v"], "super")
        client.wait_for("menu_opened", timeout_ms=5000)

    def close():
        chord(1)
        client.wait_for("menu_closed", timeout_ms=5000)

    # Replace an open Start search. Neither the search query nor any of the
    # clipboard rows should be readable through the Start inspection APIs.
    original = "First line — 雪\nSecond line\n".encode()
    publish(original)
    publish(b"Second copy")
    picker()
    client.type_text("first")
    assert client.get_shell_state()["start_menu"]["search_text"] is None
    try:
        client.get_widget_tree("start_menu")
    except IPCError as err:
        assert "PanelNotOpen" in str(err), err
    else:
        raise AssertionError("clipboard text exposed in Start's widget tree")
    chord(25, "ctrl")  # Pin the filtered item.
    close()
    publish(b"Next item")
    picker()
    chord(KEY["c"], "ctrl")
    assert read() == original, "pin did not stay first"
    chord(111)  # Delete removes the pin, without clearing the current clipboard.
    assert read() == original
    chord(KEY["c"], "ctrl")
    assert read() == b"Next item"
    close()

    # History must not consume a sensitive one-shot offer or a PRIMARY copy.
    publish(b"keep private", "text/plain", "--sensitive", "--paste-once")
    assert read() == b"keep private"
    publish(b"primary", "text/plain", "--primary")
    picker()
    chord(KEY["c"], "ctrl")
    assert read() == b"Next item"
    close()

    png = BytesIO()
    Image.effect_noise((512, 384), 64).save(png, format="PNG")
    publish(png.getvalue(), "image/png")
    publish(b"cut\nfile:///tmp/example%20file\n", "x-special/gnome-copied-files")
    publish(b"Another copy")
    picker()
    chord(108)  # Down to the URI list.
    chord(KEY["c"], "ctrl")
    assert read("x-special/gnome-copied-files") == b"copy\nfile:///tmp/example%20file\n"
    client.type_text("image")
    chord(KEY["c"], "ctrl")
    assert read("image/png") == png.getvalue()
    close()

    path = tmp / "history.txt"
    path.write_bytes(b"")
    app_env = dict(env, HOME=str(tmp), XDG_DATA_HOME=str(tmp / "data"), XDG_STATE_HOME=str(tmp / "state"),
                   XDG_CONFIG_HOME=str(tmp / "config"), XDG_CACHE_HOME=str(tmp / "cache"), DBUS_SESSION_BUS_ADDRESS="")
    editor = subprocess.Popen([ROOT / "zig-out/bin/rediwm-editor", path], env=app_env)
    try:
        window = wait_for(lambda: next((w for w in client.get_windows() if w["app_id"] == "rediwm-editor"), None), "editor")
        client.focus_window(window["id"])
        picker()
        client.type_text("second copy")
        chord(28)  # Enter must paste into the app, without another Ctrl+V.
        client.wait_for("menu_closed", timeout_ms=5000)
        wait_for(lambda: any(w["title"].startswith("* history.txt") for w in client.get_windows()), "history paste")
        chord(31, "ctrl")
        wait_for(lambda: path.read_bytes() == b"Second copy", "wrong editor contents")
    finally:
        stop_process(editor)
    # Disabling collection must close the picker and leave the next offer alone.
    picker()
    (tmp / "rediwm-config.toml").write_text("[compositor]\nclipboard_history = false\n")
    client.reload_config()
    client.wait_for("menu_closed", timeout_ms=5000)
    publish(b"after opt-out", "text/plain", "--paste-once")
    assert read() == b"after opt-out"
    print("Clipboard history: privacy, search, pins, deletion, files, PNG and editor paste passed")


def run_highlight_reload():
    """Disabling animations settles a selection glide that is already running."""
    with tempfile.TemporaryDirectory(prefix="rediwm-start-highlight-") as directory:
        tmp = Path(directory)
        applications = tmp / "data" / "applications"
        applications.mkdir(parents=True)
        for name in ("Alpha", "Beta"):
            (applications / (name + ".desktop")).write_text(
                "[Desktop Entry]\nType=Application\nName=Highlight " + name + "\nExec=true\n")
        process, log = spawn_compositor(tmp, env_extra={"XDG_DATA_HOME": str(tmp / "data"), "DBUS_SESSION_BUS_ADDRESS": ""})
        try:
            with IPCClient(tmp) as client:
                client.wait_for("catalog_published", timeout_ms=10000)
                client.open_start_menu()
                client.wait_for("menu_opened", timeout_ms=5000)
                client.type_text("Highlight")
                client.action('set_anim_time', {"ms": 10000})
                client.wait_for_frame()
                client.key_down_up(108)
                def selection():
                    return next((a for a in client.action('get_animations') if a["site"] == "start_menu.selection"), None)
                moving = selection()
                assert moving and not moving["settled"] and moving["target"] == 1, moving
                (tmp / "rediwm-config.toml").write_text("[animations]\nenabled = false\n")
                client.reload_config()
                client.wait_for_frame()
                settled = selection()
                assert settled is None or (settled["settled"] and settled["value"] == 1), settled
                print("Selection highlight settles when animations are disabled during its glide")
        finally:
            stop_process(process)
            log.close()


def check_result_text(client, tmp, scale, descriptions):
    # The long entry starts with the same words, then enough spaces that
    # its ellipsis is well outside the crop. Both searches put the label
    # in the same selected row, so their first words must paint identically.
    masks = []
    client.type_text("Launcher App ")
    for number, description in enumerate(descriptions):
        client.type_text(str(number))
        client.wait_for_frame()
        widgets = client.get_widget_tree("start_menu")["widgets"]
        label = next(w for w in widgets if w.get("label") == description)
        column = widgets[label["parent_index"]]["global_box"]
        if number == 1:
            assert label["global_box"]["width"] <= column["width"], "description overlaps the row controls"
            assert label["text_width"] > column["width"], "fixture should overflow"
        box = label["global_box"]
        path = tmp / f"result-{number}.png"
        path.unlink(missing_ok=True)
        client.screenshot(path=str(path))
        with Image.open(path) as image:
            crop = (box["x"], box["y"], box["x"] + 130, box["y"] + box["height"])
            mask = image.crop(tuple(round(v * float(scale)) for v in crop)).convert("L").point(lambda v: 255 if v > 120 else 0)
        assert mask.getbbox(), "no description ink in screenshot"
        masks.append(mask)
        client.key_down_up(14)
    assert masks[0].size == masks[1].size
    assert ImageChops.difference(*masks).getbbox() is None, "a fitting description lost its ending"
    client.key(29, True)
    client.key_down_up(30)  # Ctrl+A
    client.key(29, False)
    client.key_down_up(14)


def hover_button(client, out, label, button):
    """Hovers the list row showing `label` and returns its `button`."""
    widgets = client.get_widget_tree("start_menu")["widgets"]
    text = next(w for w in widgets if w["role"] == "text" and w["label"] == label)
    row = widgets[text["parent_index"]]
    while row["role"] != "row":
        row = widgets[row["parent_index"]]
    box = row["global_box"]
    x, y = box["x"] + box["width"] // 2, box["y"] + box["height"] // 2
    if out is None:
        client.move_cursor(x, y)
    else:
        client.move_cursor(x - out["x"], y - out["y"], output=out["name"])
    return wait_for(lambda: next((w for w in client.get_widget_tree("start_menu")["widgets"] if w.get("label") == button), None),
                    f"no {button} button on hover")


def run_launcher():
    """Centered keyboard launcher: placement, shared theme, pin/history and launch."""
    for scale in ("1", "1.5"):
        with tempfile.TemporaryDirectory(prefix="rediwm-launcher-") as directory:
            tmp = Path(directory)
            apps = tmp / "data" / "applications"
            apps.mkdir(parents=True)
            short_description = "Software Center"
            descriptions = (short_description, short_description + " " * 48 + "Configuration editor for dconf. " * 30 + "End")
            for number in range(8):
                description = descriptions[number] if number < len(descriptions) else f"Launcher fixture {number}"
                (apps / f"launcher-{number}.desktop").write_text(
                    "[Desktop Entry]\nType=Application\n"
                    f"Name=Launcher App {number}\nComment={description}\n"
                    f"Exec=/usr/bin/touch {tmp}/launched-{number}\nIcon=system-file-manager\n")
            env = {"XDG_DATA_HOME": str(tmp / "data"), "XDG_DATA_DIRS": str(tmp / "empty"), "XDG_CACHE_HOME": str(tmp / "cache"),
                   "DBUS_SESSION_BUS_ADDRESS": "", "REDIWM_FILES_DEVICES": "0"}
            # This fixture samples an exact theme color, not its blend
            # with the wallpaper. Projection/materials have separate tests.
            config = '[compositor]\nstart_projection = false\n'
            if scale == "1.5":
                config += 'desktop_mode = "tiling"\n'
            config += '[animations]\nenabled = false\n[theme]\nstart_menu_bg = "#102030"\n'
            process, log = spawn_compositor(tmp, scale=scale, outputs="2", config_content=config, env_extra=env)
            try:
                with IPCClient(tmp) as client:
                    client.wait_for("catalog_published", timeout_ms=10000)
                    outputs = client.get_outputs()
                    out = outputs[-1]
                    client.move_cursor(50, 50, output=out["name"])

                    def toggle():
                        client.key(125, True)
                        client.key_down_up(57)
                        client.key(125, False)

                    def menu():
                        return client.get_shell_state(output=out["name"])["start_menu"]

                    def widgets():
                        return client.get_widget_tree("start_menu")["widgets"]

                    def click(widget):
                        box = widget["global_box"]
                        client.move_cursor(box["x"] + box["width"] // 2 - out["x"], box["y"] + box["height"] // 2 - out["y"], output=out["name"])
                        client.pointer_button(272, True)
                        client.pointer_button(272, False)

                    # Open the taskbar Start menu, then replace it with
                    # Launcher through the actual CLI on the cursor's output.
                    client.open_start_menu()
                    client.wait_for("menu_opened", timeout_ms=5000)
                    subprocess.run([str(ROOT / "zig-out/bin/rediwm-msg"),
                                    "--socket", str(client.socket_path), "open-launcher"], check=True)
                    client.wait_for("menu_opened", timeout_ms=5000)
                    panel = menu()["box"]
                    # A second open must not act like the keyboard toggle.
                    client.action("open_launcher")
                    client.wait_for("menu_opened", timeout_ms=5000)
                    assert menu()["box"] == panel
                    assert abs(2 * panel["x"] + panel["width"] - (2 * out["x"] + out["logical_width"])) <= 1, (panel, out)
                    assert abs(2 * panel["y"] + panel["height"] - (2 * out["y"] + out["logical_height"])) <= 1, (panel, out)
                    assert panel["width"] <= out["logical_width"] and panel["height"] <= out["logical_height"], (panel, out)
                    if scale == "1":
                        # Nothing launched yet: All, two apps to a line. Right then Enter launches app 1.
                        assert any(w.get("name") == "row_pair" for w in widgets()), widgets()
                        client.key_down_up(106)
                        client.key_down_up(28)
                        client.wait_for("menu_closed", timeout_ms=5000)
                        wait_for(lambda: (tmp / "launched-1").exists(), "keyboard launch from All failed")
                        toggle()
                        client.wait_for("menu_opened", timeout_ms=5000)
                        # Now it has a recent app: Pinned & Recent, Tab named beside it.
                        assert any(w.get("name") == "app_tile" for w in widgets()), widgets()
                        assert any(w.get("label") == "Tab" for w in widgets())

                    client.type_text("Launcher App 3")
                    assert menu()["search_text"] == "Launcher App 3"
                    assert not any(w.get("name") == "app_tile" for w in widgets())
                    click(hover_button(client, out, "Launcher App 3", "Pin"))
                    state = tmp / "state" / "rediwm" / "launcher"
                    wait_for(lambda: state.is_file() and "P\tlauncher-3.desktop" in state.read_text(),
                             "Launcher did not persist the pin")
                    assert menu()["search_text"] == "Launcher App 3", "pinning lost search"
                    # A broad query selects the matching pin ahead of App 0.
                    client.key_down_up(14)
                    assert menu()["search_text"] == "Launcher App "
                    client.key_down_up(28)
                    client.wait_for("menu_closed", timeout_ms=5000)
                    wait_for(lambda: (tmp / "launched-3").exists(), "selected app did not launch")
                    toggle()
                    client.wait_for("menu_opened", timeout_ms=5000)
                    # Reload colors and dimensions while open; geometry stays centered.
                    (tmp / "rediwm-config.toml").write_text(config.replace('#102030', '#304050') + 'start_menu_width = 600\n')
                    client.reload_config()
                    client.wait_for_frame()
                    panel = menu()["box"]
                    assert panel["width"] == min(600, out["logical_width"] - 40), panel
                    assert abs(2 * panel["x"] + panel["width"] - (2 * out["x"] + out["logical_width"])) <= 1
                    client.wait_for_frame(output=out["name"])
                    sampled = client.action("sample_pixels", {"x": round((panel["x"] + panel["width"] // 2 - out["x"]) * float(scale)),
                        "y": round((panel["y"] + 10 - out["y"]) * float(scale)), "width": 1, "height": 1, "output": out["name"]})
                    assert sampled.get("SamplePixels", sampled)["pixels"][0] & 0xFFFFFF == 0x304050, (sampled, panel, out)
                    if os.environ.get("REDIWM_LAUNCHER_PREVIEW") and scale == "1":
                        Path(os.environ["REDIWM_LAUNCHER_PREVIEW"]).unlink(missing_ok=True)
                        client.screenshot(path=os.environ["REDIWM_LAUNCHER_PREVIEW"], output=out["name"])
                    toggle()
                    client.wait_for("menu_closed", timeout_ms=5000)
                    toggle()
                    client.wait_for("menu_opened", timeout_ms=5000)
                    client.move_cursor(8, 8, output=out["name"])
                    client.pointer_button(272, True)
                    client.pointer_button(272, False)
                    client.wait_for("menu_closed", timeout_ms=5000)
                    toggle()
                    client.wait_for("menu_opened", timeout_ms=5000)
                    client.type_text("no-such-application")
                    assert any(w.get("label") == "No applications found" for w in widgets())
                    client.key_down_up(1)  # Escape clears the search...
                    assert menu()["search_text"] is None and menu()["state"] == "open", menu()
                    client.key_down_up(1)  # ...then closes the launcher.
                    client.wait_for("menu_closed", timeout_ms=5000)
                    print(f"Launcher at scale {scale}: centered on second output, search, pins, launch, theme reload and dismissal")
            except Exception:
                print((tmp / "compositor.log").read_text())
                raise
            finally:
                stop_process(process)
                log.close()
            # Pins and recents survive a completely new compositor/catalog.
            process, log = spawn_compositor(tmp, scale=scale, config_content=config, env_extra=env)
            try:
                with IPCClient(tmp) as client:
                    client.wait_for("catalog_published", timeout_ms=10000)
                    client.key(125, True)
                    client.key_down_up(57)
                    client.key(125, False)
                    client.wait_for("menu_opened", timeout_ms=5000)
                    check_result_text(client, tmp, scale, descriptions)
                    if scale == "1":
                        (tmp / "launched-3").unlink()
                        # Pinned first: the first tile is the saved pin.
                        card = next(w for w in client.get_widget_tree("start_menu")["widgets"] if w.get("name") == "app_tile")
                        box = card["global_box"]
                        client.move_cursor(box["x"] + box["width"] // 2, box["y"] + box["height"] // 2)
                        client.pointer_button(272, True)
                        client.pointer_button(272, False)
                        client.wait_for("menu_closed", timeout_ms=5000)
                        wait_for(lambda: (tmp / "launched-3").exists(), "saved pin did not remain first or card click failed")
                        client.key(125, True)
                        client.key_down_up(57)
                        client.key(125, False)
                        client.wait_for("menu_opened", timeout_ms=5000)
                    client.key_down_up(1)
                    client.wait_for("menu_closed", timeout_ms=5000)
                    (tmp / "launched-3").unlink(missing_ok=True)
                    client.open_start_menu()
                    client.wait_for("menu_opened", timeout_ms=5000)
                    check_result_text(client, tmp, scale, descriptions)
                    client.type_text("Launcher")
                    client.key_down_up(28)
                    client.wait_for("menu_closed", timeout_ms=5000)
                    wait_for(lambda: (tmp / "launched-3").exists(), "Start menu did not rank saved pin first")
                    client.key(125, True)
                    client.key_down_up(57)
                    client.key(125, False)
                    client.wait_for("menu_opened", timeout_ms=5000)
                    client.type_text("Launcher App 3")
                    pin = hover_button(client, None, "Launcher App 3", "Unpin")
                    box = pin["global_box"]
                    client.move_cursor(box["x"] + 10, box["y"] + 10)
                    client.pointer_button(272, True)
                    client.pointer_button(272, False)
                    history = tmp / "state" / "rediwm" / "launcher"
                    wait_for(lambda: "P\tlauncher-3.desktop" not in history.read_text(),
                             "Launcher did not persist the unpin")
            finally:
                stop_process(process)
                log.close()


def check_window_title_refresh(client, retitle):
    def widgets():
        return client.get_widget_tree("start_menu")["widgets"]

    def viewport():
        return next(w for w in widgets() if w["role"] == "scroll_container")

    def grab_thumb():
        box = viewport()["global_box"]
        assert viewport()["content_size"] > box["height"]
        x, y = box["x"] + box["width"] - 7, box["y"] + 8
        client.move_cursor(x, y)
        client.pointer_button(272, True)
        client.move_cursor(x, y + 20)
        assert viewport()["scroll_offset"] > 0
        client.wait_for_frame()
        return x, y

    def paints():
        result = client.action("get_panel_stats")
        return result.get("PanelStats", result)["paints"]

    def labels():
        return {w.get("label") for w in widgets() if w["role"] == "text"}

    # Pin the caret phase so the panel paint count measures title updates.
    client.action("set_anim_time", {"ms": 1000})
    client.open_start_menu()
    client.wait_for_panel_settled("start_menu")
    x, y = grab_thumb()
    held_offset = viewport()["scroll_offset"]
    before = paints()
    retitle("Fixture Spinner")
    assert paints() == before, "a hidden title repainted All apps"
    client.move_cursor(x, y + 40)
    assert viewport()["scroll_offset"] > held_offset, "retitling canceled the All apps scrollbar drag"
    client.pointer_button(272, False)

    client.type_text("fixture")
    assert "Fixture Spinner" in labels()
    x, y = grab_thumb()
    held_offset = viewport()["scroll_offset"]
    retitle("Fixture Renamed")
    assert "Fixture Spinner" in labels(), "a search result rebuilt during a scrollbar drag"
    client.move_cursor(x, y + 40)
    assert viewport()["scroll_offset"] > held_offset, "retitling canceled the search scrollbar drag"
    client.pointer_button(272, False)
    wait_for(lambda: "Fixture Renamed" in labels() and "Fixture Spinner" not in labels(),
             "the deferred title did not reach the search results on release")
    client.close_panel("start_menu")
    client.wait_for("menu_closed")
    client.action("set_anim_time", {"ms": None})
    retitle("Fixture A")
    print("Window title updates preserve Start scrollbar drags and refresh search after release")


def run_windows(controls="buttons", launcher=False):
    """A running app opens to its windows: focus, close one, back, close all."""
    with tempfile.TemporaryDirectory(prefix="rediwm-start-windows-") as directory:
        tmp = Path(directory)
        mode = "Launcher" if launcher else "Start"
        build_client(tmp)
        applications = tmp / "data" / "applications"
        applications.mkdir(parents=True)
        (applications / "start-windows.desktop").write_text(
            "[Desktop Entry]\nType=Application\nName=Window Fixture\nStartupWMClass=start.windows\n"
            f"Exec={tmp / 'client'} --app-id start.windows\n")
        for number in range(50):
            (applications / f"scroll-{number}.desktop").write_text(
                "[Desktop Entry]\nType=Application\nExec=/usr/bin/true\n"
                f"Name=ZZ Fixture App {number:02}\n")
        live = tmp / "live-title"
        live.write_text("ff2255dd 400 260 Fixture A")
        env = {"DBUS_SESSION_BUS_ADDRESS": "", "XDG_DATA_HOME": str(tmp / "data"), "XDG_DATA_DIRS": str(tmp / "empty"),
               "XDG_CACHE_HOME": str(tmp / "cache"), "XDG_STATE_HOME": str(tmp / "state"), "REDIWM_FILES_DEVICES": "0"}
        config = f'[compositor]\nxwayland = false\nwindow_controls = "{controls}"\n[animations]\nenabled = false\n'
        process, log = spawn_compositor(tmp, config_content=config, env_extra=env)
        clients = []
        try:
            with IPCClient(tmp) as client:
                client.wait_for("catalog_published", timeout_ms=10000)
                display = wait_for(lambda: next((p.name for p in tmp.glob("wayland-*") if not p.name.endswith(".lock")), None), "display")
                ui = UIDriver(client)
                fixture_ids = {}
                for title in ("Fixture A", "Fixture B"):
                    previous = {w["id"] for w in client.get_windows()}
                    window_env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=display)
                    if title == "Fixture A":
                        window_env["REDIWM_TEST_LIVE_FILE"] = str(live)
                        window_env["REDIWM_TEST_NO_CHILD"] = "1"
                    clients.append(subprocess.Popen([str(tmp / "client"), "--app-id", "start.windows", "--title", title],
                                                    env=window_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL))
                    window = wait_for(lambda: next((w for w in client.get_windows() if w["id"] not in previous), None),
                                      "fixture window")
                    fixture_ids[title] = window["id"]
                    client.wait_for("window_geometry_settled", window_id=window["id"])

                def widgets():
                    return client.get_widget_tree("start_menu")["widgets"]

                def named(name):
                    return [w for w in widgets() if w.get("name") == name]

                def center(w):
                    b = w["global_box"]
                    return round(b["x"] + b["width"] / 2), round(b["y"] + b["height"] / 2)

                def by_id(identity):
                    matches = [w for w in widgets() if w.get("semantic_id") == identity]
                    assert len(matches) == 1, f"{mode} target {identity!r}: expected one node, got {len(matches)}"
                    return matches[0]

                def card_id(window_id):
                    return f"drill_window_{window_id}"

                def open_app():
                    if not client.get_shell_state()["start_menu"]:
                        if launcher:
                            client.key(125, True)
                            client.key_down_up(57)
                            client.key(125, False)
                        else:
                            client.open_start_menu()
                    client.wait_for_panel_settled("start_menu")
                    ui.panel_click("start_menu", "app_row_start-windows.desktop")
                    wait_for(lambda: named("drill_back"), "a running app did not open to its windows")

                def reveal(identity, fully=False):
                    """Scroll to an identified node, then let the click helper re-resolve it."""
                    def in_view():
                        node = by_id(identity)
                        viewport = ui.panel_target("start_menu", "start_menu/results")["global_box"]
                        x, y = center(node)
                        if fully:
                            if node["visible"] and not node.get("clipped"):
                                return x, y
                            below = node["global_box"]["y"] >= viewport["y"]
                        else:
                            if viewport["y"] + 10 <= y < viewport["y"] + viewport["height"] - 10:
                                return x, y
                            below = y >= viewport["y"] + viewport["height"] - 10
                        client.move_cursor(*center({"global_box": viewport}))
                        client.scroll(0, 60 if below else -60)
                        return None
                    return wait_for(in_view, f"{mode} target {identity!r} did not scroll into view")

                def check_live_preview():
                    x, y = reveal(card_id(fixture_ids["Fixture A"]))
                    # Do not move the pointer during the comparison. Keep the
                    # title and size identical so only the client buffer changes.
                    # The zoom fixture reads the new color on its next callback.
                    def sees(rgb):
                        path = tmp / "start-live-sample.png"
                        path.unlink(missing_ok=True)
                        client.screenshot(path=str(path))
                        wait_for(path.exists, "Start preview screenshot")
                        with Image.open(path) as sample:
                            pixel = sample.convert("RGB").getpixel((x, y))
                        return all(abs(a - b) <= 8 for a, b in zip(pixel, rgb))

                    wait_for(lambda: sees((34, 85, 221)), "Start preview did not show the live client")
                    # Opening the drill-down or revealing a card can leave a
                    # pending scroll, hover, or icon paint. Establish a quiet
                    # baseline with the live client still producing frames.
                    previous = client.get_perf()["panel_paints"]
                    quiet_frames = 0

                    def settled():
                        nonlocal previous, quiet_frames
                        blue = sees((34, 85, 221))
                        current = client.get_perf()["panel_paints"]
                        quiet_frames = quiet_frames + 1 if blue and current == previous else 0
                        previous = current
                        return quiet_frames >= 4

                    wait_for(settled, "Start panel kept repainting with the preview open")
                    before = previous
                    for color, expected in (("ff22cc66", (34, 204, 102)), ("ffcc9922", (204, 153, 34)), ("ff2255dd", (34, 85, 221))):
                        replacement = live.with_suffix(".next")
                        replacement.write_text(f"{color} 400 260 Fixture A")
                        replacement.replace(live)
                        wait_for(lambda: sees(expected), f"Start preview did not show {color}")
                        # Let the output process the frame after the changed
                        # pixels, too, in case the update queued a repaint.
                        client.wait_for_frame()
                        after = client.get_perf()["panel_paints"]
                        assert before == after, (color, before, after)
                        assert client.get_shell_state()["start_menu"]["state"] == "open"
                    print(f"Live {mode} thumbnail changes pixels without repainting its panel")

                def retitle(title):
                    live.write_text(f"ff2255dd 400 260 {title}")
                    wait_for(lambda: any(w["title"] == title for w in client.get_windows()), title)
                    client.wait_for_frame()

                if not launcher:
                    check_window_title_refresh(client, retitle)

                open_app()
                assert len(named("drill_window")) == 2, named("drill_window")
                if launcher:
                    left, right = (w["global_box"] for w in named("drill_window"))
                    assert left["y"] == right["y"] and left["x"] + left["width"] < right["x"], (left, right)
                # This is a geometry test: exercise the uppermost Start rim
                # or the right-hand Launcher rim, independent of fixture order.
                card_boxes = {wid: by_id(card_id(wid))["global_box"] for wid in fixture_ids.values()}
                if launcher:
                    target = max(card_boxes, key=lambda wid: card_boxes[wid]["x"])
                else:
                    target = min(card_boxes, key=lambda wid: (card_boxes[wid]["y"], card_boxes[wid]["x"]))

                def maximized():
                    return next(w for w in client.get_windows() if w["id"] == target)["is_maximized"]

                def click_top_rim():
                    def visible_point():
                        box = by_id(card_id(target))["global_box"]
                        viewport = ui.panel_target("start_menu", "start_menu/results")["global_box"]
                        x, y = round(box["x"] + box["width"] / 2), box["y"] + 2
                        if viewport["y"] <= y < viewport["y"] + viewport["height"]:
                            return x, y
                        client.move_cursor(*center({"global_box": viewport}))
                        client.scroll(0, 60 if y >= viewport["y"] + viewport["height"] else -60)
                        return None

                    point = wait_for(visible_point, f"{mode} window {target}: top rim stayed outside its viewport")
                    hit = client.hit_test(*point)
                    assert hit["target_type"] == "start_menu", (mode, target, point, hit)
                    client.click_at(*point)

                click_top_rim()
                wait_for(maximized, f"{mode} top rim did not maximize its window in {controls} mode")
                assert client.get_shell_state()["start_menu"]["state"] == "open", "rim click fell through to activation"
                client.wait_for("window_geometry_settled", window_id=target)
                click_top_rim()
                wait_for(lambda: not maximized(), f"{mode} top rim did not restore its window in {controls} mode")
                client.wait_for("window_geometry_settled", window_id=target)
                assert client.get_shell_state()["start_menu"]["state"] == "open"
                print(f"{mode} preview top rim maximizes and restores in {controls} mode without activating the card")
                check_live_preview()
                a_identity = card_id(fixture_ids["Fixture A"])
                path_before = by_id(a_identity)["path"]
                retitle("Fixture Updated")
                assert any(w.get("label") == "Fixture Updated" for w in widgets()), "window list kept the old title"
                assert by_id(a_identity)["path"] == path_before, "renaming changed the card path"
                retitle("Fixture A")
                ui.panel_target("start_menu", "drill_action_close_all")
                selected = [wid for wid in fixture_ids.values() if by_id(card_id(wid))["selected"]]
                assert len(selected) == 1 and card_id(selected[0]) == named("drill_window")[0]["semantic_id"], (
                    "the first preview should be selected by default", selected
                )
                first = selected[0]
                second = next(wid for wid in fixture_ids.values() if wid != first)
                client.key_down_up(28)  # Keep keyboard activation coverage for the preselected card.
                client.wait_for("menu_closed", timeout_ms=5000)
                client.wait_for("window_focused", window_id=first)

                open_app()
                # A whole preview card can be clipped while its activation
                # point is visible. Use its identified center, away from the
                # rim and the corner controls.
                point = reveal(card_id(second))
                hit = client.hit_test(*point)
                assert hit["target_type"] == "start_menu", (mode, second, point, hit)
                client.click_at(*point)
                client.wait_for("menu_closed", timeout_ms=5000)
                client.wait_for("window_focused", window_id=second)

                open_app()
                close_identity = f"{card_id(second)}_close"
                reveal(close_identity, fully=True)
                close_path_for_second = by_id(card_id(second))["path"]
                ui.panel_click("start_menu", close_identity)
                client.wait_for("window_closed", window_id=second)
                client.wait_for_widget_absent(close_path_for_second)
                wait_for(lambda: {w["id"] for w in client.get_windows()} == {first}, "Close affected the wrong window")
                wait_for(lambda: len(named("drill_window")) == 1, "the closed window stayed listed")
                assert by_id(card_id(first))["visible"]

                # The single remaining card stays clickable even while its
                # actual desktop frame is hidden and its live preview pauses.
                remaining = first

                def minimized():
                    return next(w for w in client.get_windows() if w["id"] == remaining)["is_minimized"]

                def bottom_rim():
                    box = by_id(card_id(remaining))["global_box"]
                    viewport = named("results")[0]["global_box"]
                    x, y = round(box["x"] + box["width"] / 2), round(box["y"] + box["height"] - 2)
                    if viewport["y"] <= y < viewport["y"] + viewport["height"]:
                        return x, y
                    client.move_cursor(round(viewport["x"] + 24), round(viewport["y"] + viewport["height"] / 2))
                    client.scroll(0, 60 if y >= viewport["y"] + viewport["height"] else -60)
                    return None

                client.click_at(*wait_for(bottom_rim, "Start bottom rim did not scroll into view"))
                wait_for(minimized, f"{mode} bottom rim did not minimize its window in {controls} mode")
                assert client.get_shell_state()["start_menu"]["state"] == "open"
                assert by_id(card_id(remaining))["visible"], "minimized window lost its Start card"
                client.click_at(*wait_for(bottom_rim, "minimized card rim did not scroll into view"))
                wait_for(lambda: not minimized(), f"{mode} bottom rim did not restore its window in {controls} mode")
                assert client.get_shell_state()["start_menu"]["state"] == "open"
                print(f"{mode} preview bottom rim minimizes and restores in {controls} mode")

                client.key_down_up(1)  # Escape goes back to the list...
                wait_for(lambda: not named("drill_back"), "Escape did not go back")
                assert client.get_shell_state()["start_menu"]["state"] == "open"
                client.key_down_up(1)  # ...and closes the menu from there.
                client.wait_for("menu_closed", timeout_ms=5000)

                open_app()
                def close_all_button():
                    return ui.panel_target("start_menu", "drill_action_close_all")

                before_scroll = close_all_button()["global_box"]
                heading = named("drill_open_windows")[0]["global_box"]
                back = named("drill_back")[0]["global_box"]
                viewport = named("results")[0]["global_box"]
                close = by_id(f"{card_id(remaining)}_close")["global_box"]
                if not launcher:
                    assert before_scroll["x"] == close["x"], (before_scroll, close)
                assert before_scroll["width"] == close["width"], (before_scroll, close)
                assert back["y"] <= before_scroll["y"] < back["y"] + back["height"], (back, before_scroll)
                assert before_scroll["y"] + before_scroll["height"] <= heading["y"], (before_scroll, heading)
                assert heading["y"] + heading["height"] <= viewport["y"], (heading, viewport)
                client.move_cursor(round(viewport["x"] + 24), round(viewport["y"] + viewport["height"] / 2))
                client.scroll(0, 130)
                client.wait_for_frame()
                assert close_all_button()["global_box"] == before_scroll, "window actions moved while previews scrolled"
                assert named("drill_open_windows")[0]["global_box"] == heading, "Open Windows heading scrolled with the previews"
                ui.panel_click("start_menu", "drill_action_close_all")
                wait_for(lambda: not client.get_windows(), "Close All Windows left windows")
                wait_for(lambda: not named("drill_back"), "the menu stayed on a closed app")
                print("Running apps open to their windows: focus, close, back and close all")
        except Exception:
            print((tmp / "compositor.log").read_text())
            raise
        finally:
            for c in clients:
                c.kill()
            stop_process(process)
            log.close()


if __name__ == "__main__":
    import sys
    if "--launcher-window-cards-only" in sys.argv:
        for controls in ("buttons", "border"):
            run_windows(controls=controls, launcher=True)
        sys.exit(0)
    if "--window-band-only" in sys.argv:
        for controls in ("buttons", "border"):
            run_windows(controls=controls)
        sys.exit(0)
    if "--window-cards-only" in sys.argv:
        run_windows()
        sys.exit(0)
    if "--launcher-only" not in sys.argv:
        run()
        run_super_tap()
        run_reopen()
        run_selection()
        run_highlight_reload()
        run_windows()
    run_launcher()
    run_windows(launcher=True)
