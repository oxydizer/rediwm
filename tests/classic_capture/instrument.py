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
        """            @import("../classic_fixture.zig").before(output, &state);
            committed = output.commitFrameState(&state);
            @import("../classic_fixture.zig").after(output, committed);""")
replace("output/frame.zig", "    trace.presented(event);",
        """    @import("../classic_fixture.zig").present(output, event.commit_seq, event.presented);
    trace.presented(event);""")
for function, hook in [("onWorkerComplete", "raw"), ("publishResult", "published")]:
    line = f"fn {function}(res: worker.Result) void {{"
    replace("screenshot/capture.zig", line, line + f'\n    @import("../classic_fixture.zig").{hook}(res);')

# Exercise the actual callback, restricted to our tagged synthetic device.
line = "    keyboard.processKey(event.time_msec, event.keycode, event.state);"
replace("Keyboard.zig", line,
        '    if (keyboard.synthetic and @import("classic_fixture.zig").rejectFixtureKeyboard(keyboard.device)) return;\n' + line)

# Cancel before repeat, layout, seat and focus teardown can re-enter.
line = '    const keyboard: *Keyboard = @fieldParentPtr("destroy", listener);'
replace("keyboard/process.zig", line,
        line + '\n    if (keyboard.synthetic) @import("../classic_fixture.zig").fixtureKeyboardDestroyed(keyboard.device);')

# Only the isolated compositor. Retain the real lock request callback
# and stop at the boundary before account lookup or PAM.
replace("session/power.zig", "        mgr.ensureConnected();", "        mgr.link.closing = true;")
replace("session/lock.zig",
        '        _ = create(server, .builtin) catch |err| std.log.err("Cannot lock: {}", .{err});',
        '        @import("../classic_fixture.zig").lifecycle(server, .lock);')
line = "pub fn deactivateSession(server: *Server) void {"
replace("server/session.zig", line,
        line + '\n    @import("../classic_fixture.zig").lifecycle(server, .deactivate);')
line = '    const self: *Self = @fieldParentPtr("keyboard_focus", listener);'
replace("input/shortcuts_inhibit.zig", line, line + """
    if (event.new_surface != null and event.seat == self.input.seat)
        @import("../classic_fixture.zig").lifecycle(self.input.server, .focus);""")

# Disposable probes only. No GPU wait is introduced in the normal compositor.
zero = "            std.crypto.secureZero(u32, buf.storage);"
replace("panel_buffer.zig", zero, zero + '\n            @import("classic_fixture.zig").afterWipe(base, buf.storage);')
replace("node_wlr.c", "  else wlr_texture_destroy(b->texture);", """  else {
    extern void classic_fixture_destroyed(uintptr_t, uintptr_t);
    const uintptr_t id = (uintptr_t)b->texture;
    wlr_texture_destroy(b->texture);
    if (id) classic_fixture_destroyed((uintptr_t)b, id);
  }""")
anchor = "bool scene_pass_enter(struct rediwm_scene_renderer *r, struct gl_state *s) {"
replace("scene_pass.c", anchor, """bool classic_fixture_finish_pass(struct rediwm_scene_renderer *r, struct wlr_renderer *expected) {
    if (!r || r->vk || r->active || r->renderer != expected || r->egl.context == EGL_NO_CONTEXT)
        return false;
    struct gl_state state;
    if (!scene_pass_enter(r, &state)) return false;
    bool ok = eglGetCurrentContext() == r->egl.context &&
        eglGetCurrentDisplay() == r->egl.display && glGetError() == GL_NO_ERROR;
    if (ok) {
        glFinish();
        ok = glGetError() == GL_NO_ERROR;
    }
    scene_pass_leave(r, &state);
    return ok;
}

""" + anchor)
anchor = "struct wlr_texture *rediwm_output_buffer_texture(struct rediwm_output_renderer *r, struct rediwm_buffer *b) {"
replace("scene_output_draw.c", anchor, """bool classic_fixture_finish(struct rediwm_output_renderer *out, struct wlr_renderer *expected) {
    extern bool classic_fixture_finish_pass(struct rediwm_scene_renderer *, struct wlr_renderer *);
    return out && expected && out->wlr_renderer == expected && classic_fixture_finish_pass(out->pass, expected);
}

""" + anchor)

fixture = root / "src/classic_fixture.zig"
if fixture.exists():
    raise SystemExit("fixture already installed")
fixture.write_bytes((Path(__file__).parent / "fixture.zig").read_bytes())
for path, text in files.items():
    path.write_text(text)
