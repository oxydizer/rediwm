#!/usr/bin/env python3
"""Clint's login screen and the real rediwm-dm, in private.

rediwm-dm runs unprivileged in `--test` mode, with its own workers, PAM and
descriptors, as in `tests/dm.py`. The accounts, the PAM stack, the displays and
the input exist only here. A session inherits nothing but stdio and its
connection from rediwm-dm, so the wrapper that it starts as the greeter fetches
the simulated machine from this test, and then becomes the login screen."""
import argparse
import json
import os
from pathlib import Path
import select
import socket
import struct
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE), str(HERE.parent)]
import dm
from greeter import DOWN, ENTER, ESCAPE, Greeter, KEYBOARD, MOUSE, Machine, build_driver, field, publish
from settings_app import Displays, wait

PASSWORD, CODE = "right", "code"

WRAPPER = '''#!/usr/bin/env python3
import json, os, socket
machine = socket.socket(socket.AF_UNIX, socket.SOCK_SEQPACKET)
machine.connect({path!r})
data, fds, flags, _ = socket.recv_fds(machine, 65536, 32)
order = json.loads(data)
env = dict(order["env"], REDIWM_GREETER_FD=os.environ["REDIWM_GREETER_FD"])
assert not [name for name in os.environ if name in ("NOTIFY_SOCKET", "REDIWM_DM_READY_FD")]
for fd, names in zip(fds, order["names"], strict=True):
    os.set_inheritable(fd, True)
    env.update((name, str(fd)) for name in names)
os.execve(order["command"][0], order["command"], env)
'''

# Asks a second question, as a code from a telephone would.
MODULE = r'''
#define PAM_SM_AUTH
#include <security/pam_modules.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
int pam_sm_setcred(pam_handle_t *pam, int flags, int argc, const char **argv) { (void)pam, (void)flags, (void)argc, (void)argv; return PAM_SUCCESS; }
int pam_sm_authenticate(pam_handle_t *pam, int flags, int argc, const char **argv) {
  (void)flags;
  const struct pam_conv *conv;
  if (argc != 1 || access(argv[0], F_OK)) return PAM_IGNORE;
  if (pam_get_item(pam, PAM_CONV, (const void **)&conv) != PAM_SUCCESS) return PAM_AUTH_ERR;
  struct pam_message question = {PAM_PROMPT_ECHO_ON, "Code:"};
  const struct pam_message *questions = &question;
  struct pam_response *answer = NULL;
  if (conv->conv(1, &questions, &answer, conv->appdata_ptr) != PAM_SUCCESS || !answer || !answer->resp) return PAM_AUTH_ERR;
  int right = !strcmp(answer->resp, "CODE");
  free(answer->resp);
  free(answer);
  return right ? PAM_SUCCESS : PAM_AUTH_ERR;
}
'''


class Process:
    """A process that somebody else started and waits for."""

    def __init__(self, pid):
        self.pid, self.fd, self.returncode = pid, os.pidfd_open(pid), None

    def poll(self):
        return "gone" if select.select([self.fd], [], [], 0)[0] else None


class Screen(Greeter):
    """The login screen that rediwm-dm started, on a machine of its own."""

    def __init__(self, listener, root, binary, driver, log, **claims):
        Machine.__init__(self, root)
        self.log = log
        listener.settimeout(15)
        wrapper, _ = listener.accept()
        pid = struct.unpack("3i", wrapper.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))[0]
        handed = [*self.handed, self.storage]
        env = dict(self.env, **claims, LD_PRELOAD=str(driver), XDG_DATA_DIRS=str(root.parent / "sessions"),
                   REDIWM_TEST_ACCOUNTS=f"carol:{os.getuid() - 1} alice:{os.getuid()} bob:{os.getuid() + 1}")
        names = [[name for name, value in env.items() if name.endswith("_FD") and value == str(item.fileno())] for item in handed]
        assert all(names)
        order = dict(command=[str(binary), "--seat-card", "/dev/dri/fixture-only"], env=env, names=names)
        self.process = Process(pid)
        socket.send_fds(wrapper, [json.dumps(order).encode()], [item.fileno() for item in handed])
        for item in (wrapper, *self.handed):
            item.close()
        self.displays = Displays(self.control)
        self.displays.start()
        self.seen("enabled", 2)


