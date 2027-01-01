#!/usr/bin/env python3
"""Real surfaceless Mesa GLES POLY shader vs shared C projection and SDF.

No user capture or native executable. Run: python3 tests/native_scene/sector_shader_pixels.py
Requires libEGL and libGLESv2 runtime libraries, cc, Mesa software EGL.
"""
import ctypes as C
import importlib.util
import math
import os
from pathlib import Path
import subprocess
import tempfile

os.environ.setdefault("EGL_PLATFORM", "surfaceless")
os.environ.setdefault("LIBGL_ALWAYS_SOFTWARE", "1")
ROOT = Path(__file__).resolve().parents[2]
W, H = 96, 96
I, U, F, P = C.c_int, C.c_uint, C.c_float, C.c_void_p
E = C.CDLL("libEGL.so.1")
G = C.CDLL("libGLESv2.so.2")


def bind(lib, name, result, *args):
    fn = getattr(lib, name)
    fn.restype = result
    fn.argtypes = args
    return fn


get_display = bind(E, "eglGetDisplay", P, P)
init = bind(E, "eglInitialize", U, P, P, P)
choose = bind(E, "eglChooseConfig", U, P, P, P, I, P)
api = bind(E, "eglBindAPI", U, U)
surface = bind(E, "eglCreatePbufferSurface", P, P, P, P)
ctx = bind(E, "eglCreateContext", P, P, P, P, P)
current = bind(E, "eglMakeCurrent", U, P, P, P, P)
dpy = get_display(None)
assert dpy and init(dpy, None, None)
assert api(0x30A0)
config, count = P(), I()
attrs = (I * 13)(0x3033, 1, 0x3040, 4, 0x3024, 8, 0x3023, 8, 0x3022, 8, 0x3021, 8, 0x3038)
assert choose(dpy, attrs, C.byref(config), 1, C.byref(count)) and count.value == 1
pb = surface(dpy, config, (I * 5)(0x3057, W, 0x3056, H, 0x3038))
context = ctx(dpy, config, None, (I * 3)(0x3098, 2, 0x3038))
assert pb and context and current(dpy, pb, pb, context)
shader = bind(G, "glCreateShader", U, U)
source = bind(G, "glShaderSource", None, U, I, P, P)
compile_shader = bind(G, "glCompileShader", None, U)
get_shader = bind(G, "glGetShaderiv", None, U, U, P)
shader_log = bind(G, "glGetShaderInfoLog", None, U, I, P, P)
program = bind(G, "glCreateProgram", U)()
attach = bind(G, "glAttachShader", None, U, U)
attribute = bind(G, "glBindAttribLocation", None, U, U, C.c_char_p)
link = bind(G, "glLinkProgram", None, U)
get_program = bind(G, "glGetProgramiv", None, U, U, P)
program_log = bind(G, "glGetProgramInfoLog", None, U, I, P, P)
use = bind(G, "glUseProgram", None, U)
shader_spec = importlib.util.spec_from_file_location("scene_shaders", ROOT / "tools/scene_shaders.py")
generator = importlib.util.module_from_spec(shader_spec)
shader_spec.loader.exec_module(generator)
sources = generator.sources("shaped", ("POLY",), "gles")
for stage, kind in (("vert", 0x8B31), ("frag", 0x8B30)):
    handle = shader(kind)
    string = C.c_char_p(sources[stage].encode())
    source(handle, 1, C.byref(string), None)
    compile_shader(handle)
    status, msg = I(), C.create_string_buffer(8192)
    get_shader(handle, 0x8B81, C.byref(status))
    shader_log(handle, len(msg), None, msg)
    assert status.value, msg.value.decode()
    attach(program, handle)
attribute(program, 0, b"position")
link(program)
status, msg = I(), C.create_string_buffer(8192)
get_program(program, 0x8B82, C.byref(status))
program_log(program, len(msg), None, msg)
assert status.value, msg.value.decode()
use(program)
loc = bind(G, "glGetUniformLocation", I, U, C.c_char_p)
f1 = bind(G, "glUniform1f", None, I, F)
f2 = bind(G, "glUniform2f", None, I, F, F)
f4 = bind(G, "glUniform4f", None, I, F, F, F, F)
v2 = bind(G, "glUniform2fv", None, I, I, P)
v4 = bind(G, "glUniform4fv", None, I, I, P)
i1 = bind(G, "glUniform1i", None, I, I)
gen_tex = bind(G, "glGenTextures", None, I, P)
bind_tex = bind(G, "glBindTexture", None, U, U)
tex_param = bind(G, "glTexParameteri", None, U, U, I)
tex_image = bind(G, "glTexImage2D", None, U, I, I, I, I, I, U, U, P)
tex = U()
gen_tex(1, C.byref(tex))
bind_tex(0x0DE1, tex)
for name in (0x2800, 0x2801):
    tex_param(0x0DE1, name, 0x2600)
