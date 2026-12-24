#!/usr/bin/env python3
"""Deterministic GLX + managed recording workload in a disposable KMS session.

Only the hardware harness can supply the inherited connected IPC channel.
Use X11 protocol requests, not host-wide keyboard/mouse injection. Record
actual timing/counts and fail on missing windows, recording, or receipt.
"""
from __future__ import annotations

import argparse
import ctypes as C
import os
from pathlib import Path
import re
import shutil
import socket
import subprocess
import time


def wait_for(predicate, label, seconds=8):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(0.05)
    raise RuntimeError(label)


class Control:
    def __init__(self, fd):
        self.socket = socket.socket(fileno=fd)
        self.socket.settimeout(8)

    def ask(self, command):
        self.socket.sendall(command.encode("ascii"))
        reply = self.socket.recv(4097)
        if not reply or len(reply) > 4096:
            raise RuntimeError("invalid benchmark IPC reply")
        return reply.decode("utf-8")

    def expect(self, command):
        reply = self.ask(command)
        if reply != "ok":
            raise RuntimeError(f"{command}: {reply}")

    def recording(self):
        state, receipt = self.ask("record-status").split()
        return state, int(receipt)


class X11:
    """Minimal Xlib client: only query/move the one private test window."""
    def __init__(self, display):
        self.lib = C.CDLL("libX11.so.6")
        ptr, win = C.c_void_p, C.c_ulong
        def bind(name, args, result):
            fn = getattr(self.lib, name)
            fn.argtypes, fn.restype = args, result
            return fn
        self.open = bind("XOpenDisplay", [C.c_char_p], ptr)
        self.close = bind("XCloseDisplay", [ptr], C.c_int)
        self.root_window = bind("XDefaultRootWindow", [ptr], win)
        self.query = bind("XQueryTree", [ptr, win, C.POINTER(win), C.POINTER(win), C.POINTER(C.POINTER(win)), C.POINTER(C.c_uint)], C.c_int)
        self.fetch = bind("XFetchName", [ptr, win, C.POINTER(ptr)], C.c_int)
        self.free = bind("XFree", [ptr], C.c_int)
        self.move = bind("XMoveWindow", [ptr, win, C.c_int, C.c_int], C.c_int)
        self.flush = bind("XFlush", [ptr], C.c_int)
        self.geometry = bind("XGetGeometry", [ptr, win, C.POINTER(win), C.POINTER(C.c_int), C.POINTER(C.c_int), C.POINTER(C.c_uint), C.POINTER(C.c_uint), C.POINTER(C.c_uint), C.POINTER(C.c_uint)], C.c_int)
        self.display = self.open(display.encode())
        if not self.display:
            raise RuntimeError("cannot connect to the private Xwayland display")
        self.root = self.root_window(self.display)

    def find_gears(self):
        root, parent = C.c_ulong(), C.c_ulong()
        children = C.POINTER(C.c_ulong)()
        count = C.c_uint()
        if not self.query(self.display, self.root, C.byref(root), C.byref(parent), C.byref(children), C.byref(count)):
            return None
        matches = []
        try:
            for window in children[:count.value]:
                name = C.c_void_p()
                if self.fetch(self.display, window, C.byref(name)) and name.value:
                    try:
                        if C.string_at(name).lower() == b"glxgears":
                            matches.append(window)
                    finally:
                        self.free(name)
        finally:
            if children:
                self.free(C.cast(children, C.c_void_p))
        if len(matches) > 1:
            raise RuntimeError("ambiguous private GLX test window")
        return matches[0] if matches else None

    def box(self, window):
        root = C.c_ulong()
        x, y = C.c_int(), C.c_int()
        width, height, border, depth = (C.c_uint() for _ in range(4))
        if not self.geometry(self.display, window, C.byref(root), C.byref(x), C.byref(y), C.byref(width), C.byref(height), C.byref(border), C.byref(depth)):
            raise RuntimeError("GLX window geometry unavailable")
        return x.value, y.value, width.value, height.value

    def position(self, window, x, y):
        self.move(self.display, window, x, y)
        self.flush(self.display)