class Service(dm.Fixture):
    """rediwm-dm with accounts, sessions and a PAM stack that exist only here."""

    def __init__(self, root):
        self.machines = socket.socket(socket.AF_UNIX, socket.SOCK_SEQPACKET)
        self.machines.bind(str(root / "machines"))
        self.machines.listen()
        self.notify = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
        self.notify.setsockopt(socket.SOL_SOCKET, socket.SO_PASSCRED, 1)
        self.notify.bind(str(root / "notify"))
        super().__init__("native", greeter_command=root / "greeter", env={"NOTIFY_SOCKET": str(root / "notify")})
        wrapper = root / "greeter"
        wrapper.write_text(WRAPPER.format(path=str(root / "machines")))
        wrapper.chmod(0o755)
        (root / "code.c").write_text(MODULE.replace('"CODE"', json.dumps(CODE)))
        subprocess.run(["cc", "-shared", "-fPIC", "-Wall", "-Wextra", "-Werror", root / "code.c", "-o", root / "code.so", "-lpam"], check=True)
        # As in the parent, with a password that can be typed, a wait and a code.
        self.script("check-password", f"""#!/usr/bin/env python3
import os, sys, time
given = sys.stdin.buffer.read().rstrip(b"\\0")
open({str(self.path("checking"))!r}, "a").write(os.environ["PAM_USER"] + "\\n")
while os.path.exists({str(self.path("hold-check"))!r}):
    time.sleep(.02)
sys.exit(given != {PASSWORD.encode()!r})
""")
        stack = self.path("pam.d/rediwm-dm")
        lines = stack.read_text().splitlines(keepends=True)
        lines.insert(2, f"auth [success=ok ignore=ignore default=die] {root}/code.so {self.path('ask-code')}\n")
        stack.write_text("".join(lines))
        for name in ("alpha", "beta"):
            self.path(f"share/wayland-sessions/{name}.desktop").write_text(
                f"[Desktop Entry]\nName={name.title()}\nExec=sh -c \"echo {name} > {self.tmp}/chosen; exec {self.tmp}/run-session\"\nType=Application\n")
        (root / "sessions").symlink_to(self.path("share"))
        for name in ("rediwm", "crash", "quoted"):
            self.path(f"share/wayland-sessions/{name}.desktop").unlink()

    def checks(self):
        """Whose password PAM was asked about."""
        return self.path("checking").read_text().split() if self.path("checking").exists() else []

    def readiness(self, seconds):
        """What rediwm-dm told its manager, and as whom."""
        if not select.select([self.notify], [], [], seconds)[0]:
            return None
        message, ancillary, _, _ = self.notify.recvmsg(4096, socket.CMSG_SPACE(12))
        assert b"READY=1\n" in message, message
        assert struct.unpack("3i", ancillary[0][2]) == (self.proc.pid, os.getuid(), os.getgid())
        return True

    def nobody_in(self):
        """No session, and still the same login screen."""
        text = self.log_path.read_text(errors="replace")
        assert not self.path("session.pid").exists() and not self.path("chosen").exists(), text
        for trouble in ("dropping the greeter", "greeter exited", "out of order", "panic", "unexpected"):
            assert trouble not in text, text


def check_shipped(binary, driver, root):
    """The program itself never says that it is ready, whoever claims a test."""
    root.mkdir()
    with Service(root) as service:
        screen = Screen(service.machines, root / "one", binary, driver, service.log_path, dm_test="1", test="1", REDIWM_TEST="1", REDIWM_DM_TEST="1")
        screen.plug(KEYBOARD, MOUSE)
        assert not service.readiness(1.5), "ready outside the test build"
        # It is usable, though.
        screen.settled()
        screen.type("wrong")
        screen.key(ENTER)
        service.wait(lambda: service.checks() == ["carol"], "the password is checked")
        service.nobody_in()


def check_other_peer(binary, driver, root):
    """Not even the test build tells another process of this user."""
    greeter = Greeter(binary, driver, root)
    greeter.plug(MOUSE)
    greeter.settled()
    assert greeter.service.quiet(1), "ready was reported to somebody else"
    greeter.service.sock.close()
    greeter.ended()