for name in (0x2802, 0x2803):
    tex_param(0x0DE1, name, 0x812F)
tex_image(0x0DE1, 0, 0x1908, 1, 1, 0, 0x1908, 0x1401, (C.c_ubyte * 4)(255, 255, 255, 255))
i1(loc(program, b"tex"), 0)
f2(loc(program, b"target"), W, H)
f1(loc(program, b"use_shape"), 1)
f1(loc(program, b"alpha"), 1)
f1(loc(program, b"opaque"), 1)
f1(loc(program, b"npoly"), -1)
f2(loc(program, b"sector_map"), 0, 1)
v4(loc(program, b"coords[0]"), 2, (F * 8)(0, 0, 1, 0, 0, 1, 1, 1))
positions = (F * 8)(0, 0, 1, 0, 0, 1, 1, 1)
bind(G, "glVertexAttribPointer", None, U, I, U, C.c_ubyte, I, P)(0, 2, 0x1406, 0, 0, positions)
bind(G, "glEnableVertexAttribArray", None, U)(0)
bind(G, "glViewport", None, I, I, I, I)(0, 0, W, H)
clear_color = bind(G, "glClearColor", None, F, F, F, F)
clear = bind(G, "glClear", None, U)
draw = bind(G, "glDrawArrays", None, U, I, I)
read = bind(G, "glReadPixels", None, I, I, I, I, U, U, P)
err = bind(G, "glGetError", U)
renderer = bind(G, "glGetString", C.c_char_p, U)(0x1F01).decode()

