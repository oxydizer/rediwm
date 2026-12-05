#!/usr/bin/env python3
"""CLI v1 contract against an owned fake IPC socket; never executes actions.

The fixture requests specify the v1 wire format. Run after
`zig build`: python tests/msg.py [--binary /path/to/rediwm-msg].
"""
import argparse
import json
from pathlib import Path
import socket
import subprocess
import tempfile
import threading

ROOT = Path(__file__).resolve().parents[1]


def invoke(binary, args, stdin="", *, text_reply=None):
    with tempfile.TemporaryDirectory(prefix="rediwm-msg-test-") as directory:
        path = Path(directory) / "ipc.sock"
        requests, failures = [], []
        done = threading.Event()
        with socket.socket(socket.AF_UNIX) as server:
            server.bind(str(path))
            server.listen(1)
            server.settimeout(.05)

            def serve():
                try:
                    while not done.is_set():
                        try:
                            conn, _ = server.accept()
                            break
                        except socket.timeout:
                            continue
                    else:
                        return
                    with conn:
                        conn.settimeout(3)
                        reader = conn.makefile("rb")
                        request = reader.readline()
                        requests.append(json.loads(request))
                        if text_reply is not None:
                            reply = {"Ok": text_reply}
                        elif "--save" in args:
                            reply = {"Ok": {"Screenshot": {"width": 1, "height": 1,
                                     "format": "png", "data": "eA=="}}}
                        else:
                            reply = {"Ok": "Handled"}
                        conn.sendall((json.dumps(reply) + "\n").encode())
                except Exception as error:
                    failures.append(error)

            worker = threading.Thread(target=serve)
            worker.start()
            try:
                expanded = [a.replace("$SAVE", str(Path(directory) / "saved.png")) for a in args]
                output_flags = ["--json"] if text_reply is None else []
                proc = subprocess.run([str(binary), "--socket", str(path), "--timeout", "1000",
                                       *output_flags, *expanded], input=stdin, text=True,
                                      capture_output=True, timeout=5)
            finally:
                done.set()
                worker.join(timeout=4)
            assert not worker.is_alive(), args
            assert not failures, (args, failures)
            saved = Path(directory) / "saved.png"
            return {"request": requests[0] if requests else None,
                    "code": proc.returncode,
                    "saved": saved.read_text() if saved.exists() else None}, proc.stdout


def run(binary):
    cases = json.loads((ROOT / "tests/msg_v1.json").read_text())
    help_text = subprocess.run([str(binary), "--help"], capture_output=True,
                               text=True, check=True).stderr
    for case in cases:
        actual, _ = invoke(binary, case["args"], case.get("stdin", ""))
        assert actual == case["expected"], (case["args"], case["expected"], actual)
        if actual["code"] == 0 and case["args"][0] not in ("--raw", "raw"):
            command = case["args"][1] if case["args"][0] == "action" else case["args"][0]
            assert command in help_text, f"missing help for {command}"
    assert "doctor" in help_text and "--save <PATH>" in help_text
    for command in ("get_services", "set_wallpaper", "get_theme", "get_processes", "set_night_light"):
        assert command in help_text, f"missing raw IPC help for {command}"
    assert "Other IPC commands (via raw JSON):" in help_text
    replies = [
        ({"WaitForFrame": {"output": "DP-1", "frame_seq": 9, "elapsed_ms": 3}},
         "Frame 9 rendered on DP-1 in 3ms\n", 0),
        ({"WaitForFrame": {"output": "DP-1", "timed_out": True, "elapsed_ms": 20}},
         "Wait for frame on DP-1 timed out after 20ms\n", 1),
        ({"WaitForFrame": {"frame_seq": "9", "output": None, "timed_out": 1}},
         "Frame 0 rendered on ? in 0ms\n", 0),
        ({"WaitFor": {"condition": "menu_opened", "timed_out": True}},
         "Wait condition 'menu_opened' timed out after 0ms\n", 1),
    ]
    for payload, expected_text, expected_code in replies:
        args = ["wait", "menu_opened"] if "WaitFor" in payload else ["wait-frame"]
        actual, stdout = invoke(binary, args, text_reply=payload)
        assert (stdout, actual["code"]) == (expected_text, expected_code), (payload, stdout, actual)
    print(f"PASS: {len(cases)} CLI v1 contract cases, generated help, and {len(replies)} wait replies")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=ROOT / "zig-out/bin/rediwm-msg")
    run(parser.parse_args().binary)