def check(binary, driver, root):
    root.mkdir()
    with Service(root) as service:
        machine = lambda name: Screen(service.machines, root / name, binary, driver, service.log_path)
        # As "alice" has it, everything is larger. The modes are the same.
        (root / "one").mkdir(mode=0o700)
        publish(root / "one",
                outputs=[("NATIVE-1", "Fixture 1", 1280, 800, 1.5), ("NATIVE-2", "Fixture 2", 1024, 768, 1.5)])
        screen = machine("one")
        key = screen.key

        # Shown is not usable, and a keyboard alone is not all of it.
        assert not service.readiness(.7), "ready without input"
        screen.plug(KEYBOARD)
        assert not service.readiness(.5), "ready without a pointer"
        # All of it, but the displays do not show the account's layout yet.
        screen.settled()
        screen.displays.showing.clear()
        key(DOWN)
        time.sleep(.3)
        screen.plug(MOUSE)
        assert not service.readiness(.7), "ready before it was shown"
        service.nobody_in()
        screen.displays.showing.set()
        assert service.readiness(5), "never ready"
        service.wait(lambda: "greeter-operational boottime=" in service.log_path.read_text(), "the daemon's own mark")
        assert not service.readiness(.5), "ready twice"
        screen.settled()

        # A wrong password.
        screen.type("wrong")
        key(ENTER)
        service.wait(lambda: service.checks() == ["alice"], "the password is checked")
        time.sleep(2)  # The pause after a wrong one.
        service.nobody_in()

        # Given up while PAM is busy. It says yes afterwards, to nobody.
        service.path("hold-check").touch()
        screen.type(PASSWORD)
        key(ENTER)
        service.wait(lambda: service.checks() == ["alice"] * 2, "the password is checked")
        screen.leave_seat()
        screen.return_seat()
        waiting = field(screen.settled())
        service.path("hold-check").unlink()
        wait(lambda: field(screen.settled()) != waiting, "the late answer")
        service.nobody_in()

        # Given up at the next question, with half an answer.
        service.path("ask-code").touch()
        screen.type(PASSWORD)
        key(ENTER)
        service.wait(lambda: service.checks() == ["alice"] * 3, "the password is checked")
        screen.settled()
        screen.type(CODE[:2])
        key(ESCAPE)
        screen.settled()
        service.nobody_in()

        # And in.
        service.path("session-hold").touch()
        screen.type(PASSWORD)
        key(ENTER)
        service.wait(lambda: service.checks() == ["alice"] * 4, "the password is checked")
        screen.settled()
        screen.type(CODE)
        service.nobody_in()
        key(ENTER)
        service.wait_file("session-started.txt")
        assert service.path("chosen").read_text() == "alpha\n"
        log = service.log_path.read_text(errors="replace")
        assert "greeter exited (wait status 0)" in log, log
        for trouble in ("panic", "leak", "dropping", "lost", "hung up", PASSWORD, "timed out"):
            assert trouble not in log, log
        assert screen.process.poll() == "gone" and screen.displays.events[-1] == ("released", 0)
        env = dict(line.split("=", 1) for line in service.path("session-env.txt").read_text().splitlines() if "=" in line)
        assert env["USER"] == "alice" and "REDIWM_GREETER_FD" not in env and "LD_PRELOAD" not in env, env
        assert "alpha" in (root / "one/state/rediwm/greeter.state").read_text(), "the last answer was lost"
        assert not service.readiness(.2)

        # Out again: another login screen, which needs a display to be ready.
        service.path("session-hold").unlink()
        screen = machine("two")
        screen.kept[0].sendall(b"0")
        screen.seen("disabled", 2)
        screen.plug(KEYBOARD, MOUSE)
        assert not service.readiness(.7), "ready without a display"
        screen.kept[0].sendall(b"2")
        assert service.readiness(5), "never ready"

        # A session that PAM does not open leads back to a login screen.
        for name in ("session.pid", "chosen"):
            service.path(name).unlink()
        service.path("ask-code").unlink()
        screen.type(PASSWORD)
        screen.key(ENTER)
        service.wait(lambda: "cannot open the session" in service.log_path.read_text(), "carol's session is refused")
        machine("three")
        assert service.checks()[-1] == "carol" and not service.path("session.pid").exists() and not service.path("chosen").exists()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("binary", type=Path, help="rediwm-native-greeter")
    parser.add_argument("test_binary", type=Path, help="rediwm-native-greeter-dm-test")
    args = parser.parse_args()
    assert os.getuid() != 0, "rediwm-dm --test refuses root"
    os.umask(0o022)
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        driver = build_driver(root)
        test_binary = args.test_binary.resolve(strict=True)
        try:
            check_shipped(args.binary.resolve(strict=True), driver, root / "shipped")
            check_other_peer(test_binary, driver, root / "peer")
            check(test_binary, driver, root / "test")
        finally:
            Machine.stop_all()
    print(f"{args.test_binary}: signed in through the real rediwm-dm, with accounts and displays that do not exist")


if __name__ == "__main__":
    main()
