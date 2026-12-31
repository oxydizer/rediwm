"""Explicit, device-free Clint compositor launcher for shared IPC suites.

The same in-tree KMS/seat interposer drives the real native desktop; its
scanout completion thread acknowledges only flips actually requested by Clint.
Never fall back to the host compositor or a real input/DRM device.
"""
import os
import json
from pathlib import Path
import shlex
import re
import socket
import struct
import stat
import subprocess
import tempfile
import tomllib
from contextlib import ExitStack

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent


def prepare_config(content, scale, outputs, env_automation=True):
    if outputs not in ("1", "2"):
        raise ValueError("Clint IPC fixture supports one or two displays")
    scale = float(scale)
    if not 1 <= scale <= 3:
        raise ValueError("Clint IPC fixture supports scale 1 through 3")
    parsed = tomllib.loads(content)
    enabled = env_automation or bool(parsed.get("ipc", {}).get("automation", False))
    setting = f"automation = {'true' if enabled else 'false'}"
    if "ipc" not in parsed:
        content += f"\n[ipc]\n{setting}\n"
    elif bool(parsed["ipc"].get("automation", False)) != enabled:
        # Match Classic's test-only environment override in the isolated
        # config. Do not silently overwrite an unrelated TOML table.
        header = re.search(r"(?m)^\s*\[ipc\][ \t]*(?:#[^\n]*)?$", content)
        if not header:
            raise ValueError("Clint fixture requires a conventional [ipc] table for an override")
        end = re.search(r"(?m)^[ \t]*\[", content[header.end():])
        limit = header.end() + end.start() if end else len(content)
        body = content[header.end():limit]
        body, count = re.subn(r"(?m)^[ \t]*automation[ \t]*=[^\n]*$", setting, body)
        if not count:
            body = "\n" + setting + body
        content = content[:header.end()] + body + content[limit:]
    if bool(tomllib.loads(content).get("ipc", {}).get("automation", False)) != enabled:
        raise ValueError("Clint fixture automation override did not round trip")
    if scale != 1:
        if "outputs" in parsed:
            raise ValueError("Use explicit native output configuration for scaled layout tests")
        for index in range(int(outputs)):
            content += f'\n[[outputs]]\nname = "NATIVE-{index + 1}"\nscale = {scale}\n'
    return content


def compile_driver(directory):
    driver = directory / "ipc-kms-fixture.so"
    flags = shlex.split(subprocess.check_output(
        ["pkg-config", "--cflags", "libdrm", "libinput", "libseat"], text=True))
    if subprocess.run(["pkg-config", "--atleast-version=1.33.0", "libinput"]).returncode == 0:
        flags.append("-DREDIWM_LIBINPUT_133")
    subprocess.run(["cc", "-shared", "-fPIC", "-Wall", "-Wextra", "-Werror", *flags,
                    HERE / "kms_fixture.c", HERE / "input_fixture.c",
                    "-o", driver, "-ldl", "-lgbm"], check=True)
    return driver


class FixtureProcess(subprocess.Popen):
    def inject_input(self, kind, first=0, second=0):
        """A real native libinput interposer event, not automation IPC."""
        self.fixture_input.sendall(struct.pack("=iii", ord(kind), first, second))

    def wait(self, *args, **kwargs):
        result = super().wait(*args, **kwargs)
        if getattr(self, "fixture", None) is not None:
            fixture, self.fixture = self.fixture, None
            fixture.close()
        return result


