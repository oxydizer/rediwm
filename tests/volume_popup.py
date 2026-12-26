#!/usr/bin/env python3
"""Native volume mixer against a private PipeWire server."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile

from hardware_keys import private_audio, wait
from ipc_client import IPCClient, IPCError, spawn_compositor, stop_process
from ui_driver import PanelTargetError, UIDriver


def run(scale, top, theme):
    with tempfile.TemporaryDirectory(prefix="rediwm-volume-") as directory:
        tmp = Path(directory)
        with private_audio(tmp) as (audio_env, pactl):
            pactl("load-module", "module-null-sink", "sink_name=mixer_alt")
            pactl("load-module", "module-remap-source", "source_name=mixer_mic", "master=mixer_alt.monitor")
            config = ('[compositor]\nxwayland = false\n'
                      f'taskbar_position = "{ "top" if top else "bottom" }"\n'
                      f'[theme]\nbase = "{theme}"\n[animations]\nreduced_motion = "on"\n')
            env = {name: audio_env[name] for name in ("PIPEWIRE_RUNTIME_DIR", "PULSE_SERVER", "DBUS_SESSION_BUS_ADDRESS")}
            env.update(WLR_RENDERER_ALLOW_SOFTWARE="1", XDG_CACHE_HOME=str(tmp / "cache"))
            compositor, log = spawn_compositor(tmp, audio=True, scale=scale, outputs=2, config_content=config, env_extra=env)
            players = []
            try:
                with IPCClient(tmp) as ipc:
                    ui = UIDriver(ipc)
                    ipc.wait_for("wallpaper_presented", timeout_ms=10000)

                    def center(box):
                        return box["x"] + box["width"] // 2, box["y"] + box["height"] // 2

                    def click_tray():
                        ui.panel_click("taskbar", "tray_volume")

                    def main_control(name):
                        target = f"volume_popup/{name}"
                        last_error = None

                        def ready():
                            nonlocal last_error
                            try:
                                return ui.panel_target("volume_popup", target)
                            except PanelTargetError as error:
                                last_error = error
                        try:
                            return wait(ready, target)
                        except AssertionError as error:
                            if last_error is None:
                                raise
                            raise last_error from error

                    def click_main(name):
                        node = main_control(name)
                        ui.panel_click("volume_popup", node["path"])

                    def anchor(output_index):
                        bar = ipc.get_shell_state()["taskbars"][output_index]
                        box = next(item["box"] for item in bar["right_items"] if item["name"] == "volume")
                        return center(box)

                    primary_output = ipc.get_shell_state()["taskbars"][0]["output"]
                    primary_box = next(o for o in ipc.get_outputs() if o["name"] == primary_output)
                    volume = center(ui.panel_target("taskbar", "tray_volume")["global_box"])
                    direction = 1 if top else -1
                    sample = volume[0], volume[1] + direction * 65
                    primary_sample = sample[0] - primary_box["x"], sample[1] - primary_box["y"]

                    def opened():
                        return ipc.hit_test(*primary_sample, output=primary_output)["target_type"] == "volume_popup"

                    def published(kind):
                        return json.loads(pactl("--format=json", "list", kind))

                    def requested(kind, name):
                        metadata = subprocess.check_output(["pw-metadata", "-n", "default"], env=audio_env, text=True)
                        return any(f"default.configured.audio.{kind}" in line and name in line for line in metadata.splitlines())

                    def choose(widget_name, kind, baseline, choice):
                        click_main(widget_name)
                        # Open select starts highlighted at the current default.
                        devices = [device["name"] for device in published(kind + "s") if not device["name"].endswith(".monitor")]
                        ipc.key_press("Down" if devices.index(choice) > devices.index(baseline) else "Up")
                        ipc.key_press("Return")
                        wait(lambda: requested(kind, choice), f"requested {choice}")
                        # The private server has no session manager to apply the request.
                        subprocess.run(["pw-metadata", "0", f"default.audio.{kind}", json.dumps({"name": choice}), "Spa:String:JSON"],
                                       env=audio_env, check=True, capture_output=True)
                        wait(lambda: choice in pactl(f"get-default-{kind}"), f"effective {kind}")

                    click_tray()
                    wait(opened, "volume opened from taskbar")
                    click_main("output_device")
                    ipc.key_press("Escape")
                    assert opened()
                    ipc.key_press("Escape")
                    wait(lambda: not opened(), "second Escape dismisses panel")
                    click_tray()
                    wait(opened, "reopened")
                    click_main("output_device")
                    outside = volume[0] - 430, sample[1]
                    ipc.click_at(*outside)
                    assert opened()
                    ipc.click_at(*outside)
                    wait(lambda: not opened(), "second outside click dismisses panel")
                    click_tray()
                    wait(opened, "reopened for mixer controls")
                    click_main("output_volume")
                    ipc.key_press("End")
                    wait(lambda: "100%" in pactl("get-sink-volume", "osd_test"), "keyboard slider endpoint")
                    click_main("output_mute")
                    wait(lambda: pactl("get-sink-mute", "osd_test") == "Mute: yes", "output mute")
                    ipc.key_press("XF86AudioMute")
                    wait(lambda: pactl("get-sink-mute", "osd_test") == "Mute: no", "hardware mute while popup open")
                    pactl("set-sink-volume", "osd_test", "100%")
                    pactl("set-sink-mute", "osd_test", "1")
                    click_main("output_volume")
                    wait(lambda: pactl("get-sink-mute", "osd_test") == "Mute: no", "lowering above zero unmutes")
                    # Use the current slider bounds for the drag origin. The
                    # destination is deliberately outside the popup.
                    output = center(main_control("output_volume")["global_box"])
                    ipc.move_cursor(*output)
                    ipc.pointer_button(0x110, True)
                    ipc.move_cursor(volume[0] - 430, output[1])
                    ipc.pointer_button(0x110, False)
                    assert opened()
                    wait(lambda: " 0%" in pactl("get-sink-volume", "osd_test"), "drag outside reaches zero")
                    click_main("input_volume")
                    ipc.key_press("Home")
                    wait(lambda: " 0%" in pactl("get-source-volume", "osd_mic"), "input gain")
                    click_main("input_mute")
                    wait(lambda: pactl("get-source-mute", "osd_mic") == "Mute: yes", "mic mute")
                    choose("output_device", "sink", "osd_test", "mixer_alt")
                    choose("input_device", "source", "osd_mic", "mixer_mic")

                    def play(name):
                        players.append(subprocess.Popen(
                            ["pacat", "--raw", "--playback", "--device=mixer_alt", "--client-name=" + name, "/dev/zero"],
                            env=audio_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                        ))
                        stream = wait(lambda: next((item for item in published("sink-inputs")
                                                    if item["properties"].get("application.name") == name), None), name)
                        pactl("set-sink-input-volume", str(stream["index"]), "100%")
                        return stream["index"]

                    def stream_sliders():
                        try:
                            tree = ipc.get_widget_tree("volume_popup")
                        except IPCError as error:
                            if "PanelNotOpen" not in str(error):
                                raise
                            return None  # Tree layout is awaiting the next frame.
                        return {node["semantic_id"]: node for node in tree["widgets"]
                                if (node.get("semantic_id") or "").startswith("stream_volume_")}

                    wait(lambda: stream_sliders() == {}, "no streams before launching fixtures")
                    first = play("Mixer first")
                    second = play("Mixer second")
                    first_slider = f"stream_volume_{first}"
                    second_slider = f"stream_volume_{second}"
                    # Both streams must be present in the compositor's tree
                    # before clicking; adding a stream rebuilds the mixer.
                    wait(lambda: set(stream_sliders() or ()) == {first_slider, second_slider},
                         "both stream controls published before keyboard input")

                    def state(index):
                        return next(stream for stream in published("sink-inputs") if stream["index"] == index)

                    def percentages(stream):
                        return {value["value_percent"] for value in stream["volume"].values()}

                    # The mouse click changes the level to the midpoint. Let
                    # PipeWire publish it before sending a keyboard update.
                    click_main(first_slider)
                    wait(lambda: percentages(state(first)) != {"100%"}, "stream slider click changed volume")
                    ipc.key_press("End")
                    def slider_and_backend_at(value, percent):
                        return (percentages(state(first)) == {percent}
                                and abs(main_control(first_slider)["value"] - value) < .001)

                    # The popup owns its own keyboard dispatcher. The generic
                    # widget tree reports the slider value, not that focus.
                    try:
                        wait(lambda: slider_and_backend_at(1, "100%"), "End set the stream to 100%")
                    except AssertionError as error:
                        shown = main_control(first_slider)["value"]
                        raise AssertionError(
                            f"End did not set 100%: slider={shown}, backend={percentages(state(first))}"
                        ) from error
                    ipc.key_press("Left")
                    try:
                        wait(lambda: slider_and_backend_at(.95, "95%"), "Left set the stream to 95%")
                    except AssertionError as error:
                        shown = main_control(first_slider)["value"]
                        raise AssertionError(
                            f"Left did not set 95%: slider={shown}, backend={percentages(state(first))}"
                        ) from error
                    click_main(f"stream_mute_{first}")
                    wait(lambda: state(first)["mute"], "first stream muted")
                    assert percentages(state(first)) == {"95%"}, state(first)
                    assert not state(second)["mute"] and percentages(state(second)) == {"100%"}
                    third = play("Mixer third")
                    fourth = play("Mixer fourth")
                    last_slider = f"stream_volume_{fourth}"
                    expected_streams = {f"stream_volume_{index}" for index in (first, second, third, fourth)}
                    wait(lambda: set(stream_sliders() or ()) == expected_streams, "all four streams published")

                    def applications():
                        nodes = ipc.get_widget_tree("volume_popup")["widgets"]
                        last = next(node for node in nodes if node.get("semantic_id") == last_slider)
                        ancestor = last.get("parent_index")
                        while ancestor is not None:
                            node = nodes[ancestor]
                            if node["role"] == "scroll_container":
                                return node, last
                            ancestor = node.get("parent_index")
                        raise AssertionError(f"{last_slider} has no applications viewport")

                    viewport, last = applications()
                    assert viewport["content_size"] > viewport["box"]["height"], viewport
                    assert not last["visible"] or last["clipped"], last
                    offset = viewport["scroll_offset"]
                    ipc.move_cursor(*center(viewport["global_box"]))
                    ipc.scroll(0, round(viewport["box"]["height"]))

                    def scrolled():
                        area, target = applications()
                        return area["scroll_offset"] > offset and target["visible"] and not target["clipped"]

                    wait(scrolled, "applications viewport scrolled to reveal the fourth stream")
                    stop_process(players.pop())
                    stop_process(players.pop())
                    stop_process(players.pop(0))
                    wait(lambda: set(stream_sliders() or ()) == {f"stream_volume_{second}"}, "second stream remains")
                    stop_process(players.pop())
                    wait(lambda: stream_sliders() == {}, "stream rows clear")
                    pactl.restart_pulse()
                    wait(lambda: abs(ipc.action("get_audio_state").get("master_volume", 0) - .5) < .01, "backend reconnected", timeout=15)
                    assert opened()
                    main_control("output_volume")

                    # get_shell_state scopes this named tray item to the
                    # second output; the taskbar widget tree is primary-only.
                    other_volume = anchor(1)
                    second_output = ipc.get_shell_state()["taskbars"][1]["output"]
                    output_box = next(o for o in ipc.get_outputs() if o["name"] == second_output)
                    ipc.click_at(other_volume[0] - output_box["x"], other_volume[1] - output_box["y"],
                                 output=second_output)
                    other_sample = (other_volume[0] - output_box["x"],
                                    other_volume[1] - output_box["y"] + direction * 65)
                    wait(lambda: ipc.hit_test(*other_sample, output=second_output)["target_type"] == "volume_popup",
                         "popup moves to second output")
                    assert not opened()
                    ipc.action("set_output_config", {"output": second_output, "enabled": False})
                    wait(lambda: any(o["name"] == second_output and not o["enabled"] for o in ipc.get_outputs()),
                         "second output disabled")
                    click_tray()
                    wait(opened, "popup returns to first output")
                    click_main("audio_settings")
                    wait(lambda: (ipc.get_shell_state().get("control_center") or {}).get("category") == "audio", "Audio Settings link")
                    click_tray()
                    wait(opened, "mixer reopens after Settings")
                    layout = [
                        "left:start", "left:windows", "right:capture", "right:tray", "~right:transfers",
                        "right:battery", "~right:wifi", "~right:wired", "-right:desktop_mode",
                        "~right:input_source", "-right:volume", "right:clock", "-right:power",
                    ]
                    updated = tmp / "rediwm-config.next.toml"
                    updated.write_text(config.replace("xwayland = false",
                                                       f"xwayland = false\ntaskbar_items = {json.dumps(layout)}"))
                    updated.replace(tmp / "rediwm-config.toml")
                    ipc.reload_config()
                    def volume_anchor_hidden():
                        bar = next(bar for bar in ipc.get_shell_state()["taskbars"]
                                   if bar["output"] == primary_output)
                        item = next(item for item in bar["right_items"] if item["name"] == "volume")
                        # The state API lists configured items even when hidden.
                        return not item["visible"] and item["box"] is None

                    wait(volume_anchor_hidden, "Volume anchor disappeared from the taskbar")
                    wait(lambda: not opened(), "removing the anchor closes popup")
                    assert compositor.poll() is None
                print(f"PASS: native volume mixer ({scale}x, {'top' if top else 'bottom'}, {theme})")
            except Exception:
                log.flush()
                print((tmp / "compositor.log").read_text()[-5000:])
                raise
            finally:
                for player in players:
                    stop_process(player)
                stop_process(compositor)
                log.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--scale", default=os.environ.get("REDIWM_TEST_SCALE", "1"))
    parser.add_argument("--top", action="store_true")
    parser.add_argument("--theme", default="rediwm-dark")
    options = parser.parse_args()
    run(options.scale, options.top, options.theme)
