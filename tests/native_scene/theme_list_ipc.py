#!/usr/bin/env python3
"""Clint's `theme.list` in an ordinary session: order, precedence, broken
packs, packs that come and go, and what is active for a missing pack or a
preview. Looking happens off the event loop. Disposable directories on a
private simulated display, no host session."""
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from desktop_zoom import wait_for
from ipc_client import IPCClient, spawn_compositor, stop_process
from wayland_test_socket import wayland_display_name
from wlr_protocols import compile_fixture

CONFIG = '[ipc]\nautomation = false\n[compositor]\nxwayland = false\n[theme]\nbase = "{}"\n'
LIST = b'{"version":1,"id":"list","command":"theme.list"}\n'

# Holds up the read of the pack "held" for as long as the test has the gate, a
# pipe, open. Only this fixture's desktop has it.
GATE = r"""
#define _GNU_SOURCE
#include <dlfcn.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
static int gated(const char *symbol, const char *path, int flags, int mode) {
  int (*real)(const char *, int, ...) = (int (*)(const char *, int, ...))dlsym(RTLD_NEXT, symbol);
  const char *tail = "/held/theme.toml";
  size_t size = strlen(path), end = strlen(tail);
  if (size > end && !strcmp(path + size - end, tail)) {
    int gate = real(getenv("REDIWM_TEST_THEME_GATE"), O_RDONLY | O_CLOEXEC);
    char byte;
    if (gate >= 0) {
      while (read(gate, &byte, 1) > 0) {}
      close(gate);
    }
  }
  return real(path, flags, mode);
}
int open(const char *path, int flags, ...) {
  va_list args;
  va_start(args, flags);
  int mode = va_arg(args, int);
  va_end(args);
  return gated("open", path, flags, mode);
}
int open64(const char *path, int flags, ...) {
  va_list args;
  va_start(args, flags);
  int mode = va_arg(args, int);
  va_end(args);
  return gated("open64", path, flags, mode);
}
"""


def pack(root, name, title, version="1", more=""):
    (root / name).mkdir(parents=True)
    (root / name / "theme.toml").write_text(f'[meta]\nname = "{title}"\nversion = "{version}"\n{more}')


