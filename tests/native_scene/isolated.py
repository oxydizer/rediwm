"""Run the nested process with only its loader, linked libraries and private runtime."""
from pathlib import Path
import re
import subprocess


def isolated_command(binary, runtime, parent, child):
    # These probes run on our freshly built, trusted executable.
    env = {"PATH": "/usr/bin:/bin", "LC_ALL": "C"}
    dynamic = subprocess.check_output(["ldd", binary], text=True, env=env)
    assert "not found" not in dynamic and "wlroots" not in dynamic.lower(), dynamic
    headers = subprocess.check_output(["readelf", "-lW", binary], text=True, env=env)
    interpreter = re.search(r"Requesting program interpreter: (/[^\]]+)\]", headers)
    assert interpreter, headers
    paths = set(re.findall(r"(/[^\s]+) \(0x", dynamic))
    assert paths, dynamic
    paths.add(interpreter.group(1))
    command = ["bwrap", "--unshare-all", "--die-with-parent", "--clearenv", "--dev", "/dev",
               "--setenv", "HOME", "/runtime", "--setenv", "XDG_CONFIG_HOME", "/runtime",
               "--setenv", "XDG_RUNTIME_DIR", "/runtime", "--bind", runtime, "/runtime"]
    for path in sorted(paths):
        command.extend(["--ro-bind", Path(path).resolve(strict=True), path])
    return [*command, "--ro-bind", binary, "/nested", "--chdir", "/runtime", "/nested", parent, child]
