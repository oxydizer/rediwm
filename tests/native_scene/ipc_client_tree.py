"""Real Files snapshots and private IPC lifetime on simulated Clint KMS."""
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from desktop_zoom import wait_for
from ipc_client import IPCClient, IPCError, ROOT, spawn_compositor, stop_process
from seat import Observer
from wlr_protocols import compile_fixture
from xwayland_support import wayland_display_name


def denied(operation, reason):
    try:
        operation()
    except IPCError as exc:
        assert reason in str(exc), exc
    else:
        raise AssertionError(f"expected {reason}")


def pending(peer, window, count=1):
    for index in range(count):
        request = {"version": 1, "id": f"pending-{window}-{index}", "command": "get_client_tree",
                   "params": {"window_id": window, "timeout_ms": 10000}}
        peer.sock.sendall((json.dumps(request) + "\n").encode())
    # Same-stream barrier proves all requests are deferred without blocking IPC.
    assert peer.get_version() == "0.1.0"


def failure(peer, window, reason):
    reply = json.loads(peer.reader.readline())
    assert reply["id"] == f"pending-{window}-0" and reason in reply["Err"], reply


def pause(process):
    process.send_signal(signal.SIGSTOP)
    _, status = os.waitpid(process.pid, os.WUNTRACED)
    assert os.WIFSTOPPED(status), status


