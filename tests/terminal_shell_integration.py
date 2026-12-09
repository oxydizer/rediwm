#!/usr/bin/env python3
"""RediTerm's Bash and zsh integration scripts on a PTY, without a compositor.

Each shell starts the way the PTY helper starts it (Bash with --rcfile, zsh
through the ZDOTDIR shim) under a private HOME whose startup files set their
own prompt and hooks. The test reads the OSC 133 and OSC 7 reports and checks
that the user's prompt, hooks, exit status and ZDOTDIR are left as they were.
zsh is skipped when it is not installed. `check_rediterm_shells`, run by
terminal.py, checks that RediTerm itself starts the shells with them.
"""
import os
from pathlib import Path
import pty
import re
import select
import shutil
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parent.parent
SCRIPTS = ROOT / "data/shell-integration"
OSC = re.compile(rb"\x1b\](133;[A-D][^\x07\x1b]*|7;[^\x07\x1b]*)(?:\x07|\x1b\\)")


class Shell:
    def __init__(self, argv, env, cwd):
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            os.chdir(cwd)
            os.execve(argv[0], argv, env)
        self.output = b""

    def read_until(self, needle, start=0, timeout=10):
        """The offset of `needle` at or after `start`, reading until it arrives."""
        end = time.monotonic() + timeout
        while (found := self.output.find(needle, start)) < 0:
            remaining = end - time.monotonic()
            if remaining <= 0:
                raise AssertionError(f"timed out waiting for {needle!r}; got {self.output[-400:]!r}")
            ready, _, _ = select.select([self.fd], [], [], remaining)
            if ready:
                try:
                    chunk = os.read(self.fd, 65536)
                except OSError:
                    chunk = b""
                if not chunk:
                    raise AssertionError(f"shell exited waiting for {needle!r}; got {self.output[-400:]!r}")
                self.output += chunk
        return found

    def run(self, line, prompt=b"\x1b]133;A"):
        """Types `line` and returns what the shell wrote up to the next prompt."""
        start = len(self.output)
        os.write(self.fd, line.encode() + b"\r")
        output = self.read_until(b"\x1b]133;C", start)
        self.read_until(prompt, output)
        return self.output[start:]

    def close(self):
        os.write(self.fd, b"exit 0\r")
        _, status = os.waitpid(self.pid, 0)
        os.close(self.fd)
        return status


def reports(data):
    return [match.group(1).decode() for match in OSC.finditer(data)]


def file_uri(path):
    encoded = "".join(chr(b) if chr(b).isascii() and (chr(b).isalnum() or chr(b) in "-/._~") else f"%{b:02X}"
                      for b in str(path).encode())
    return f"7;file://{os.uname().nodename}{encoded}"


def check_marks(shell, work, odd, name):
    # The first prompt: a directory report, then a marked prompt with the user's text.
    shell.read_until(b"user-prompt>")
    first = reports(shell.output)
    assert "133;A" in first and file_uri(work) in first, (name, first)
    assert shell.output.index(b"\x1b]133;A") < shell.output.index(b"user-prompt>"), name

    out = shell.run("false")
    # Output starts, the status follows, then the next prompt is marked.
    got = reports(out)
    assert got[:2] == ["133;C", "133;D;1"] and got.index("133;A") > 1, (name, got)

    out = shell.run(f"cd {str(odd)!r}")
    assert file_uri(odd) in reports(out), (name, reports(out), file_uri(odd))
    out = shell.run("true")
    assert "133;D;0" in reports(out), (name, reports(out))


def check_bash(tmp, work, odd):
    home = tmp / "bash-home"
    home.mkdir()
    statuses = tmp / "bash-statuses"
    # The user's own prompt and an array hook that records the status it sees.
    (home / ".bashrc").write_text(
        "PS1='user-prompt> '\n"
        f"user_hook() {{ echo \"$? $PIPESTATUS\" >> {str(statuses)!r}; }}\n"
        "PROMPT_COMMAND=(user_hook)\n"
        "user_rc_loaded=yes\n")
    env = dict(HOME=str(home), PATH=os.environ["PATH"], TERM="xterm-256color", LANG="C.UTF-8")
    bash = shutil.which("bash")
    shell = Shell([bash, "--rcfile", str(SCRIPTS / "bash/rediterm.bash"), "-i"], env, work)
    try:
        check_marks(shell, work, odd, "bash")
        out = shell.run("echo \"rc=$user_rc_loaded pc=${PROMPT_COMMAND[*]}\"")
        text = out.decode(errors="replace")
        assert "rc=yes pc=__rediterm_precmd user_hook __rediterm_prompt" in text, text
        # A theme that rebuilds PS1 each prompt keeps its text and gains the markers.
        shell.run("PROMPT_COMMAND=(__rediterm_precmd 'PS1=\"theme> \"' __rediterm_prompt)")
        mark = shell.read_until(b"theme>", len(shell.output) - 200)
        assert shell.output.rfind(b"\x1b]133;A", 0, mark) > shell.output.rfind(b"\x1b]133;D", 0, mark)
    finally:
        assert shell.close() == 0
    seen = statuses.read_text().split("\n")
    # The user's hook saw each command's status: start, false, cd, true.
    assert seen[:4] == ["0 0", "1 1", "0 0", "0 0"], seen