def run():
    with tempfile.TemporaryDirectory(prefix="clint-themes-") as directory:
        tmp = Path(directory)
        user, system = tmp / "data/rediwm/themes", tmp / "system/rediwm/themes"
        pack(user, "zebra", "Zebra", "2.1")
        pack(user, "apple", "Apple")
        pack(user, "shared", "Mine")
        pack(system, "shared", "Theirs")
        pack(system, "mango", "Mango")
        pack(user, "redi-blue", "My own blue")  # over the built-in one
        # None of these is a pack.
        (user / "empty").mkdir()
        pack(user, "broken", "Broken", more="[theme]\nno equals sign\n")
        pack(user, "newer", "Newer", more="format = 2\n")
        pack(user, "other-id", "Other", more='id = "another"\n')
        pack(user, ".hidden", "Hidden")
        (user / "loose.toml").write_text('[meta]\nname = "Loose"\n')
        fixture = Path(tempfile.mkdtemp(prefix="themes-lock-"))
        gate = tmp / "gate"
        (tmp / "gate.c").write_text(GATE)
        subprocess.run(["cc", "-shared", "-fPIC", "-Wall", "-Wextra", "-Werror", str(tmp / "gate.c"), "-o", str(tmp / "gate.so"), "-ldl"], check=True)
        compositor, log = spawn_compositor(tmp, renderer="pixman", config_content=CONFIG.format("zebra"),
                                           env_extra={"REDIWM_IPC_AUTOMATION": "0", "XDG_DATA_HOME": str(tmp / "data"), "XDG_DATA_DIRS": str(tmp / "system"),
                                                      "REDIWM_TEST_PRELOAD": str(tmp / "gate.so"), "REDIWM_TEST_THEME_GATE": str(gate)})
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                config = Path(ipc.query("get_config_status")["config_path"])
                base = config.read_text()
                legacy = config.parent / "themes"
                legacy.mkdir()
                (legacy / "Old Look.toml").write_text('[theme]\nfont_size = 15\n')
                (legacy / "zebra.toml").write_text('[meta]\nname = "Old zebra"\n')

                listed = lambda client=ipc: client.query("theme.list")
                ids = lambda: [row["id"] for row in listed()["packs"]]
                active = lambda: listed()["active"]

                def ask(action):
                    reply = ipc.send_raw(json.dumps({"version": 1, "id": 7, "command": "settings_action", "params": {"action": action}}))
                    assert "Ok" in reply, (action, reply)

                assert ipc.query("capabilities").count("theme.list") == 1
                first = listed()
                assert first["active"] == "zebra", first
                rows = {row["id"]: row for row in first["packs"]}
                assert len(rows) == len(first["packs"]), "each ID once"
                # The user's own by name, then the old presets, the system's, the built-in ones.
                assert [row["id"] for row in first["packs"]][:6] == ["apple", "redi-blue", "shared", "zebra", "old-look", "mango"], first
                assert {"rediwm-dark", "rediwm-light"} <= set(rows) and not {"empty", "broken", "newer", "other-id", "another", ".hidden", "loose"} & set(rows), rows
                assert rows["zebra"] == {"id": "zebra", "name": "Zebra", "version": "2.1", "user_installed": True}, "no path is told"
                assert rows["shared"]["name"] == "Mine" and rows["shared"]["user_installed"]
                assert rows["redi-blue"]["name"] == "My own blue" and rows["redi-blue"]["user_installed"]
                assert rows["old-look"]["name"] == "Old Look" and not rows["old-look"]["user_installed"]
                assert not rows["mango"]["user_installed"] and not rows["rediwm-dark"]["user_installed"]
                assert listed() == first == listed(), "the order stays"

                # Packs that come and go are seen by the next request.
                pack(user, "banana", "Banana")
                assert ids()[:2] == ["apple", "banana"]
                shutil.rmtree(user / "banana")
                shutil.rmtree(user / "shared")
                now = {row["id"]: row for row in listed()["packs"]}
                assert "banana" not in now and now["shared"]["name"] == "Theirs" and not now["shared"]["user_installed"], now

                # A choice is active once it is applied. A missing one has a stand-in
                # until it is installed, and the file keeps what was asked for.
                config.write_text(CONFIG.format("later"))
                wait_for(lambda: active() == "rediwm-dark", "the stand-in")
                pack(user, "later", "Later")
                assert "later" in ids() and active() == "rediwm-dark"
                ask({"reload_theme": {}})
                wait_for(lambda: active() == "later", "the pack that was asked for")
                assert 'base = "later"' in config.read_text()
                config.write_text(base)
                wait_for(lambda: active() == "zebra", "the first choice")

                # A preview's pack is active while it is shown, and never saved.
                saved = (config.read_bytes(), config.stat().st_mtime_ns)
                ask({"preview": base.replace('"zebra"', '"apple"')})
                wait_for(lambda: active() == "apple", "the preview")
                ask({"end_preview": {}})
                wait_for(lambda: active() == "zebra", "the saved one")
                assert (config.read_bytes(), config.stat().st_mtime_ns) == saved

                # What is no file is no pack, whether or not anybody ever writes to it:
                # not here, and not where the config is read or a theme picked.
                for name in ("pipe", "link", "socket", "folder", "device"):
                    (user / name).mkdir()
                os.mkfifo(user / "pipe/theme.toml")
                (user / "link/theme.toml").symlink_to(user / "pipe/theme.toml")
                (user / "folder/theme.toml").mkdir()
                (user / "device/theme.toml").symlink_to("/dev/zero")
                (user / "elsewhere.txt").write_text('[meta]\nname = "Linked"\n')
                pack(user, "linked", "Linked")
                (user / "linked/theme.toml").unlink()
                (user / "linked/theme.toml").symlink_to(user / "elsewhere.txt")
                with socket.socket(socket.AF_UNIX) as listener:
                    listener.bind(str(user / "socket/theme.toml"))
                    started = time.monotonic()
                    assert {"zebra", "linked"} <= set(ids()) and not {"pipe", "link", "socket", "folder", "device"} & set(ids())
                    config.write_text(CONFIG.format("apple"))
                    wait_for(lambda: active() == "apple", "another choice", timeout=5)
                    config.write_text(CONFIG.format("pipe"))
                    wait_for(lambda: active() == "rediwm-dark", "the stand-in for a pipe", timeout=5)
                    ask({"preview": base})
                    wait_for(lambda: active() == "zebra", "a preview", timeout=5)
                    config.write_text(base)
                    wait_for(lambda: "zebra" in config.read_text() and active() == "zebra", "the first choice", timeout=5)
                    assert time.monotonic() - started < 10
                for name in ("pipe", "link", "socket", "folder", "device", "linked"):
                    shutil.rmtree(user / name)

                # A read that takes its time holds up only the answer.
                pack(user, "held", "Held")
                os.mkfifo(gate)
                compile_fixture(fixture)
                with IPCClient(tmp, timeout=15) as slow, IPCClient(tmp, timeout=15) as left:
                    slow.sock.sendall(LIST)
                    writer = gate.open("wb")  # returns once the read waits
                    left.sock.sendall(LIST)
                    for _ in range(3):
                        ipc.get_state()
                    slow.sock.sendall(LIST + LIST)
                    refused = ipc.send_raw(LIST.decode())
                    assert refused == {"id": "list", "Err": "Busy"}, refused
                    left.sock.close()
                    slow.sock.setblocking(False)
                    try:
                        raise AssertionError(slow.sock.recv(100))
                    except BlockingIOError:
                        slow.sock.settimeout(15)
                    gate.unlink()
                    writer.close()
                    lines = slow.sock.makefile()
                    for _ in range(3):
                        assert "held" in [row["id"] for row in json.loads(lines.readline())["Ok"]["ThemePacks"]["packs"]]
                assert "held" in ids()

                # Locked before the answer: it is not given.
                os.mkfifo(gate)
                ipc.sock.sendall(LIST)
                writer = gate.open("wb")
                env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=wayland_display_name(tmp))
                lock = subprocess.Popen([str(fixture / "fixture"), "lock"], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
                assert lock.stdout.readline() == "locked\n"
                gate.unlink()
                writer.close()
                answers = ipc.sock.makefile()
                assert json.loads(answers.readline()) == {"id": "list", "Err": "SessionLocked"}
                ipc.sock.sendall(LIST)
                assert json.loads(answers.readline()) == {"id": "list", "Err": "SessionLocked"}
                shutil.rmtree(user / "held")
                lock.stdin.write("unlock\n")
                lock.stdin.flush()
                assert lock.wait(timeout=5) == 0
                assert active() == "zebra"
        except BaseException:
            log.flush()
            sys.stderr.write(Path(log.name).read_text()[-3000:])
            raise
        finally:
            shutil.rmtree(fixture)
            stop_process(compositor)
            log.close()
    print("PASS: theme packs, listed off the event loop")


if __name__ == "__main__":
    os.environ.setdefault("REDIWM_TEST_BACKEND", "clint")
    run()
