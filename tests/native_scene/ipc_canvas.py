"""Native Canvas camera, real Wayland client and physical-fixture input."""
import os
from pathlib import Path
import re
import subprocess
import tempfile
import tomllib

from ipc_client import IPCClient, IPCError, spawn_compositor, stop_process
from desktop_zoom import build_client, wait_for
from xwayland_support import wayland_display_name


def renderer():
    return os.environ.get("REDIWM_TEST_RENDERER", "pixman")


def assert_renderer(ipc):
    runtime = ipc.query("get_runtime_info")
    assert runtime["renderer"] == renderer(), runtime
    assert not runtime["renderer_fallback"], runtime


def run():
    capture = os.environ.get("REDIWM_CANVAS_TEST_CAPTURE") == "1"
    with tempfile.TemporaryDirectory(prefix="clint-canvas-") as directory:
        tmp = Path(directory)
        config = ('[compositor]\nxwayland = false\ndesktop_mode = "classic"\n'
                  'camera_zoom_min = 0.25\ninactive_dim = false\n'
                  '[keybinds]\n"F6" = "pan_right"\n"F7" = "camera_zoom_out"\n"F8" = "camera_zoom_reset"\n')
        proc, log = spawn_compositor(tmp, renderer=renderer(), outputs="1", config_content=config,
                                     env_extra={"REDIWM_IPC_AUTOMATION": "1" if capture else "0"})
        client = None
        try:
            build_client(tmp)
            env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=wayland_display_name(tmp))
            with IPCClient(tmp, timeout=20) as ipc:
                def camera():
                    return ipc.query("get_camera")

                def click_widget(path):
                    widget = wait_for(lambda: next((w for w in ipc.get_widget_tree("taskbar")["widgets"]
                                                    if w["path"] == path), None), path)
                    box = widget["global_box"]
                    proc.inject_input("p", box["x"] + box["width"] // 2, box["y"] + box["height"] // 2)
                    proc.inject_input("b", 272, 1)
                    proc.inject_input("b", 272, 0)

                assert_renderer(ipc)
                assert camera()["max_x"] == 0
                caps = set(ipc.get_capabilities())
                assert {"set_camera", "set_zoom", "reset_camera"} <= caps, (caps, ipc.query("get_runtime_info"), ipc.query("get_settings_state"))
                if not capture:
                    assert not ({"click", "key", "screenshot"} & caps)
                click_widget("taskbar/workspaces")
                click_widget("taskbar/workspaces/canvas")
                wait_for(lambda: camera()["max_x"] > 0, "native workspace menu did not select Canvas")
                assert ipc.query("get_settings_state")["temporary_mode"] == "canvas"
                with (tmp / "client.log").open("w") as out:
                    client = subprocess.Popen([str(tmp / "client")], env=env, stdout=out, stderr=out)
                ipc.wait_for("window_mapped", app_id="rediwm.zoom-fixture")
                wid = ipc.get_windows()[0]["id"]
                ipc.wait_for("window_geometry_settled", window_id=wid)

                def window():
                    return next(w for w in ipc.get_windows() if w["id"] == wid)

                def shell():
                    return next(w["global_box"] for w in ipc.get_widget_tree("taskbar")["widgets"]
                                if w["path"] == "taskbar/workspaces")

                ipc.action("move_window_to", {"id": wid, "x": 1500, "y": 100})
                win = window()
                assert win["x"] == 1500 and win["y"] == 100, win
                before = shell()
                ipc.action("set_camera", {"x": 1100, "y": 0})
                assert camera()["x"] == 1100, camera()
                assert shell() == before
                assert window() == win, (window(), win)

                def pointer(x, y, label, local_x, local_y):
                    previous = (tmp / "client.log").read_text()
                    hit = ipc.hit_test(x,y)
                    assert hit["window_id"] == wid, hit
                    proc.inject_input("p", x, y)
                    def match():
                        tail = (tmp / "client.log").read_text()[len(previous):]
                        for event in re.findall(r"(?:enter " + label + r"|motion) (-?[\d.]+) (-?[\d.]+)", tail):
                            if abs(float(event[0])-local_x)<3 and abs(float(event[1])-local_y)<3:
                                return True
                        return False
                    wait_for(match, f"missing real client coordinates {label} {local_x},{local_y}")
                    return hit

                pointer(450, 150, "main", 50, 50)
                ipc.action("set_zoom", {"percent": 70})
                cam = camera()
                assert cam["zoom_percent"] == 70, cam
                assert window() == win, (window(), win)
                assert shell() == before
                def project(x,y):
                    return round((win["x"] + x - cam["x"])*.7), round((win["y"] + y - cam["y"])*.7)
                pointer(*project(250,180), "main", 250,180)
                pointer(*project(120,90), "child", 20,10)
                proc.inject_input("b",272,1)
                proc.inject_input("b",272,0)
                wait_for(lambda: "button 272 1" in (tmp/"client.log").read_text(), "missing real button")
                if capture:
                    from PIL import Image
                    def sample(name, samples):
                        path = tmp / (name + ".png")
                        ipc.screenshot(str(path), output="NATIVE-1")
                        with Image.open(path) as image:
                            for point, expected in samples:
                                observed = image.convert("RGB").getpixel(point)
                                assert all(abs(a-b) < 8 for a,b in zip(observed,expected)), (point,observed,expected)
                    sample("zoom", [(project(250,60), (255,0,0)),
                                    (project(250,200), (0,0,255)),
                                    (project(120,90), (0,255,0))])
                    # Clip the transformed root at both top and left while
                    # retaining a sliver of the child. Wrong UV remapping
                    # (stretching visible pixels from the original source)
                    # changes at least one of these three colors.
                    ipc.action("set_camera", {"x":1550, "y":190})
                    cam = camera()
                    sample("clipped-child", [(project(170,110), (255,0,0)),
                                             (project(120,110), (0,255,0)),
                                             (project(250,145), (0,0,255))])
                    pointer(*project(120,110), "child", 20,30)
                    pointer(*project(250,145), "main", 250,145)
                    ipc.action("set_camera", {"x":1600, "y":230})
                    cam = camera()
                    sample("clipped", [(project(250,200), (0,0,255))])
                    assert_renderer(ipc)
                # Real configured keyboard and physical swipe camera actions.
                def key(code):
                    proc.inject_input("k",code,1)
                    proc.inject_input("k",code,0)
                key(66)  # F8 reset
                wait_for(lambda: camera()["zoom_percent"] == 100 and camera()["x"] == 0, "F8 reset")
                key(64)  # F6 pan right
                wait_for(lambda: camera()["x"] > 0, "F6 pan")
                key(65)  # F7 zoom out
                wait_for(lambda: camera()["zoom_percent"] == 85, "F7 zoom")
                ipc.action("set_camera", {"x":1100,"y":0})
                proc.inject_input("a",2,0)
                proc.inject_input("p",400,200)
                start = camera()
                proc.inject_input("G",3,0)
                proc.inject_input("g",-100,-30)
                wait_for(lambda: camera()["x"] > start["x"] and camera()["y"] > 0,"real Canvas swipe did not pan")
                proc.inject_input("E",1,0)
                wait_for(lambda: camera() == start, "Canvas canceled swipe did not restore")
                proc.inject_input("G",3,0)
                proc.inject_input("g",-100,-30)
                proc.inject_input("E",0,0)
                wait_for(lambda: camera()["x"] > start["x"] and camera()["y"] > 0,"completed Canvas swipe reverted")
                assert shell() == before
                assert window()["x"] == win["x"] and window()["y"] == win["y"]
                gestured = camera()
                # Actual inverse pointer coordinates after the gesture.
                scale = gestured["zoom_percent"] / 100
                pointer(round((win["x"]+200-gestured["x"])*scale),
                        round((win["y"]+180-gestured["y"])*scale), "main",200,180)
                def barrier(x,y):
                    proc.inject_input("p",x,y)
                    wait_for(lambda: abs(ipc.get_input_state()["pointer_x"]-x)<2
                             and abs(ipc.get_input_state()["pointer_y"]-y)<2,"input barrier not delivered")
                proc.inject_input("G",2,0)
                proc.inject_input("g",-200,-50)
                proc.inject_input("E",0,0)
                barrier(80,100)
                assert camera()==gestured, "two fingers should not initiate native three-finger pan"
                config_path = tmp/"rediwm-config.toml"
                config_path.write_text(config_path.read_text()+'\n[input]\ncanvas_three_finger_pan = false\n')
                ipc.reload_config()
                disabled = camera()
                proc.inject_input("G",3,0)
                proc.inject_input("g",-100,-30)
                proc.inject_input("E",0,0)
                barrier(100,90)
                assert camera()==disabled, "disabled Canvas swipe was consumed"
                assert disabled["zoom_percent"] == 85
                ipc.action("maximize_window", {"id":wid})
                wait_for(lambda: camera()["zoom_percent"] == 100 and camera()["x"] == 0,
                         "cover did not force identity camera")
                try:
                    ipc.action("set_zoom", {"percent":70})
                except IPCError as error:
                    assert str(error) == "Unavailable", error
                else:
                    raise AssertionError("zoom allowed during maximize")
                ipc.action("restore_window", {"id":wid})
                ipc.wait_for("window_geometry_settled", window_id=wid)
                ipc.action("move_window_to", {"id":wid,"x":1500,"y":100})
                ipc.action("reset_camera")
                assert camera()["zoom_percent"] == 100 and camera()["x"] == 0
                ipc.action("set_desktop_mode", {"mode":"classic", "persist":False})
                assert camera()["max_x"] == 0
                assert window()["x"] < ipc.get_outputs()[0]["logical_width"], window()
                ipc.action("set_desktop_mode", {"mode":"canvas"})
                assert tomllib.loads((tmp/"rediwm-config.toml").read_text())["compositor"]["desktop_mode"] == "canvas"
                assert camera()["max_x"] > 0
                assert_renderer(ipc)
        except BaseException:
            print((tmp / "compositor.log").read_text(errors="replace"))
            if (tmp / "client.log").exists():
                print((tmp / "client.log").read_text()[:3000])
            raise
        finally:
            if client:
                stop_process(client)
            stop_process(proc)
            log.close()
        assert proc.returncode == 0
        if renderer() == "gles2":
            evidence = (tmp / "compositor.log").read_text(errors="replace")
            device = os.environ.get("REDIWM_TEST_CLINT_EGL_DEVICE")
            if device:
                expected = os.environ["REDIWM_TEST_CLINT_EGL_EXPECT"]
                assert f"native GLES renderer: {expected}" in evidence, evidence
                assert f"native DMA-BUF: {Path(device).resolve()}," in evidence, evidence
                assert "native KMS GPU head=0 unavailable: DRM framebuffer modifiers unsupported" in evidence, evidence
                print(f"PASS: native offscreen EGL renderer {expected} on {device}, simulated CPU scanout")
            else:
                assert "native GLES renderer: llvmpipe" in evidence, evidence
                assert "native KMS GPU head=0 unavailable: no renderer DMA-BUF formats" in evidence, evidence
                print("PASS: native surfaceless EGL llvmpipe composed Canvas with real presented pixel and input proof" if capture else
                      "PASS: native surfaceless EGL llvmpipe Canvas input proof")
            assert "using Pixman" not in evidence, evidence
        if renderer() == "vulkan":
            evidence = (tmp / "compositor.log").read_text(errors="replace")
            device = os.environ.get("REDIWM_TEST_CLINT_VK_DEVICE")
            if device:
                expected = os.environ["REDIWM_TEST_CLINT_VK_EXPECT"]
                assert f"native Vulkan renderer: {expected}" in evidence, evidence
                assert f"native DMA-BUF: {Path(device).resolve()}," in evidence, evidence
                assert "native KMS GPU head=0 unavailable: DRM framebuffer modifiers unsupported" in evidence, evidence
                print(f"PASS: native offscreen Vulkan renderer {expected} on {device}, simulated CPU scanout")
            else:
                assert "native Vulkan renderer: llvmpipe" in evidence, evidence
                assert "native KMS GPU head=0 unavailable: no renderer DMA-BUF formats" in evidence, evidence
                print("PASS: native lavapipe Vulkan composed Canvas with real presented pixel and input proof" if capture else
                      "PASS: native lavapipe Vulkan Canvas input proof")
            assert "using Pixman" not in evidence, evidence


def unavailable_boundary(outputs="2", scale="1"):
    with tempfile.TemporaryDirectory(prefix="clint-canvas-unsupported-") as directory:
        tmp = Path(directory)
        proc, log = spawn_compositor(tmp, renderer=renderer(), outputs=outputs, scale=scale,
                                     config_content='[compositor]\nxwayland = false\ndesktop_mode = "canvas"\n',
                                     env_extra={"REDIWM_IPC_AUTOMATION": "0"})
        try:
            with IPCClient(tmp, timeout=20) as ipc:
                assert_renderer(ipc)
                assert len(ipc.get_outputs()) == int(outputs)
                assert not ({"set_camera", "set_zoom", "reset_camera"} & set(ipc.get_capabilities()))
                assert ipc.query("get_camera")["max_x"] == 0
                assert ipc.query("get_settings_state")["temporary_mode"] == "classic"
                for persist in (True, False):
                    try:
                        ipc.action("set_desktop_mode", {"mode":"canvas", "persist":persist})
                    except IPCError as error:
                        assert str(error) == "Unsupported", error
                    else:
                        raise AssertionError("unqualified output layout Canvas was accepted")
        finally:
            stop_process(proc)
            log.close()
        assert proc.returncode == 0


if __name__ == "__main__":
    run()
    unavailable_boundary()
    if renderer() in ("gles2", "vulkan"):
        unavailable_boundary(outputs="1", scale="1.25")
