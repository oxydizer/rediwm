#!/usr/bin/env python3
"""Synthetic fractional client viewport stroke test through the actual shared GLES shader.
No user data, no native executable. Requires EGL/GLES runtime (surfaceless Mesa).
"""
import ctypes as C
import importlib.util
import math
import os
from pathlib import Path

os.environ.setdefault("EGL_PLATFORM", "surfaceless")
os.environ.setdefault("LIBGL_ALWAYS_SOFTWARE", "1")
ROOT = Path(__file__).resolve().parents[2]
W, H = 160, 16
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
sources = generator.sources("shaped", (), "gles")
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
f1(loc(program, b"use_shape"), 0)
f1(loc(program, b"alpha"), 1)
f1(loc(program, b"opaque"), 1)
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

# Exact normal-output destination edge rounding from native_output_geometry.zig.
# The source is independently rounded client viewport storage; mode scale 150/120
# gives 1.25. Full source UV is the actual normal-transform map() path.
def round_positive(value):
    return math.floor(value + .5)

def render(logical_x, logical_width, scale, phase, linear):
    sw = round_positive(logical_width * scale)
    dx = round_positive(logical_x * scale)
    dw = round_positive((logical_x + logical_width) * scale) - dx
    # Identical single-pixel strokes, separated by 8 source pixels, with
    # one adjacent antialias pixel. Synthetic not Firefox text.
    data = []
    for x in range(sw):
        v = 0 if x % 8 == phase else 174 if x % 8 == (phase + 1) % 8 else 255
        data.extend((v, v, v, 255))
    tex_image(0x0DE1, 0, 0x1908, sw, 1, 0, 0x1908, 0x1401, (C.c_ubyte * len(data))(*data))
    for name in (0x2800, 0x2801):
        tex_param(0x0DE1, name, 0x2601 if linear else 0x2600)
    f4(loc(program, b"dst"), dx, 1, dw, 10)
    clear_color(1, 1, 1, 1)
    clear(0x4000)
    draw(0x0005, 0, 4)
    pixels = (C.c_ubyte * (W * H * 4))()
    read(0, 0, W, H, 0x1908, 0x1401, pixels)
    assert err() == 0
    row = [255 - pixels[(5 * W + x) * 4] for x in range(dx, dx + dw)]
    # Integrate each stem's ink across its destination footprint. Ignore
    # first/last glyphs whose 3-pixel measurement window might be cropped.
    weights = []
    for x in range(phase, sw, 8):
        center = (x + .5) * dw / sw - .5
        if center < 4 or center > dw - 5:
            continue
        pos = round_positive(center)
        weights.append(sum(row[pos-3:pos+4]))
    return sw, dw, weights, row

# 1:1 exactly preserves the same pixels regardless of GL filter.
for phase in range(8):
    for x, width, scale in ((1, 102, 1.0), (1, 100, 1.25)):
        sw, dw, nw, nr = render(x, width, scale, phase, False)
        _, _, lw, lr = render(x, width, scale, phase, True)
        assert sw == dw and nr == lr and nw == lw, (sw, dw, phase)
best = []
for x, width in ((1, 101), (2, 102)):
    nearest_errors, linear_errors = [], []
    for phase in range(8):
        sw, dw, near, _ = render(x, width, 1.25, phase, False)
        _, _, lin, _ = render(x, width, 1.25, phase, True)
        assert abs(sw - dw) == 1
        nearest_errors.append(max(near) - min(near))
        linear_errors.append(max(lin) - min(lin))
        best.append((max(near) - min(near), max(lin) - min(lin), sw, dw, phase, near, lin))
    print(f"125% source={sw} target={dw}: max stem-weight spread nearest={max(nearest_errors)} linear={max(linear_errors)}")
worst = max(best)
assert worst[0] > 180 and worst[1] < worst[0] / 2, worst
print("PASS actual SHAPED GLES readback", renderer, "1:1 equal, worst nearest/linear spread", worst)