def spawn(tmp, env, log, *, scale, outputs, renderer, binary=None, start_new_session=False, session_bus=None):
    # GPU composition is admitted only with an explicit renderer/device
    # selection; private simulated KMS still owns scanout and input.
    software_gles = renderer == "gles2" and env.get("REDIWM_TEST_CLINT_SOFTWARE_GLES") == "1"
    software_vulkan = renderer == "vulkan" and env.get("REDIWM_TEST_CLINT_SOFTWARE_VULKAN") == "1"
    render_node = (env.get("REDIWM_TEST_CLINT_EGL_DEVICE") if renderer == "gles2" else
                   env.get("REDIWM_TEST_CLINT_VK_DEVICE") if renderer == "vulkan" else None)
    if (software_gles or software_vulkan) and render_node:
        raise ValueError("Choose software rendering or one exact offscreen render node, not both")
    if render_node:
        device = Path(render_node).resolve(strict=True)
        if device.parent != Path("/dev/dri") or not re.fullmatch(r"renderD[0-9]+", device.name) or not stat.S_ISCHR(device.stat().st_mode):
            raise ValueError("Offscreen GPU qualification requires an exact character render node, not a KMS card")
        render_node = str(device)
    if renderer != "pixman" and not (software_gles or software_vulkan or render_node):
        raise ValueError("Clint IPC fixture requires Pixman or explicitly qualified offscreen GLES2/Vulkan")
    vk_icd = None
    if renderer == "vulkan":
        if software_vulkan:
            candidates = (Path("/usr/share/vulkan/icd.d/lvp_icd.json"),
                          Path("/usr/share/vulkan/icd.d/lvp_icd.x86_64.json"),
                          Path("/etc/vulkan/icd.d/lvp_icd.json"))
            vk_icd = next((p for p in candidates if p.is_file() and
                           Path(json.loads(p.read_text())["ICD"]["library_path"]).name.startswith("libvulkan_lvp.so")), None)
            if vk_icd is None:
                raise ValueError("Software Vulkan qualification requires an installed lavapipe ICD")
        else:
            raw = env.get("REDIWM_TEST_CLINT_VK_ICD")
            if not raw:
                raise ValueError("Hardware Vulkan qualification requires an explicit ICD manifest")
            vk_icd = Path(raw).resolve(strict=True)
            if vk_icd.suffix != ".json" or not vk_icd.is_file() or not json.loads(vk_icd.read_text()).get("ICD", {}).get("library_path"):
                raise ValueError("A Vulkan ICD manifest is required")
    if binary is not None:
        binary = Path(binary)
        if binary.name != "rediwm-native-desktop":
            raise ValueError("Clint fixture requires rediwm-native-desktop, not a Classic binary")
    else:
        binary = Path(os.environ.get("REDIWM_TEST_CLINT_BINARY", ROOT / "zig-out/bin/rediwm-native-desktop"))
    binary = binary.resolve(strict=True)
    if binary.name != "rediwm-native-desktop":
        raise ValueError("Clint fixture requires rediwm-native-desktop")
    if not os.access(binary, os.X_OK):
        raise ValueError("Clint test binary is not executable")
    tmp = Path(tmp).resolve()
    config = Path(env["REDIWM_CONFIG"])
    config.write_text(prepare_config(config.read_text(), scale, outputs,
                                     env.get("REDIWM_IPC_AUTOMATION") in ("1", "true")))
    env = dict(env)
    # Never the host's: a test that wants one brings its own.
    env.setdefault("DBUS_SYSTEM_BUS_ADDRESS", f"unix:path={tmp}/no-system-bus")
    env["DBUS_SESSION_BUS_ADDRESS"] = session_bus or f"unix:path={tmp}/no-session-bus"
    # Keep caller-selected XDG data/config/cache paths for fixture-specific
    # content, but never let inherited host paths become session state.
    for name, suffix in (("HOME", "home"), ("XDG_CONFIG_HOME", "config"),
                         ("XDG_DATA_HOME", "data"), ("XDG_CACHE_HOME", "cache"),
                         ("XDG_STATE_HOME", "state")):
        value = Path(env.get(name, "/"))
        if not value.is_relative_to(tmp):
            value = tmp / suffix
        value.mkdir(exist_ok=True, parents=True)
        env[name] = str(value)
    (Path(env["HOME"]) / "Desktop").mkdir(exist_ok=True)
    for name in ("DISPLAY", "XAUTHORITY", "WAYLAND_SOCKET", "REDIWM_SOCKET",
                 "REDIWM_NATIVE_CARD", "REDIWM_RENDER_DRM_DEVICE",
                 "REDIWM_TEST_GPU_NODE", "REDIWM_SCALE", "WLR_BACKENDS",
                 "WLR_RENDERER", "WLR_HEADLESS_OUTPUTS", "XDG_SESSION_ID",
                 "REDIWM_NATIVE_BENCH_FD"):
        env.pop(name, None)
    if vk_icd:
        # Pin the loader to exactly one ICD, never allow ambient device
        # selection/layers to redirect the proof to a different driver.
        for name in ("VK_ADD_DRIVER_FILES", "VK_LOADER_DRIVERS_SELECT", "VK_LOADER_DRIVERS_DISABLE",
                     "VK_INSTANCE_LAYERS", "VK_LAYER_PATH", "VK_ADD_LAYER_PATH",
                     "VK_LOADER_LAYERS_ENABLE", "VK_LOADER_LAYERS_ALLOW", "VK_LOADER_LAYERS_DISABLE",
                     "MESA_VK_DEVICE_SELECT", "MESA_VK_DEVICE_SELECT_FORCE_DEFAULT_DEVICE", "DRI_PRIME"):
            env.pop(name, None)
        env.update(VK_DRIVER_FILES=str(vk_icd), VK_ICD_FILENAMES=str(vk_icd),
                   VK_LOADER_LAYERS_DISABLE="~implicit~")
    if render_node:
        # Only the renderer may open this exact render node. The KMS fixture still
        # owns its simulated card and all input, and no GPU scanout node is
        # passed to the GBM interposer.
        for name in ("LIBGL_ALWAYS_SOFTWARE", "GALLIUM_DRIVER", "MESA_LOADER_DRIVER_OVERRIDE",
                     "DRI_PRIME", "EGL_DEVICE_ID", "__GLX_VENDOR_LIBRARY_NAME",
                     "__EGL_VENDOR_LIBRARY_FILENAMES", "__EGL_VENDOR_LIBRARY_DIRS", "GBM_BACKEND"):
            env.pop(name, None)
        env.update(REDIWM_RENDER_DRM_DEVICE=render_node, EGL_PLATFORM="surfaceless")
    if software_gles:
        # GLVND can select the proprietary NVIDIA EGL vendor *before*
        # Mesa's software-rendering environment variables have any effect.
        # Pin the installed Mesa manifest, not an inherited GPU vendor.
        candidates = (Path("/usr/share/glvnd/egl_vendor.d/50_mesa.json"),
                      Path("/etc/glvnd/egl_vendor.d/50_mesa.json"))
        mesa = next((p for p in candidates if p.is_file() and
                     Path(json.loads(p.read_text())["ICD"]["library_path"]).name.startswith("libEGL_mesa.so")), None)
        if mesa is None:
            raise ValueError("Software GLES qualification requires the installed Mesa EGL vendor manifest")
        env.update(LIBGL_ALWAYS_SOFTWARE="1", GALLIUM_DRIVER="llvmpipe",
                   EGL_PLATFORM="surfaceless")
        # Never inherit an explicit driver or GPU selector from the login.
        for name in ("MESA_LOADER_DRIVER_OVERRIDE", "DRI_PRIME", "EGL_DEVICE_ID",
                     "__GLX_VENDOR_LIBRARY_NAME", "__EGL_VENDOR_LIBRARY_FILENAMES",
                     "__EGL_VENDOR_LIBRARY_DIRS", "GBM_BACKEND"):
            env.pop(name, None)
        env["__EGL_VENDOR_LIBRARY_FILENAMES"] = str(mesa)
    # The fixture must be selected explicitly and may never acquire real DRM.
    stack = ExitStack()
    try:
        def pair():
            left, right = socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)
            return stack.enter_context(left), stack.enter_context(right)
        control, device = pair()
        monitor, notifications = pair()
        source, events = pair()
        commands, broker = pair()
        storage = stack.enter_context(tempfile.TemporaryFile(dir=tmp))
        storage.truncate(4 * (8 << 20))
        driver = compile_driver(tmp)
        env.update(XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY="native-ipc-suite",
                   LD_PRELOAD=str(driver), LIBSEAT_BACKEND="fixture",
                   REDIWM_TEST_KMS_CASE="ipc-suite", REDIWM_TEST_IPC_OUTPUTS=outputs,
                   REDIWM_TEST_SCANOUT_FD=str(storage.fileno()),
                   REDIWM_TEST_DRM_FD=str(device.fileno()),
                   REDIWM_TEST_SEAT_FD=str(broker.fileno()),
                   REDIWM_TEST_MONITOR_FD=str(notifications.fileno()),
                   REDIWM_TEST_INPUT_FD=str(events.fileno()),
                   REDIWM_TEST_NO_LOGIN_MANAGER="1", REDIWM_IMPORT_ACTIVATION_ENV="0")
        fds = (device.fileno(), storage.fileno(), broker.fileno(),
               notifications.fileno(), events.fileno())
        from native_scene.settings_app import Displays
        flips = Displays(control)
        process = FixtureProcess([binary, "--seat-card", "/dev/dri/fixture-only", "native-ipc-suite"],
                                 env=env, pass_fds=fds, stdout=log, stderr=log,
                                 start_new_session=start_new_session)
        process.fixture = stack
        process.fixture_input = source
        process.fixture_seat = commands
        process.fixture_monitor = monitor
        process.fixture_displays = flips
        for child in (device, notifications, events, broker):
            child.close()
        # The actual seat owns the test keyboard and pointer, rather than
        # assuming a seat becomes active merely because a socket exists.
        for kind in (0, 1):
            source.sendall(struct.pack("=iii", ord("a"), kind, 0))
        flips.start()
        return process
    except BaseException:
        if "process" in locals():
            process.kill()
            process.wait()
        stack.close()
        raise