# Call the actual shared neutral C helper and existing CPU sector distance.
with tempfile.TemporaryDirectory() as tmp:
    libpath = Path(tmp) / "proof.so"
    cpath = Path(tmp) / "proof.c"
    cpath.write_text('''
#include "scene_sector_device.h"
void project(float out[8], double scale, double angle, int ox, int oy) {
    const struct rediwm_sector logical = {
        .center = {30.3, 28.7}, .radii = {9.2, 24.3},
        .axis = {sin(angle), -cos(angle)}, .half_angle = {0.8, 0.6},
    };
    const struct rediwm_sector_device_view view = {
        .logical_x = -2.0, .logical_y = -3.0, .scale = scale,
        .ex = {1, 0}, .ey = {0, 1},
    };
    const int origin[2] = {ox, oy};
    struct rediwm_sector_device_projection p =
        rediwm_sector_device_project(&logical, 0, origin, &view);
    for (int i = 0; i < 2; i++) {
        out[i] = p.sector.center[i]; out[2+i] = p.sector.radii[i];
        out[4+i] = p.sector.axis[i]; out[6+i] = p.sector.half_angle[i];
    }
}
double distance(const float p[8], double x, double y) {
    const struct rediwm_sector s = {
        .center = {p[0], p[1]}, .radii = {p[2], p[3]},
        .axis = {p[4], p[5]}, .half_angle = {p[6], p[7]},
    };
    return rediwm_sd_sector(x, y, &s);
}
''')
    subprocess.run(["cc", "-shared", "-fPIC", "-O2", "-Wall", "-Wextra", "-Werror", "-I" + str(ROOT / "src"),
                    str(cpath), "-lm", "-o", str(libpath)], check=True)
    lib = C.CDLL(str(libpath))
    proj = bind(lib, "project", None, P, C.c_double, C.c_double, I, I)
    sdf = bind(lib, "distance", C.c_double, P, C.c_double, C.c_double)
    pixels = (C.c_ubyte * (W * H * 4))()
    worst, compared = 0, 0
    for scale in (1.0, 1.25, 1.5):
        bx, by = 3, 5
        bw, bh = round(60 * scale), round(59 * scale)
        f2(loc(program, b"origin"), bx, by)
        f2(loc(program, b"size"), bw, bh)
        f4(loc(program, b"dst"), bx, by, bw, bh)
        for direction in range(8):
            payload = (F * 8)()
            proj(payload, scale, direction * math.pi / 4 + .137, bx, by)
            v2(loc(program, b"poly[0]"), 4, payload)
            clear_color(0, 0, 0, 0)
            clear(0x4000)
            draw(0x0005, 0, 4)
            read(0, 0, W, H, 0x1908, 0x1401, pixels)
            assert err() == 0
            for y in range(H):
                for x in range(W):
                    want = 0
                    if bx <= x < bx + bw and by <= y < by + bh:
                        d = sdf(payload, x + .5 - bx, y + .5 - by)
                        want = round(max(0, min(1, .5 - d)) * 255)
                    have = pixels[(y * W + x) * 4 + 3]
                    worst = max(worst, abs(have - want))
                    compared += 1
    assert worst <= 2, (worst, renderer)
    print(f"PASS: actual shared POLY GLES shader on {renderer}, {compared} pixels, maximum alpha error {worst}")

    # Optional linked Clint adapter. Keep the standalone flat replay usable
    # without Zig. Compare the real shared shader to the independent gradient
    # oracle in scene_pass_test_sector.c, including a clipped destination.
    import sys
    if sys.argv[1:2] == ["--polar"]:
        coords = bind(C.CDLL(sys.argv[2]), "sector_coords", C.c_bool, P, U, C.c_bool)
        gradient = bytes(channel for y in range(128) for x in range(128)
                         for channel in (2 * x, 2 * y, 0, 255))
        tex_image(0x0DE1, 0, 0x1908, 128, 128, 0, 0x1908, 0x1401, C.c_char_p(gradient))
        for name in (0x2800, 0x2801):
            tex_param(0x0DE1, name, 0x2601)
        f2(loc(program, b"origin"), 0, 0)
        f2(loc(program, b"size"), W, H)
        f4(loc(program, b"dst"), 0, 0, W, H)
        # Pixel centers on the axis land exactly at integer radii.
        v2(loc(program, b"poly[0]"), 4, (F * 8)(48.5, 48.5, 8, 44, 0, -1, .8, .6))
        f4(loc(program, b"bcolor"), 0, 0, 1, 1)
        f1(loc(program, b"border"), 2)

        def render(transform, inverted, height, rect=(0, 0, 0, 0)):
            uv = (F * 8)()
            assert coords(uv, transform, inverted)
            v4(loc(program, b"sector_coords[0]"), 2, uv)
            f2(loc(program, b"sector_map"), height, 1)
            f4(loc(program, b"sector_rect"), *rect)
            clear(0x4000)
            draw(0x0005, 0, 4)
            read(0, 0, W, H, 0x1908, 0x1401, pixels)
            assert err() == 0

        def pixel(x, y):
            start = 4 * (W * y + x)
            return tuple(pixels[start:start + 4])

        def check(x, y, expected):
            actual = pixel(x, y)
            assert max(abs(a - b) for a, b in zip(actual, expected)) <= 2, (x, y, actual, expected)

        # Native applies surface_inverse before computing source corners.
        for transform in (0, 3, 4):
            for inverted in (False, True):
                render(transform, inverted, 36)
                for dx in (-5, 0, 5):
                    for radius in (16, 26, 38):
                        u = .5 + math.atan2(dx, radius) / (2 * math.atan2(.6, .8))
                        v = (44 - math.hypot(dx, radius)) / 36
                        su, sv = {0: (u, v), 3: (1 - v, u), 4: (1 - u, v)}[transform]
                        sy = 24 + 80 * sv
                        check(48 + dx, 48 - radius, (round(31 + 192 * su),
                              round(2 * (128 - sy if inverted else sy) - 1), 0, 255))
                check(48, 5, (0, 0, 255, 255))
                check(48, 39, (0, 0, 255, 255))
                check(48, 4, (0, 0, 128, 128))
                check(48, 48, (0, 0, 0, 0))
        render(0, False, 10)
        check(48, 22, (0, 0, 0, 0))
        render(0, False, 36, (.25, .25, .5, .5))
        check(48, 22, (127, 127, 0, 255))
        for row in (5, 9, 35, 39):
            check(48, row, (0, 0, 0, 0))
        print("PASS: Clint polar crop, transformed UVs, inner/outer border, short source and partial layer")

        frame = bind(C.CDLL(sys.argv[2]), "circle_frame", F, P, P)
        hits = (C.c_ubyte * (W * H))()
        height = frame(payload, hits)
        assert height > 80
        v2(loc(program, b"poly[0]"), 4, payload)
        render(0, False, height)
        assert 0 < sum(hits) < W * H
        for i, inside in enumerate(hits):
            alpha = pixels[i * 4 + 3]
            assert alpha >= 125 if inside else alpha <= 130, (i, inside, alpha)
        print("PASS: negative-origin Frame.place and retained polar clip agree with 9216 Classic hits")
