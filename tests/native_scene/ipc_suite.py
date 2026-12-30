"""Explicit, device-free Clint compositor launcher for shared IPC suites.

The same in-tree KMS/seat interposer drives the real native desktop; its
scanout completion thread acknowledges only flips actually requested by Clint.
Never fall back to the host compositor or a real input/DRM device.
"""
import os
from pathlib import Path
import shlex
import re
import socket
import struct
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
    def wait(self, *args, **kwargs):
        result = super().wait(*args, **kwargs)
        if getattr(self, "fixture", None) is not None:
            fixture, self.fixture = self.fixture, None
            fixture.close()
        return result


def spawn(tmp, env, log, *, scale, outputs, renderer, binary=None, start_new_session=False, session_bus=None):
    # The binary decides; a test for GLES also asserts the renderer that runs.
    # Do not impersonate a Vulkan run.
    if renderer not in ("pixman", "gles2"):
        raise ValueError("Clint IPC fixture currently requires REDIWM_TEST_RENDERER=pixman or gles2")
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
                   LD_PRELOAD=" ".join([str(driver), env.get("REDIWM_TEST_PRELOAD", "")]).strip(), LIBSEAT_BACKEND="fixture",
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
        # The X server is a choice of the command line, not of the config alone.
        x11 = ["--xwayland"] if env.pop("REDIWM_TEST_CLINT_XWAYLAND", "") else []
        process = FixtureProcess([binary, *x11, "--seat-card", "/dev/dri/fixture-only", "native-ipc-suite"],
                                 env=env, pass_fds=fds, stdout=log, stderr=log,
                                 start_new_session=start_new_session)
        process.fixture = stack
        process.input_events = source
        # One digit: how many displays are connected from now on.
        process.monitor = monitor
        process.flips = flips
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
