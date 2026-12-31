"""Real window-owned PID/RSS/CPU sampling; no production process control."""
import json
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from desktop_zoom import build_client, wait_for
from ipc_client import IPCClient, IPCError, spawn_compositor, stop_process
from xwayland_support import wayland_display_name
from seat import Observer
from wlr_protocols import compile_fixture


def check():
    with tempfile.TemporaryDirectory(prefix="clint-process-") as directory:
        tmp = Path(directory)
        proc, log = spawn_compositor(tmp, renderer="pixman", config_content=
            '[compositor]\nxwayland = false\n[ipc]\nautomation = false\n',
            env_extra={"REDIWM_IPC_AUTOMATION": "0"})
        clients = []
        locker = None
        try:
            build_client(tmp)
            env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=wayland_display_name(tmp))
            with IPCClient(tmp, timeout=15) as ipc:
                assert "get_processes" in ipc.get_capabilities()
                assert ipc.query("get_processes")["processes"] == []
                for name in ("process-alpha", "process-beta"):
                    client = subprocess.Popen([str(tmp / "client"), "--app-id", name,
                        "--title", name], env=env, stdout=subprocess.DEVNULL)
                    clients.append(client)
                    ipc.wait_for("window_mapped", app_id=name)
                windows = {w["app_id"]: w for w in ipc.get_windows()}
                expected = {client.pid: windows[name]["id"] for name, client in
                            zip(("process-alpha", "process-beta"), clients)}
                result = ipc.query("get_processes")
                assert result["scope"] == "window_apps", result
                assert result["cpu_convention"] == "100 percent per logical CPU" and result["sample_ms"] >= 190, result
                assert {r["pid"] for r in result["processes"]} == set(expected), result
                for row in result["processes"]:
                    assert row["window_ids"] == [expected[row["pid"]]], row
                    assert row["running"] and row["start_ticks"] > 0 and row["rss_bytes"] > 0, row
                    assert row["cpu_percent"] >= 0, row
                # A second request on the same peer is refused while the
                # first worker owns its reply. A separate ordinary request
                # can still complete while sampling, proving dispatch lives.
                with IPCClient(tmp, timeout=15) as pending:
                    pending.sock.sendall((json.dumps({"version": 1, "id": "first", "command": "get_processes"})+"\n"+
                        json.dumps({"version": 1, "id": "busy", "command": "get_processes"})+"\n").encode())
                    replies = {r["id"]: r for r in (json.loads(pending.reader.readline()), json.loads(pending.reader.readline()))}
                    assert replies["busy"]["Err"] == "ProcessSampleBusy", replies
                    assert "Processes" in replies["first"]["Ok"], replies
                # Disconnect without waiting for the sample, then prove
                # a new peer can request genuine process rows again.
                with IPCClient(tmp, timeout=15) as gone:
                    gone.sock.sendall(b'{"version":1,"id":"gone","command":"get_processes"}\n')
                assert len(ipc.query("get_processes")["processes"]) == 2
                # No data after lock; a later ordinary unlock permits a
                # genuinely new sample rather than releasing a stale one.
                lock_dir = tmp / "lock-client"
                lock_dir.mkdir()
                compile_fixture(lock_dir)
                locker = subprocess.Popen([str(lock_dir / "fixture"), "lock"],
                    env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
                Observer(locker).expect("locked")
                try:
                    ipc.query("get_processes")
                except IPCError as exc:
                    assert "SessionLocked" in str(exc)
                else:
                    raise AssertionError("locked process sample not rejected")
                locker.stdin.write(b"unlock\n")
                locker.stdin.flush()
                assert locker.wait(timeout=5) == 0
                def unlocked():
                    try:
                        return ipc.query("get_processes")
                    except IPCError as exc:
                        assert "SessionLocked" in str(exc)
                assert len(wait_for(unlocked, "fresh process sample after unlock")["processes"]) == 2
                stop_process(clients.pop())
                ipc.wait_for("window_closed", window_id=windows["process-beta"]["id"])
                remaining = ipc.query("get_processes")["processes"]
                assert len(remaining) == 1 and remaining[0]["pid"] == clients[0].pid, remaining
        except BaseException:
            print((tmp / "compositor.log").read_text(errors="replace"))
            raise
        finally:
            if locker is not None:
                stop_process(locker)
            for client in clients:
                stop_process(client)
            stop_process(proc)
            log.close()


if __name__ == "__main__":
    assert os.environ.get("REDIWM_TEST_BACKEND") == "clint"
    check()
    print("PASS: actual native window process identities, CPU/RSS sample, busy/disconnect, lock and fresh sample")