def points(seconds, hz, dx, dy):
    # Integer arithmetic: a continuous four-second rectangle, repeating at
    # the same sample count. No randomized events or cumulative sleep drift.
    period = hz * 4
    for index in range(seconds * hz):
        leg, step = divmod(index % period, hz)
        x = (step * dx // hz if leg == 0 else dx if leg == 1 else dx - step * dx // hz if leg == 2 else 0)
        y = (0 if leg == 0 else step * dy // hz if leg == 1 else dy if leg == 2 else dy - step * dy // hz)
        yield 32 + x, 32 + y


def move_phase(x11, window, seconds, hz, dx, dy, gears):
    start = time.monotonic()
    worst = 0.0
    count = 0
    last = None
    for count, (x, y) in enumerate(points(seconds, hz, dx, dy), 1):
        due = start + (count - 1) / hz
        time.sleep(max(0, due - time.monotonic()))
        if gears.poll() is not None:
            raise RuntimeError("glxgears exited during movement")
        delay = time.monotonic() - due
        worst = max(worst, delay)
        if delay > 0.250:
            raise RuntimeError(f"movement schedule missed by {delay:.3f}s")
        x11.position(window, x, y)
        last = (x, y)
    time.sleep(max(0, start + seconds - time.monotonic()))
    wait_for(lambda: x11.box(window)[:2] == last, "X11 movement did not settle", 2)
    print(f"workload-move seconds={seconds} hz={hz} requests={count} worst_late_ms={worst*1000:.3f} elapsed_ms={(time.monotonic()-start)*1000:.3f}", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--fd", type=int, required=True)
    parser.add_argument("--runtime", type=Path, required=True)
    parser.add_argument("--gears-log", type=Path, required=True)
    args = parser.parse_args()
    control = Control(args.fd)
    x11 = None
    gears = None
    started = False
    try:
        reply = control.ask("info").splitlines()
        if len(reply) != 4 or reply[0] != "ok" or not re.fullmatch(r":\d+", reply[1]):
            raise RuntimeError(f"private X11 endpoint unavailable: {reply[:1]}")
        authority = Path(reply[2]).resolve(strict=True)
        if not authority.is_relative_to(args.runtime.resolve(strict=True)):
            raise RuntimeError("refusing non-private Xauthority")
        os.environ["DISPLAY"] = reply[1]
        os.environ["XAUTHORITY"] = str(authority)
        executable = shutil.which("glxgears")
        if executable is None:
            raise RuntimeError("glxgears is required")
        x11 = X11(reply[1])
        with args.gears_log.open("wb") as log:
            prefix = [shutil.which("stdbuf"), "-oL"] if shutil.which("stdbuf") else []
            gears = subprocess.Popen([*prefix, executable, "-info", "-geometry", "320x240+32+32"], stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT, close_fds=True)
            window = wait_for(x11.find_gears, "GLX window did not map")
            _, _, width, height = x11.box(window)
            _, _, screen_w, screen_h = x11.box(x11.root)
            dx, dy = min(240, screen_w - width - 64), min(120, screen_h - height - 64)
            if dx < 64 or dy < 32:
                raise RuntimeError("output too small for fixed movement workload")
            x11.position(window, 32, 32)
            wait_for(lambda: x11.box(window)[:2] == (32, 32), "initial geometry did not settle")
            print(f"workload-ready window={width}x{height} output={screen_w}x{screen_h} path={dx}x{dy}", flush=True)
            move_phase(x11, window, 8, 60, dx, dy, gears)
            state, original_receipt = control.recording()
            if state != "idle":
                raise RuntimeError("recorder is not idle before test")
            record_requested = time.monotonic()
            control.expect("record-start")
            started = True
            wait_for(lambda: control.recording()[0] == "recording", "recorder did not start")
            print(f"workload-recording-start ready_ms={(time.monotonic()-record_requested)*1000:.3f}", flush=True)
            move_phase(x11, window, 32, 60, dx, dy, gears)
            record_stopped = time.monotonic()
            control.expect("record-stop")
            started = False
            print("workload-recording-stop", flush=True)
            move_phase(x11, window, 8, 60, dx, dy, gears)
            wait_for(lambda: control.recording() == ("idle", original_receipt + 1), "recording receipt not published", 10)
            if shutil.which("stdbuf") and not re.search(r"frames in .* FPS", args.gears_log.read_text(errors="replace")):
                raise RuntimeError("glxgears did not report rendered frames")
            print(f"workload-PASS: fixed GLX movement and managed recording receipt observed_ms={(time.monotonic()-record_stopped)*1000:.3f}", flush=True)
    finally:
        if started:
            try:
                control.expect("record-stop")
            except (OSError, RuntimeError):
                pass
        if gears is not None and gears.poll() is None:
            gears.terminate()
            try:
                gears.wait(timeout=2)
            except subprocess.TimeoutExpired:
                gears.kill()
                gears.wait()
        if x11 is not None:
            x11.close(x11.display)
        control.socket.close()


if __name__ == "__main__":
    main()
