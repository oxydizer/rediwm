#!/usr/bin/env python3
"""Appearance > Cursor theme: lists installed Xcursor and Hyprcursor themes,
switches live, persists, and falls back when a Hyprcursor id is missing."""
from pathlib import Path
import io
import tempfile
import time
import tomllib
import zipfile

from desktop_zoom import wait_for
from ipc_client import IPCClient, IPCError, spawn_compositor, stop_process
from ui_driver import UIDriver

# 2×2 red/transparent PNG. The theme only has to load; pixels are checked in unit tests.
PNG = bytes((
    0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52,
    0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x02, 0x08, 0x06, 0x00, 0x00, 0x00, 0x72, 0xb6, 0x0d,
    0x24, 0x00, 0x00, 0x00, 0x14, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9c, 0x63, 0xf8, 0xcf, 0xc0, 0x00,
    0x44, 0x60, 0xf0, 0xbf, 0x01, 0xc8, 0xfc, 0x0f, 0x00, 0x2b, 0x69, 0x05, 0x7c, 0x8e, 0xd3, 0x80,
    0xea, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4e, 0x44, 0xae, 0x42, 0x60, 0x82,
))


def packed_shape(image=PNG):
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as archive:
        archive.writestr("meta.hl", "hotspot_x = 0.0\nhotspot_y = 0.0\ndefine_override = default\ndefine_size = 2, dot.png\n")
        archive.writestr("dot.png", image)
    return buf.getvalue()