def exercise(tmp, ipc, env, processes):
    compile_fixture(tmp)

    def mapped(process):
        return wait_for(lambda: next((w["id"] for w in ipc.get_windows() if w["pid"] == process.pid), None),
                        f"no mapped window for {process.pid}")

    def start_files(path):
        # Give each Files process its own single-instance endpoint so one
        # publisher can be stopped while the others keep answering.
        runtime = tmp / f"runtime-{path.name}"
        runtime.mkdir(mode=0o700)
        app_env = dict(env, XDG_RUNTIME_DIR=str(runtime),
                       WAYLAND_DISPLAY=str(tmp / env["WAYLAND_DISPLAY"]))
        with (runtime / "files.log").open("w") as log:
            process = subprocess.Popen([ROOT / "zig-out/bin/rediwm-files", path], env=app_env, stderr=log)
        processes.append(process)
        return process, mapped(process)

    folder = tmp / "home" / "Documents"
    folder.mkdir()
    for index in range(100):
        (folder / f"entry-{index:03}.txt").touch()
    files, window = start_files(folder)

    def read():
        result = ipc.get_client_tree(window, entry_offset=13, entry_count=64)
        assert result["window_id"] == window and result["entry_offset"] == 13
        snapshot = result["snapshot"]
        assert snapshot["folder"] == str(folder)
        return snapshot if snapshot["entries_total"] == 100 else None

    snapshot = wait_for(read, "Files directory scan")
    assert snapshot["entries_offset"] == 13 and len(snapshot["entries"]) == 64
    assert snapshot["entries"][0]["name"] == "entry-013.txt"
    assert len(json.dumps(snapshot["entries"], separators=(",", ":"))) > 3072
    assert any(control["id"] == "back" for control in snapshot["toolbar"])
    denied(lambda: ipc.get_client_tree(window, entry_count=257), "InvalidRequest")
    for timeout in (0, 10001):
        denied(lambda: ipc.get_client_tree(window, timeout_ms=timeout), "InvalidRequest")
    denied(lambda: ipc.get_client_tree(0), "UnknownWindow")

    # A matching app ID cannot claim Files’ inspection resource.
    foreign = subprocess.Popen([tmp / "client", "--app-id", "rediwm-files", "--title", "Foreign"],
                               env=env, stdout=subprocess.DEVNULL)
    processes.append(foreign)
    other = mapped(foreign)
    denied(lambda: ipc.get_client_tree(other), "ClientInspectionUnavailable")

    second, second_id = start_files(tmp / "home")
    _, third_id = start_files(tmp / "home" / "Desktop")
    assert ipc.get_client_tree(second_id)["snapshot"]["folder"] == str(tmp / "home")
    pause(second)
    pause(files)
    denied(lambda: ipc.get_client_tree(window, timeout_ms=50), "ClientInspectionTimeout")
    for _ in range(2):
        with IPCClient(tmp) as peer:
            pending(peer, window, 4)
            denied(lambda: ipc.get_client_tree(window), "Busy")
        # The next peer must be able to occupy all four slots again.
        ipc.get_version()

    with IPCClient(tmp) as peer:
        pending(peer, window, 4)
        pending(peer, second_id, 4)
        denied(lambda: peer.get_client_tree(third_id), "Busy")
        assert ipc.get_client_tree(third_id)["snapshot"]["folder"] == str(tmp / "home" / "Desktop")
    second.send_signal(signal.SIGCONT)
    ipc.get_version()

    pending(ipc, window)
    locker = subprocess.Popen([tmp / "fixture", "lock"], env=env,
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    processes.append(locker)
    Observer(locker).expect("locked")
    failure(ipc, window, "SessionLocked")
    denied(lambda: ipc.get_client_tree(window), "SessionLocked")
    locker.stdin.write(b"unlock\n")
    locker.stdin.flush()
    assert locker.wait(timeout=5) == 0
    files.send_signal(signal.SIGCONT)
    # Replies to timed-out, disconnected and revoked requests are stale.
    wait_for(read, "fresh snapshot after unlock")

    pause(files)
    pending(ipc, window)
    config = tmp / "rediwm-config.toml"
    content = config.read_text()
    config.write_text(content.replace("automation = true", "automation = false"))
    failure(ipc, window, "AutomationDisabled")
    assert "get_client_tree" not in ipc.get_capabilities()
    denied(lambda: ipc.get_client_tree(window), "PermissionDenied")
    config.write_text(content)
    wait_for(lambda: "get_client_tree" in ipc.get_capabilities(), "automation restored")
    pending(ipc, window)
    files.kill()
    files.wait(timeout=5)
    failure(ipc, window, "ClientInspectionClosed")
    denied(lambda: ipc.get_client_tree(window), "UnknownWindow")


def run(automation, *, qualified=True):
    with tempfile.TemporaryDirectory(prefix="tree-") as directory:
        tmp = Path(directory)
        proc, log = spawn_compositor(
            tmp, renderer="pixman",
            config_content=f"[compositor]\nxwayland = false\n[ipc]\nautomation = {str(automation).lower()}\n",
            env_extra={"REDIWM_IPC_AUTOMATION": "1" if automation else "0"})
        processes = []
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                enabled = automation and qualified
                assert ("get_client_tree" in ipc.get_capabilities()) == enabled
                described = {entry["name"] for entry in ipc.query("describe_ipc")["commands"]}
                assert ("get_client_tree" in described) == enabled
                env = dict(PATH=os.environ["PATH"], HOME=str(tmp / "home"), TMPDIR=str(tmp),
                           XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=wayland_display_name(tmp),
                           DBUS_SESSION_BUS_ADDRESS=f"unix:path={tmp}/no-session",
                           DBUS_SYSTEM_BUS_ADDRESS=f"unix:path={tmp}/no-system",
                           REDIWM_FILES_DEVICES="0", REDIWM_FILES_THUMBNAILS="0")
                registry = subprocess.check_output(["wayland-info"], env=env, timeout=5)
                assert (b"rediwm_client_inspection_v1" in registry) == enabled
                if not enabled:
                    denied(lambda: ipc.get_client_tree(1), "Unsupported")
                else:
                    exercise(tmp, ipc, env, processes)
        except BaseException:
            for path in [tmp / "compositor.log", *tmp.glob("runtime-*/files.log")]:
                print(path.name, path.read_text(errors="replace")[-3000:])
            raise
        finally:
            # Exercise desktop teardown with live inspection resources.
            stop_process(proc)
            for process in reversed(processes):
                if process.poll() is None:
                    process.send_signal(signal.SIGCONT)
                    stop_process(process)
            log.close()
        assert proc.returncode == 0, proc.returncode


if __name__ == "__main__":
    if os.environ.get("REDIWM_TEST_BACKEND") != "clint":
        raise SystemExit("requires REDIWM_TEST_BACKEND=clint")
    if sys.argv[1:] == ["--unqualified"]:
        run(True, qualified=False)
    else:
        run(False)
        run(True)
    print("Clint Files client inspection passed")
