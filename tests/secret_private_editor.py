"""Noninstalled process test. No listener, display, session or persistent store."""
from contextlib import ExitStack
import os
from pathlib import Path
import resource
import socket
import struct
import subprocess
import sys
import tempfile

KEYS = list(range(16, 26)) * 3
GENERATION = 481


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def spawn(stack, binary, role, mode, generation, descriptors, lock_pages=None):
    def limit():
        size = resource.getpagesize() * lock_pages
        resource.setrlimit(resource.RLIMIT_MEMLOCK, (size, size))

    child = subprocess.Popen(
        [binary, "--synthetic-" + role, mode, str(generation), *map(str, descriptors)],
        stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        env={}, close_fds=True, pass_fds=descriptors,
        preexec_fn=limit if lock_pages is not None else None,
    )

    def reap():
        if child.poll() is None:
            child.kill()
        child.communicate(timeout=5)

    stack.callback(reap)
    return child


def finish(child, expected):
    out, err = child.communicate(timeout=5)
    require(not out and not err, "unexpected child output")
    require(child.returncode == expected, f"unexpected exit {child.returncode}, expected {expected}")


def receive(host, expected):
    data = b""
    while len(data) < len(expected):
        part = host.recv(len(expected) - len(data))
        require(part, "missing mask reply")
        data += part
    require(data == expected, "unexpected editor metadata")


def attempt(binary, mode, keys, terminal, editor_rc=2, worker_rc=5, *,
            stale=False, lock_pages=None, drop=False, worker_lost=False):
    with ExitStack() as stack:
        host, editor = socket.socketpair()
        stack.enter_context(host)
        stack.enter_context(editor)
        host.settimeout(5)
        reader, writer = os.pipe()
        guard, extra = os.pipe()
        os.set_inheritable(extra, True)
        try:
            worker_generation = 0 if worker_lost else GENERATION + int(stale)
            worker = spawn(stack, binary, "worker", mode, worker_generation, (reader,))
            helper = spawn(stack, binary, "editor", mode, GENERATION,
                           (editor.fileno(), writer), lock_pages)
        finally:
            for fd in (reader, writer, extra):
                os.close(fd)
            editor.close()

        # Even an explicitly inheritable unrelated writer must not reach either exec.
        try:
            os.set_blocking(guard, False)
            require(os.read(guard, 1) == b"", "ambient descriptor inherited")
        finally:
            os.close(guard)

        if worker_lost:
            require(worker.wait(timeout=5) == 2, "worker did not retire")
        if lock_pages != 0:
            counts = [0, 0]
            field = 0
            receive(host, bytes(3))
            for seq, key in enumerate(keys, 1):
                packet = struct.pack("<HH", seq, key)
                host.sendall(packet[:1])
                host.sendall(packet[1:])
                if key == 15:
                    field = 1
                elif key == 14:
                    counts[field] = max(0, counts[field] - 1)
                else:
                    counts[field] += 1
                receive(host, bytes([field, *[min(n, 24) for n in counts]]))
            if drop:
                host.close()
            else:
                host.sendall(terminal(len(keys) + 1))
                host.shutdown(socket.SHUT_WR)
                if editor_rc == 0 or worker_lost:
                    receive(host, bytes([2, 0, 0]))
        finish(helper, editor_rc)
        if not drop:
            require(host.recv(1) == b"", "control still open or unexpected payload")
        finish(worker, worker_rc)


def key(code):
    return lambda seq: struct.pack("<HH", seq, code)


def custody(binary):
    with ExitStack() as stack:
        host, control = socket.socketpair()
        stack.enter_context(host)
        stack.enter_context(control)
        datagram, other = socket.socketpair(type=socket.SOCK_DGRAM)
        stack.enter_context(datagram)
        stack.enter_context(other)
        reader, writer = os.pipe()
        stack.callback(os.close, reader)
        stack.callback(os.close, writer)
        for role, fds in (
            ("worker", (writer,)),
            ("editor", (control.fileno(), reader)),
            ("editor", (datagram.fileno(), writer)),
            ("editor", (writer, control.fileno())),
        ):
            finish(spawn(stack, binary, role, "unlock", GENERATION, fds), 2)
        finish(spawn(stack, binary, "editor", "unlock", 0, (control.fileno(), writer)), 2)


def run(binary):
    custody(binary)
    enter = key(28)
    attempt(binary, "setup", KEYS + [15] + KEYS, enter, 0, 0)
    attempt(binary, "unlock", [25, 14] + KEYS, enter, 0, 0)
    attempt(binary, "unlock", KEYS, enter, 0, 4, stale=True)
    attempt(binary, "setup", KEYS, enter)
    attempt(binary, "setup", KEYS + [15] + KEYS[:-1] + [16], enter)
    attempt(binary, "setup", [16, 15, 16], enter)
    attempt(binary, "unlock", KEYS, key(15))
    attempt(binary, "unlock", [], enter)
    attempt(binary, "unlock", KEYS, key(1))
    attempt(binary, "unlock", KEYS, key(65535))
    attempt(binary, "unlock", KEYS, lambda seq: enter(seq - 1))
    attempt(binary, "unlock", KEYS, lambda seq: enter(seq) * 2)
    attempt(binary, "unlock", KEYS, lambda seq: enter(seq) + b"x")
    for n in range(4):
        attempt(binary, "unlock", KEYS, lambda seq: enter(seq)[:n])
    attempt(binary, "unlock", KEYS, enter, drop=True)
    attempt(binary, "unlock", KEYS, enter, worker_rc=2, worker_lost=True)
    attempt(binary, "unlock", [], enter, 3, lock_pages=0)
    # Both fields and the key packet fit, but the submission allocation cannot.
    attempt(binary, "unlock", KEYS, enter, 3, lock_pages=3)
    attempt(binary, "unlock", [16] * 1024, key(16))
    print("private editor: 22 isolated exec pairs and 5 invalid grants passed")


if __name__ == "__main__":
    executable = str(Path(sys.argv[1]).resolve(strict=True))
    with tempfile.TemporaryDirectory(prefix="redi-editor-") as scratch:
        os.chdir(scratch)
        run(executable)
        require(not os.listdir(), "unexpected persistence")