def run():
    with tempfile.TemporaryDirectory(prefix="rediwm-cursor-themes-") as directory:
        tmp = Path(directory)
        # A user theme whose index.theme name sorts before the bundled ones;
        # a directory without cursors/ is not a cursor theme.
        (tmp / "icons/aardvark/cursors").mkdir(parents=True)
        (tmp / "icons/aardvark/index.theme").write_text("[Icon Theme]\nName=Aardvark\n")
        (tmp / "icons/not-cursors").mkdir()
        (tmp / "home").mkdir()
        (tmp / "share").mkdir()
        hypr = tmp / "data/icons/zebra-hypr"
        (hypr / "hyprcursors").mkdir(parents=True)
        (hypr / "manifest.hl").write_text("name = Zebra\ndescription = test\nversion = 1\ncursors_directory = hyprcursors\n")
        (hypr / "hyprcursors/left_ptr.hlc").write_bytes(packed_shape())
        broken = tmp / "data/icons/zulu-broken"
        (broken / "hyprcursors").mkdir(parents=True)
        (broken / "manifest.hl").write_text("name = Zulu Broken\ncursors_directory = hyprcursors\n")
        (broken / "hyprcursors/left_ptr.hlc").write_bytes(packed_shape(b"not a PNG"))
        # An animated default: two 40 ms frames. The label sorts after the
        # zebra and zulu fixtures so the picker's fixed indices stay stable.
        anim = tmp / "data/icons/anim-hypr"
        (anim / "hyprcursors").mkdir(parents=True)
        (anim / "manifest.hl").write_text("name = Zzz Animated\ncursors_directory = hyprcursors\n")
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w") as archive:
            archive.writestr("meta.hl", "hotspot_x = 0.0\nhotspot_y = 0.0\ndefine_override = default\n"
                                        "define_size = 2, dot.png, 40\ndefine_size = 2, dot.png, 40\n")
            archive.writestr("dot.png", PNG)
        (anim / "hyprcursors/left_ptr.hlc").write_bytes(buf.getvalue())
        config_path = tmp / "rediwm-config.toml"
        proc, log = spawn_compositor(
            tmp, config_content='[input]\npointer_speed = 0.4\ncursor_theme = "default"\n[compositor]\nxwayland = false\n',
            env_extra={"HOME": str(tmp / "home"), "XDG_DATA_HOME": str(tmp / "data"), "XDG_DATA_DIRS": str(tmp / "share"),
                       "XCURSOR_PATH": str(tmp / "icons"), "XCURSOR_THEME": "", "DBUS_SESSION_BUS_ADDRESS": "",
                       # Live output-scale changes below need the override off.
                       "REDIWM_SCALE": "auto"})
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                ipc.action('open_control_center')
                time.sleep(.3)

                def widgets():
                    return ipc.get_widget_tree("control_center")["widgets"]

                def click(widget):
                    panel = ipc.get_shell_state()["control_center"]["box"]
                    box = widget["box"]
                    ipc.click_at(round(panel["x"] + box["x"] + box["width"] / 2),
                                 round(panel["y"] + box["y"] + box["height"] / 2))
                    time.sleep(.2)

                def cursor_select():
                    return UIDriver(ipc).scroll_into_view("cursor_theme")

                def saved(key="cursor_theme"):
                    return tomllib.loads(config_path.read_text())["input"].get(key, "")

                # Isolated roots contain two bundled families, followed by the fixtures.
                order = ("system", "default", "neumorph", "aardvark", "zebra", "broken", "animated")

                def pick(name):
                    downs = order.index(name)
                    click(cursor_select())
                    ipc.key_press("Home")
                    for _ in range(downs):
                        ipc.key_press("Down")
                    ipc.key_press("Return")
                    time.sleep(.1)
                    # Settled also means saved.
                    UIDriver(ipc).wait_settled("control_center")

                def loaded(name):
                    return f"Loaded cursor theme '{name}'" in (tmp / "compositor.log").read_text()

                click(next(w for w in widgets() if w["label"] == "Appearance"))
                assert not cursor_select()["is_disabled"]
                # System default, both bundled families, then third-party fixtures.
                pick("default")
                assert saved() == "phinger-cursors-light", config_path.read_text()
                def pick_variant(name, index):
                    widget = UIDriver(ipc).scroll_into_view(name)
                    panel = ipc.get_shell_state()["control_center"]["box"]
                    box = widget["box"]
                    ipc.click_at(round(panel["x"] + box["x"] + box["width"] * (index + .5) / 2),
                                 round(panel["y"] + box["y"] + box["height"] / 2))
                    time.sleep(.1)
                    # Settled also means saved.
                    UIDriver(ipc).wait_settled("control_center")
                pick_variant("cursor_appearance", 1)
                assert saved() == "phinger-cursors-dark", config_path.read_text()
                wait_for(lambda: loaded("phinger-cursors-dark"), "dark theme did not load live")
                pick_variant("cursor_appearance", 0)
                assert saved() == "phinger-cursors-light"
                wait_for(lambda: loaded("phinger-cursors-light"), "light theme did not load live")
                # All four bundled variants must persist and apply live.
                pick_variant("cursor_hand", 1)
                assert saved() == "phinger-cursors-light-left", config_path.read_text()
                wait_for(lambda: loaded("phinger-cursors-light-left"), "light left theme did not load")
                pick_variant("cursor_appearance", 1)
                assert saved() == "phinger-cursors-dark-left", config_path.read_text()
                wait_for(lambda: loaded("phinger-cursors-dark-left"), "dark left theme did not load")
                pick_variant("cursor_hand", 0)
                assert saved() == "phinger-cursors-dark", config_path.read_text()
                pick_variant("cursor_appearance", 0)
                assert saved() == "phinger-cursors-light", config_path.read_text()
                # Bundled hybrids must select both backends with the same ID.
                def check_hybrid(theme):
                    assert saved() == theme, config_path.read_text()
                    assert saved("hyprcursor_theme") == theme, config_path.read_text()
                    wait_for(lambda: ipc.get_input_state()["hyprcursor_visible"],
                             f"native cursor did not become visible: {theme}")
                    state = ipc.get_input_state()
                    assert state["hyprcursor_theme"] == theme and not state["hyprcursor_failed"], state

                pick("neumorph")
                check_hybrid("phinger-cursors-neumorph-light")
                pick_variant("cursor_appearance", 1)
                check_hybrid("phinger-cursors-neumorph-dark")
                pick_variant("cursor_hand", 1)
                check_hybrid("phinger-neumorph-dark-left-inverted-hybrid")
                pick_variant("cursor_appearance", 0)
                check_hybrid("phinger-cursors-neumorph-light-left")
                pick_variant("cursor_hand", 0)
                check_hybrid("phinger-cursors-neumorph-light")
                pick("default")
                assert saved() == "phinger-cursors-light", config_path.read_text()
                assert saved("hyprcursor_theme") == "", config_path.read_text()
                pick("aardvark")
                assert saved() == "aardvark"

                # A selection that applies but cannot be saved stays live,
                # is reported as temporary, and picking it again retries the
                # save instead of taking the unchanged-selection fast path.
                tmp.chmod(0o555)
                pick("default")
                wait_for(lambda: "could not save the cursor theme selection" in (tmp / "compositor.log").read_text(),
                         "failed save was not reported")
                assert saved() == "aardvark", config_path.read_text()
                assert cursor_select()["selected_index"] == order.index("default")
                assert any("so it is temporary" in (w.get("label") or "") for w in widgets())
                tmp.chmod(0o755)
                pick("default")
                assert saved() == "phinger-cursors-light", config_path.read_text()
                # The fast path resumes once the save succeeded.
                before = config_path.read_text()
                pick("default")
                time.sleep(.3)
                assert config_path.read_text() == before
                # Back to the aardvark companion the rest of the test expects.
                pick("aardvark")
                assert saved() == "aardvark"
                state = ipc.get_input_state()
                assert state["cursor_theme"] == "aardvark", state
                # Hyprcursor keeps the Xcursor companion and selects by directory id.
                pick("zebra")
                assert saved("hyprcursor_theme") == "zebra-hypr", config_path.read_text()
                assert saved() == "aardvark"
                wait_for(lambda: "Loaded Hyprcursor theme 'zebra-hypr'" in (tmp / "compositor.log").read_text(),
                         "hyprcursor theme did not load live")

                # Scale transitions: an uncached scale draws the companion —
                # correct size and hotspot — until the native raster lands,
                # and a cached scale presents it immediately.
                def log_count(needle):
                    return (tmp / "compositor.log").read_text().count(needle)

                ipc.action("set_output_config", {"output": "HEADLESS-1", "scale": 1})
                wait_for(lambda: ipc.get_input_state()["hyprcursor_visible"], "raster did not land at 1x")
                ipc.action("set_output_config", {"output": "HEADLESS-1", "scale": 1.5})
                wait_for(lambda: log_count("hyprcursor scale 1.5") >= 1,
                         "uncached scale did not fall back to the companion")
                # A rapid reversal while the raster is pending: the cached 1x
                # raster presents immediately and the stale 1.5x result is
                # rejected when the idle callback lands.
                ipc.action("set_output_config", {"output": "HEADLESS-1", "scale": 1})
                state = ipc.get_input_state()
                assert state["hyprcursor_visible"] and state["cursor_name"] == "default", state
                time.sleep(.3)
                state = ipc.get_input_state()
                assert state["hyprcursor_visible"] and state["cursor_name"] == "default", state
                # The slow transition lands the raster at 1.5x, and the
                # revisit is cached: no second companion fallback.
                ipc.action("set_output_config", {"output": "HEADLESS-1", "scale": 1.5})
                wait_for(lambda: ipc.get_input_state()["hyprcursor_visible"], "raster did not land at 1.5x")
                ipc.action("set_output_config", {"output": "HEADLESS-1", "scale": 1})
                fallbacks = log_count("hyprcursor scale 1.5")
                ipc.action("set_output_config", {"output": "HEADLESS-1", "scale": 1.5})
                state = ipc.get_input_state()
                assert state["hyprcursor_visible"], state
                assert log_count("hyprcursor scale 1.5") == fallbacks
                ipc.action("set_output_config", {"output": "HEADLESS-1", "scale": 1})

                # The same transitions with an animated native cursor.
                config_path.write_text(config_path.read_text().replace(
                    'hyprcursor_theme = "zebra-hypr"', 'hyprcursor_theme = "anim-hypr"', 1))
                wait_for(lambda: "Loaded Hyprcursor theme 'anim-hypr'" in (tmp / "compositor.log").read_text(),
                         "animated hyprcursor theme did not load")
                fallbacks = log_count("hyprcursor scale 1.5")
                ipc.action("set_output_config", {"output": "HEADLESS-1", "scale": 1.5})
                assert log_count("hyprcursor scale 1.5") == fallbacks + 1
                wait_for(lambda: ipc.get_input_state()["hyprcursor_visible"], "animated raster did not land at 1.5x")
                ipc.action("set_output_config", {"output": "HEADLESS-1", "scale": 1})
                wait_for(lambda: ipc.get_input_state()["hyprcursor_visible"], "animated raster did not land at 1x")

                # Clearing the native theme while a raster is pending: the
                # stale result is rejected and the companion keeps drawing.
                ipc.action("set_output_config", {"output": "HEADLESS-1", "scale": 2})
                wait_for(lambda: log_count("hyprcursor scale 2") >= 1,
                         "uncached 2x transition did not fall back")
                ipc.action("set_cursor_theme", {"xcursor": "aardvark", "hyprcursor": ""})
                state = ipc.get_input_state()
                assert not state["hyprcursor_visible"] and state["cursor_name"] == "default", state
                time.sleep(.3)
                state = ipc.get_input_state()
                assert not state["hyprcursor_visible"] and state["cursor_name"] == "default", state
                # Back to the zebra selection the rest of the test expects.
                config_path.write_text(config_path.read_text().replace(
                    'hyprcursor_theme = "anim-hypr"', 'hyprcursor_theme = "zebra-hypr"', 1))
                wait_for(lambda: log_count("Loaded Hyprcursor theme 'zebra-hypr'") >= 2,
                         "zebra did not reload after the animated theme")
                ipc.action("set_output_config", {"output": "HEADLESS-1", "scale": 1})
                wait_for(lambda: ipc.get_input_state()["hyprcursor_visible"], "zebra raster did not land at 1x")

                pick("broken")
                wait_for(lambda: "Hyprcursor theme 'zulu-broken' did not load" in (tmp / "compositor.log").read_text(),
                         "broken hyprcursor theme was accepted")
                assert cursor_select()["selected_index"] == order.index("zebra")
                assert saved("hyprcursor_theme") == "zebra-hypr"
                assert saved() == "aardvark"
                pick("system")
                assert saved() == "default"
                assert saved("hyprcursor_theme") == ""
                assert tomllib.loads(config_path.read_text())["input"]["pointer_speed"] == .4
                assert ipc.get_input_state()["cursor_name"] == "default"
                # A missing id stays in the file and the companion keeps drawing.
                text = config_path.read_text()
                if 'hyprcursor_theme = ""' in text:
                    text = text.replace('hyprcursor_theme = ""', 'hyprcursor_theme = "missing-hypr"', 1)
                else:
                    text = text.replace('cursor_theme = "default"',
                                        'cursor_theme = "default"\nhyprcursor_theme = "missing-hypr"', 1)
                config_path.write_text(text)
                wait_for(lambda: "Hyprcursor theme 'missing-hypr' did not load" in (tmp / "compositor.log").read_text(),
                         "missing hyprcursor theme was not reported")
                assert saved("hyprcursor_theme") == "missing-hypr"
                assert ipc.get_input_state()["cursor_name"] == "default"

                # The picker contract behind the UI: a switch that does not
                # fully prepare is refused with the running companion, the
                # requested Hyprcursor id, the cursor size and the displayed
                # cursor left exactly as they were.
                def input_state():
                    return ipc.get_input_state()

                def log_count(needle):
                    return (tmp / "compositor.log").read_text().count(needle)

                reloads = log_count("Loaded Hyprcursor theme 'zebra-hypr'")
                refused_before = log_count("Hyprcursor theme 'missing-hypr' did not load")
                try:
                    ipc.action("set_cursor_theme", {"xcursor": "aardvark", "hyprcursor": "missing-hypr", "picker": True})
                    raise AssertionError("a switch with a broken Hyprcursor id was applied")
                except IPCError:
                    pass
                state = input_state()
                assert state["cursor_theme"] == "default", state
                assert state["hyprcursor_theme"] == "missing-hypr", state
                assert state["cursor_size"] == 32, state
                assert state["cursor_source"] == "default" and state["cursor_name"] == "default", state
                assert log_count("Hyprcursor theme 'missing-hypr' did not load") == refused_before + 1

                # An unbuildable companion — the name cannot fit a manager — is
                # refused the same way, without clearing the active native
                # theme.
                try:
                    ipc.action("set_cursor_theme", {"xcursor": "z" * 130, "picker": True})
                    raise AssertionError("a switch with an unbuildable companion was applied")
                except IPCError:
                    pass
                state = input_state()
                assert state["cursor_theme"] == "default" and state["hyprcursor_theme"] == "missing-hypr", state

                # The abandoned preparations left nothing behind: the same
                # switch succeeds once its Hyprcursor id loads.
                ipc.action("set_cursor_theme", {"xcursor": "aardvark", "hyprcursor": "zebra-hypr", "picker": True})
                state = input_state()
                assert state["cursor_theme"] == "aardvark", state
                assert state["hyprcursor_theme"] == "zebra-hypr", state
                assert not state["hyprcursor_failed"], state
                assert log_count("Loaded Hyprcursor theme 'zebra-hypr'") == reloads + 1

                # A new cursor size re-prepares both sides in one step.
                ipc.action("set_cursor_theme", {"xcursor": "aardvark", "hyprcursor": "zebra-hypr", "size": 48, "picker": True})
                state = input_state()
                assert state["cursor_theme"] == "aardvark" and state["cursor_size"] == 48, state
                assert log_count("Loaded Hyprcursor theme 'zebra-hypr'") == reloads + 2

                # An unchanged selection is a fast path: nothing reloads.
                ipc.action("set_cursor_theme", {"xcursor": "aardvark", "hyprcursor": "zebra-hypr", "size": 48})
                assert log_count("Loaded Hyprcursor theme 'zebra-hypr'") == reloads + 2
                state = input_state()
                assert state["cursor_size"] == 48 and not state["hyprcursor_failed"], state

                # A forced reload reinstalls even an unchanged selection.
                ipc.action("set_cursor_theme", {"xcursor": "aardvark", "hyprcursor": "zebra-hypr", "size": 48, "force": True})
                assert log_count("Loaded Hyprcursor theme 'zebra-hypr'") == reloads + 3

                # Reload semantics keep an invalid requested id and draw the
                # companion instead of refusing.
                ipc.action("set_cursor_theme", {"xcursor": "default", "hyprcursor": "zulu-broken", "picker": False})
                state = input_state()
                assert state["cursor_theme"] == "default", state
                assert state["hyprcursor_theme"] == "zulu-broken", state
                assert state["hyprcursor_failed"], state
                assert state["cursor_source"] == "default" and state["cursor_name"] == "default", state

                # And a later valid pick recovers from that failed id.
                ipc.action("set_cursor_theme", {"xcursor": "aardvark", "hyprcursor": "zebra-hypr", "size": 32, "picker": True})
                state = input_state()
                assert state["cursor_theme"] == "aardvark" and state["hyprcursor_theme"] == "zebra-hypr", state
                assert not state["hyprcursor_failed"], state
                assert state["cursor_source"] == "default" and state["cursor_name"] == "default", state
            stop_process(proc)
            assert proc.returncode == 0, (tmp / "compositor.log").read_text()
        except Exception:
            print((tmp / "compositor.log").read_text()[-5000:])
            raise
        finally:
            if proc.poll() is None:
                stop_process(proc)
            log.close()
    print("PASS: cursor theme discovery, Hyprcursor switch, persistence and invalid-theme fallback")


if __name__ == "__main__":
    run()
