#!/usr/bin/env python3
"""Native volume mixer against a private PipeWire server."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile

from hardware_keys import private_audio, wait
from ipc_client import IPCClient, spawn_compositor, stop_process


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
            compositor, log = spawn_compositor(tmp, scale=scale, outputs=2, config_content=config, env_extra=env)
            players = []
            try:
                with IPCClient(tmp) as ipc:
                    ipc.wait_for("wallpaper_presented", timeout_ms=10000)

                    def anchor(output_index=0):
                        bar = ipc.get_shell_state()["taskbars"][output_index]
                        box = next(item["box"] for item in bar["right_items"] if item["name"] == "volume")
                        return box["x"] + box["width"] // 2, box["y"] + box["height"] // 2

                    volume = anchor()
                    other_volume = anchor(1)
                    direction = 1 if top else -1
                    sample = volume[0], volume[1] + direction * 65

                    def opened():
                        return ipc.hit_test(*sample)["target_type"] == "volume_popup"

                    def widget(name, local_x=180):
                        point = ipc.hit_test(*sample)
                        if point.get("target_type") != "volume_popup":
                            return None
                        y_origin = round(sample[1] - point["local_y"])
                        x = round(sample[0] - point["local_x"]) + local_x
                        hits = [y for y in range(y_origin + 4, y_origin + 460, 5)
                                if ipc.hit_test(x, y).get("widget") == name]
                        if not hits:
                            return None
                        first = hits[0]
                        last = next((before for before, after in zip(hits, hits[1:]) if after - before > 5), hits[-1])
                        return x, (first + last) // 2

                    def find(name, x=180):
                        return wait(lambda: widget(name, x), name)

                    def published(kind):
                        return json.loads(pactl("--format=json", "list", kind))

                    def requested(kind, name):
                        metadata = subprocess.check_output(["pw-metadata", "-n", "default"], env=audio_env, text=True)
                        return any(f"default.configured.audio.{kind}" in line and name in line for line in metadata.splitlines())

                    def choose(widget_name, kind, baseline, choice):
                        ipc.click_at(*find(widget_name))
                        # Open select starts highlighted at the current default.
                        devices = [device["name"] for device in published(kind + "s") if not device["name"].endswith(".monitor")]
                        ipc.key_press("Down" if devices.index(choice) > devices.index(baseline) else "Up")
                        ipc.key_press("Return")
                        wait(lambda: requested(kind, choice), f"requested {choice}")
                        # The private server has no session manager to apply the request.
                        subprocess.run(["pw-metadata", "0", f"default.audio.{kind}", json.dumps({"name": choice}), "Spa:String:JSON"],
                                       env=audio_env, check=True, capture_output=True)
                        wait(lambda: choice in pactl(f"get-default-{kind}"), f"effective {kind}")

                    ipc.click_at(*volume)
                    wait(opened, "volume opened from taskbar")
                    output = find("output_volume")
                    ipc.click_at(*find("output_device"))
                    ipc.key_press("Escape")
                    assert opened()
                    ipc.key_press("Escape")
                    wait(lambda: not opened(), "second Escape dismisses panel")
                    ipc.click_at(*volume)
                    wait(opened, "reopened")
                    ipc.click_at(*find("output_device"))
                    outside = volume[0] - 430, sample[1]
                    ipc.click_at(*outside)
                    assert opened()
                    ipc.click_at(*outside)
                    wait(lambda: not opened(), "second outside click dismisses panel")
                    ipc.click_at(*volume)
                    wait(opened, "reopened for mixer controls")
                    ipc.click_at(*output)
                    ipc.key_press("End")
                    wait(lambda: "100%" in pactl("get-sink-volume", "osd_test"), "keyboard slider endpoint")
                    ipc.click_at(*find("output_mute", x=32))
                    wait(lambda: pactl("get-sink-mute", "osd_test") == "Mute: yes", "output mute")
                    ipc.key_press("XF86AudioMute")
                    wait(lambda: pactl("get-sink-mute", "osd_test") == "Mute: no", "hardware mute while popup open")
                    pactl("set-sink-volume", "osd_test", "100%")
                    pactl("set-sink-mute", "osd_test", "1")
                    ipc.click_at(*output)
                    wait(lambda: pactl("get-sink-mute", "osd_test") == "Mute: no", "lowering above zero unmutes")
                    ipc.move_cursor(*output)
                    ipc.pointer_button(0x110, True)
                    ipc.move_cursor(volume[0] - 430, output[1])
                    ipc.pointer_button(0x110, False)
                    assert opened()
                    wait(lambda: " 0%" in pactl("get-sink-volume", "osd_test"), "drag outside reaches zero")
                    ipc.click_at(*find("input_volume"))
                    ipc.key_press("Home")
                    wait(lambda: " 0%" in pactl("get-source-volume", "osd_mic"), "input gain")
                    ipc.click_at(*find("input_mute", x=32))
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

                    assert widget("stream_volume") is None
                    play("Mixer first")
                    play("Mixer second")
                    first_control = find("stream_volume")
                    ipc.click_at(*first_control)
                    ipc.key_press("End")
                    ipc.key_press("Left")
                    ipc.click_at(*find("stream_mute", x=65))
                    wait(lambda: any(stream["mute"] and {v["value_percent"] for v in stream["volume"].values()} == {"95%"}
                                     for stream in published("sink-inputs")), "one stream adjusted and muted")
                    streams = published("sink-inputs")
                    changed = next(stream for stream in streams if stream["mute"])
                    untouched = next(stream for stream in streams if not stream["mute"])
                    assert {v["value_percent"] for v in changed["volume"].values()} == {"95%"}, changed
                    assert {v["value_percent"] for v in untouched["volume"].values()} == {"100%"}, untouched
                    play("Mixer third")
                    ipc.move_cursor(*first_control)
                    ipc.scroll(0, 22)
                    wait(lambda: widget("stream_volume") not in (None, first_control), "applications scroll")
                    stop_process(players.pop())
                    stop_process(players.pop(0))
                    find("stream_volume")
                    stop_process(players.pop())
                    wait(lambda: widget("stream_volume") is None, "stream rows clear")
                    pactl.restart_pulse()
                    wait(lambda: abs(ipc.action("get_audio_state").get("master_volume", 0) - .5) < .01, "backend reconnected", timeout=15)
                    assert opened()
                    find("output_volume")

                    ipc.click_at(*other_volume)
                    other_sample = other_volume[0], other_volume[1] + direction * 65
                    wait(lambda: ipc.hit_test(*other_sample)["target_type"] == "volume_popup", "popup moves to second output")
                    assert not opened()
                    second_output = ipc.get_shell_state()["taskbars"][1]["output"]
                    ipc.action("set_output_config", {"output": second_output, "enabled": False})
                    wait(lambda: any(o["name"] == second_output and not o["enabled"] for o in ipc.get_outputs()),
                         "second output disabled")
                    ipc.click_at(*volume)
                    wait(opened, "popup returns to first output")
                    ipc.click_at(*find("audio_settings", x=100))
                    wait(lambda: ipc.get_shell_state().get("control_center", {}).get("category") == "audio", "Audio Settings link")
                    ipc.click_at(*volume)
                    wait(opened, "mixer reopens after Settings")
                    (tmp / "rediwm-config.toml").write_text(config.replace("xwayland = false", 'xwayland = false\ntaskbar_items = ["clock", "-volume"]'))
                    ipc.reload_config()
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
