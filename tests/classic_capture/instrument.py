"""Instrument only a disposable Nix source copy. Reject drift before writing."""
from pathlib import Path
import sys

root = Path(sys.argv[1]).resolve()
if (root / ".git").exists() or not (root / ".classic-capture-scratch").is_file():
    raise SystemExit("expected a disposable source tree")

files = {}


def replace(name, before, after):
    path = root / "src" / name
    text = files.get(path, path.read_text())
    if text.count(before) != 1:
        raise SystemExit(f"unexpected hook count for {name}: {before}")
    files[path] = text.replace(before, after)


replace("main.zig", "    const greeter = isGreeter(argv);", """    const greeter = isGreeter(argv);
    if (greeter or !std.mem.eql(u8, init.minimal.environ.getPosix("WLR_BACKENDS") orelse "", "headless") or
        !std.mem.eql(u8, init.minimal.environ.getPosix("WLR_HEADLESS_OUTPUTS") orelse "", "2") or
        !std.mem.eql(u8, init.minimal.environ.getPosix("REDIWM_PRIVATE_FIXTURE") orelse "", "classic-capture"))
        return error.DisposableHeadlessOnly;""")
replace("main.zig", """    try server.startup_tasks.start(&server);
    try server.session_startup.start(&server);""", "    try server.backend.start();")
replace("main.zig", "    if (!server.renderer_device_lost) server.wl_server.run();",
        '    try @import("classic_fixture.zig").run(&server);')
replace("output/frame.zig", "            committed = output.commitFrameState(&state);",
        """            @import("../classic_fixture.zig").before(output, state.committed.buffer);
            committed = output.commitFrameState(&state);
            @import("../classic_fixture.zig").after(output, committed);""")
replace("output/frame.zig", "    trace.presented(event);",
        """    @import("../classic_fixture.zig").present(output, event.commit_seq, event.presented);
    trace.presented(event);""")
for function, hook in [("onWorkerComplete", "raw"), ("publishResult", "published")]:
    line = f"fn {function}(res: worker.Result) void {{"
    replace("screenshot/capture.zig", line, line + f'\n    @import("../classic_fixture.zig").{hook}(res);')

fixture = root / "src/classic_fixture.zig"
if fixture.exists():
    raise SystemExit("fixture already installed")
fixture.write_bytes((Path(__file__).parent / "fixture.zig").read_bytes())
for path, text in files.items():
    path.write_text(text)
