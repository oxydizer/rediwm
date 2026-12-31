#!/usr/bin/env python3
"""Clint's `get_services` in an ordinary session, against a private bus and a
stand-in for systemd: no bus, no systemd, loading, states, changes, a late
answer, a restart, a lock, and nothing asked once nobody wants to know."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from desktop_zoom import wait_for
from ipc_client import IPCClient, IPCError, spawn_compositor, stop_process
from native_scene.fake_systemd import Bus, Systemd
from wayland_test_socket import wayland_display_name
from wlr_protocols import compile_fixture

CONFIG = "[ipc]\nautomation = false\n[compositor]\nxwayland = false\n"
READS = {"Subscribe", "Unsubscribe", "ListUnits", "ListUnitFiles", "Get", "GetAll"}


def units():
    return {
        "alpha.service": ["Alpha", "active", "running", "enabled", 125000],
        "beta.service": ["Beta", "inactive", "dead", "disabled", 0],
        "gamma.service": ["Gamma", "failed", "failed", "static", 0],
        "resting.service": ["", None, "", "enabled", 0],
        "a.mount": ["No service", "active", "mounted", "static", 0],
    }


def run():
    with tempfile.TemporaryDirectory(prefix="clint-services-") as directory:
        tmp = Path(directory)
        bus = Bus(tmp)
        fakes = []
        fixture = Path(tempfile.mkdtemp(prefix="services-lock-"))
        compositor, log = spawn_compositor(tmp, renderer="pixman", config_content=CONFIG,
                                           env_extra={"REDIWM_IPC_AUTOMATION": "0", "DBUS_SYSTEM_BUS_ADDRESS": bus.address})
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                def ask():
                    try:
                        return ipc.query("get_services")
                    except IPCError as error:
                        return str(error)

                def summary(now=None):
                    now = now or ask()
                    return now if isinstance(now, str) else (now["available"], now["loading"], len(now["services"]))

                rows = lambda: {row["name"]: row for row in ask()["services"]}

                def systemd(content, **how):
                    fakes.append(Systemd(bus, content, **how))
                    return fakes[-1]

                assert ipc.query("capabilities").count("get_services") == 1
                # No bus at all, which is not the same as no services.
                assert summary() == summary() == "ServicesUnavailable"
                # A bus without systemd: known after a moment, and then no longer "loading".
                bus.start()
                assert summary() == (False, True, 0)
                wait_for(lambda: summary() == (False, False, 0), f"no systemd: {ask()}")

                # systemd comes and takes its time. Asking often asks it once,
                # and the desktop goes on.
                first = systemd(units(), hold=["ListUnits"])
                wait_for(lambda: summary() == (True, True, 0), f"loading: {ask()}")
                wait_for(lambda: first.held, "the list is asked for")
                for _ in range(20):
                    assert summary() == (True, True, 0)
                    ipc.get_state()
                assert first.count("ListUnits") == 1 and first.count("Subscribe") == 1, first.calls
                first.release()
                wait_for(lambda: summary() == (True, False, 4), f"the list: {ask()}")
                wait_for(lambda: ask()["timing_available"], "start times")
                now, found = ask(), rows()
                assert now["boot_us"] == 3500000 and not now["analyzing"] and not now["action_pending"] and now["status"] == "", now
                assert found["alpha.service"] == {"name": "alpha.service", "description": "Alpha", "active": "active", "sub": "running", "startup": "enabled",
                                                  "trigger": "alpha.socket", "activation_us": 125000, "editable": True}, found
                assert (found["beta.service"]["active"], found["beta.service"]["startup"], found["beta.service"]["activation_us"]) == ("inactive", "disabled", None)
                assert (found["gamma.service"]["active"], found["gamma.service"]["editable"]) == ("failed", False)
                # Not loaded is said, not passed off as stopped.
                assert (found["resting.service"]["description"], found["resting.service"]["startup"]) == ("Not loaded", "enabled")

                # A change is told by systemd, not asked for.
                asked = len(first.calls)
                first.changed("beta.service", "active", "running")
                wait_for(lambda: rows()["beta.service"]["active"] == "active", "the change")
                assert len(first.calls) == asked, first.calls[asked:]

                # It goes while a list is on its way: nothing old is told for the next one.
                first.hold.add("ListUnits")
                first.reloaded()
                wait_for(lambda: first.held, "a new list is asked for")
                assert summary() == (True, True, 4)
                first.leave()
                wait_for(lambda: summary() == (False, False, 0), f"systemd is gone: {ask()}")
                changed = units()
                changed["alpha.service"][1:3] = ["inactive", "dead"]
                # Back, but it refuses its list: that is said, and is no empty list.
                second = systemd(changed, refuse=["ListUnits"])
                wait_for(lambda: ask()["status"] == "org.example.Refused", f"the reason: {ask()}")
                for _ in range(3):
                    assert summary() == (True, False, 0) and ask()["status"] == "org.example.Refused" and not ask()["timing_available"], ask()
                assert second.count("ListUnits") == 1, "asking again does not insist"
                second.refuse.clear()
                second.reloaded()
                wait_for(lambda: summary() == (True, False, 4), f"it is back: {ask()}")
                assert rows()["alpha.service"]["active"] == "inactive"

                # Whoever asked may leave before the answer.
                with IPCClient(tmp, timeout=15) as left:
                    left.sock.sendall(b'{"version":1,"command":"get_services"}\n' * 3)
                assert summary()[0]

                compile_fixture(fixture)
                env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=wayland_display_name(tmp))
                lock = subprocess.Popen([str(fixture / "fixture"), "lock"], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
                assert lock.stdout.readline() == "locked\n"
                asked = len(second.calls)
                assert summary() == "SessionLocked" and len(second.calls) == asked
                lock.stdin.write("unlock\n")
                lock.stdin.flush()
                assert lock.wait(timeout=5) == 0
                assert summary()[0]

                # Nobody asks any more: systemd is let go, and hears nothing more.
                before = second.count("Unsubscribe")
                wait_for(lambda: second.count("Unsubscribe") == before + 1, "the lease ends", timeout=20)
                asked = len(second.calls)
                time.sleep(1)
                assert len(second.calls) == asked and set(first.calls + second.calls) <= READS, second.calls
                # Refresh the lease and use the private systemd connection only.
                wait_for(lambda: summary() == (True, False, 4), "fresh service snapshot")
                assert raw_mutation(ipc, "deferred")["Err"] == "UnsupportedServiceMode"
                assert raw_mutation(ipc, "on-demand")["Err"] == "ServiceHasNoTrigger"
                def settled_mode(expected):
                    status = ask()
                    return not (status["loading"] or status["analyzing"] or status["action_pending"]) and any(
                        unit["name"] == "beta.service" and unit["startup"] == expected and unit["active"] == "inactive"
                        for unit in status["services"])

                for mode, startup in (("on", "enabled"), ("disabled", "disabled")):
                    result = raw_mutation(ipc, mode)
                    assert "Ok" in result, result
                    wait_for(lambda: settled_mode(startup), f"startup mode did not become {startup}")
                assert second.count("EnableUnitFiles") == second.count("DisableUnitFiles") == 1
                assert second.count("Reload") == 2

                # The bus itself goes and comes back.
                bus.stop()
                wait_for(lambda: summary() == "ServicesUnavailable", f"the bus is gone: {ask()}")
                bus.start()
                systemd(units())
                wait_for(lambda: summary() == (True, False, 4), f"another bus: {ask()}")
        except BaseException:
            log.flush()
            sys.stderr.write(Path(log.name).read_text()[-3000:])
            raise
        finally:
            shutil.rmtree(fixture)
            stop_process(compositor)
            bus.stop()
            log.close()
    print("PASS: private systemd discovery, startup mode requests and lease expiry")


def raw_mutation(ipc, mode):
    return ipc.send_raw(json.dumps({"version": 1, "command": "set_service_mode", "params": {"service": "beta.service", "mode": mode}}))


if __name__ == "__main__":
    os.environ.setdefault("REDIWM_TEST_BACKEND", "clint")
    run()