# The desktop-mode selector is optional in current taskbar configurations.
WORKSPACE_BAR = 'taskbar_items = ["left:start", "left:windows", "right:capture", "right:tray", "~right:transfers", "right:battery", "~right:wifi", "~right:wired", "right:desktop_mode", "~right:input_source", "right:volume", "right:clock", "-right:power", "right:notifications"]\n'


def taskbar_bounds(ipc, path):
    from desktop_zoom import wait_for
    from ipc_client import IPCError

    def resolve():
        try:
            widgets = ipc.get_widget_tree("taskbar")["widgets"]
        except IPCError as error:
            if str(error) == "Busy":
                return None
            raise
        matches = [w for w in widgets if w.get("path") == path and w.get("visible", True)]
        if not matches:
            return None
        assert len(matches) == 1, (path, matches)
        box = matches[0]["global_box"]
        assert box and box["width"] > 0 and box["height"] > 0, (path, box)
        return box

    return wait_for(resolve, f"missing visible taskbar widget {path}")


def click_workspace_control(ipc, proc, path):
    # Exercise the physical seat and menu hit testing with automation disabled.
    box = taskbar_bounds(ipc, path)
    proc.inject_input("p", box["x"] + box["width"] // 2, box["y"] + box["height"] // 2)
    proc.inject_input("b", 0x110, 1)
    proc.inject_input("b", 0x110, 0)