def check_zsh(tmp, work, odd):
    zsh = shutil.which("zsh")
    if not zsh:
        print("SKIP: zsh is not installed")
        return
    home = tmp / "zsh-home"
    config = home / ".config/zsh"
    config.mkdir(parents=True)
    statuses = tmp / "zsh-statuses"
    (config / ".zshenv").write_text("user_env_loaded=yes\n")
    # A hook added by .zshrc after the integration's, like a theme's.
    (config / ".zshrc").write_text(
        "PROMPT='user-prompt> '\n"
        f"user_hook() {{ echo $? >> {str(statuses)!r} }}\n"
        "precmd_functions+=(user_hook)\n"
        "user_rc_loaded=yes\n")
    # Installed as .zshenv; the source tree keeps it visible.
    installed = tmp / "zsh-integration"
    installed.mkdir()
    env = dict(HOME=str(home), PATH=os.environ["PATH"], TERM="xterm-256color", LANG="C.UTF-8",
               ZDOTDIR=str(installed), REDITERM_ZDOTDIR=str(config))
    shutil.copy(SCRIPTS / "zsh/zshenv", installed / ".zshenv")
    shutil.copy(SCRIPTS / "zsh/rediterm.zsh", installed / "rediterm.zsh")
    shell = Shell([zsh, "-i"], env, work)
    try:
        check_marks(shell, work, odd, "zsh")
        out = shell.run("echo \"env=$user_env_loaded rc=$user_rc_loaded z=$ZDOTDIR r=${REDITERM_ZDOTDIR-unset} "
                        "pc=$precmd_functions\"")
        text = out.decode(errors="replace")
        assert f"env=yes rc=yes z={config} r=unset pc=__rediterm_precmd user_hook __rediterm_prompt" in text, text
        # A theme hook added after the integration's rebuilds PROMPT each time:
        # the integration moves its own hook back to last for the next prompt.
        # The first prompt after the hook arrives has no marks: it ran after the integration's.
        shell.run("theme_hook() { PROMPT='theme> ' }; precmd_functions+=(theme_hook)", prompt=b"theme>")
        shell.run("true")
        mark = shell.read_until(b"theme>", len(shell.output) - 200)
        assert shell.output.rfind(b"\x1b]133;A", 0, mark) > shell.output.rfind(b"\x1b]133;D", 0, mark)
    finally:
        assert shell.close() == 0
    seen = statuses.read_text().split("\n")
    assert seen[:4] == ["0", "1", "0", "0"], seen


def check_rediterm_shells(ipc, work, launch, windows, run):
    """RediTerm starts Bash and zsh with the installed integration, unless opted out."""
    from xwayland_support import wait_for
    cases = (
        ("bash", {}, "echo \"x$(type -t __rediterm_precmd)\"", "xfunction"),
        ("bash", {"REDITERM_SHELL_INTEGRATION": "0"}, "echo \"x$(type -t __rediterm_precmd)\"", "x"),
        # The shim gives the user's ZDOTDIR (here: none) back before .zshrc.
        ("zsh", {}, "print -r -- ${ZDOTDIR-unset} ${REDITERM_ZDOTDIR-unset} ${+functions[__rediterm_precmd]}",
         "unset unset 1"),
    )
    for index, (name, extra, probe, expected) in enumerate(cases):
        shell = shutil.which(name)
        if not shell:
            print(f"SKIP: {name} is not installed")
            continue
        result = work / f"shell-integration-{index}.txt"
        result.unlink(missing_ok=True)
        app = launch(extra_env=dict(SHELL=shell, **extra))
        ipc.wait_for("window_mapped", app_id="rediwm-terminal")
        wid = windows()[0]["id"]
        ipc.focus_window(wid)
        run(f"{probe} > {result.name}; exit")
        ipc.wait_for("window_closed", window_id=wid)
        assert app.wait(timeout=5) == 0
        got = wait_for(lambda: result.exists() and result.read_text(), f"{name} did not run the probe")
        assert got == expected + "\n", (name, extra, got)
    print("PASS: RediTerm starts Bash and zsh with shell integration and honours the opt-out")


def main():
    with tempfile.TemporaryDirectory(prefix="rediterm-shell-") as directory:
        tmp = Path(directory)
        work = tmp / "work"
        odd = work / "a dir #%é"
        odd.mkdir(parents=True)
        check_bash(tmp, work, odd)
        print("PASS: Bash marks prompts, commands and statuses and reports encoded directories")
        check_zsh(tmp, work, odd)
        if shutil.which("zsh"):
            print("PASS: zsh marks prompts and keeps the user's ZDOTDIR, hooks and status")


if __name__ == "__main__":
    sys.exit(main())
