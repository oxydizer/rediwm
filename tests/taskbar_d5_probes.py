"""Temporary D5 event probes. Applied only to detached diagnostic trees."""
import re


def replace(path, old, new, count=1):
    source = path.read_text()
    if source.count(old) != count:
        raise RuntimeError(f"probe anchor changed: {path}: {old}")
    path.write_text(source.replace(old, new))


def instrument(tree):
    paint = tree / "src/taskbar/paint.zig"
    replace(paint, "    stats.recordTaskbarPaint(", """    if (part == .tray) std.debug.print("D5 raster {s} {d} {d} {d}\\n", .{
        @tagName(layers), part.tray, buf.width, buf.height,
    });
    stats.recordTaskbarPaint(""")
    replace(paint, "    bar.tray_split[i] = split;", """    std.debug.print("D5 layer {d} {d}\\n", .{ i, @intFromBool(split) });
    bar.tray_split[i] = split;""")
    replace(paint, "        glyph.node.setEnabled(false);\n        return false;", """        glyph.node.setEnabled(false);
        std.debug.print("D5 layer {d} 0\\n", .{i});
        return false;""")
    draw = tree / "src/scene_pass_draw.c"
    replace(draw, '#include "scene_pass_internal.h"', '#include "scene_pass_internal.h"\n#include <stdio.h>')
    replace(draw, "        glDrawArrays(GL_TRIANGLE_STRIP, 0, count);",
            '        glDrawArrays(GL_TRIANGLE_STRIP, 0, count);\n        fputs("D5 draw\\n", stderr);', 2)
    replace(draw, "    if (!contrast_usable(p, contrast, dst)) contrast = NULL;",
            '    if (!contrast_usable(p, contrast, dst)) contrast = NULL;\n'
            '    if (contrast) fputs("D5 adaptive\\n", stderr);')


def summarize(before, during):
    layers, sizes = {}, {}
    counts = dict(draw_calls=0, adaptive_glyph_draws=0,
                  body_rasterizations=0, glyph_rasterizations=0,
                  combined_tray_rasterizations=0)
    peak_layers = peak_bytes = 0
    def snapshot():
        return sum(layers.values()), sum(sizes.get(i, 0) for i, on in layers.items() if on)
    for measured, data in ((False, before), (True, during)):
        if measured:
            peak_layers, peak_bytes = snapshot()
        for line in data.splitlines():
            match = re.fullmatch(rb"D5 (.*)", line)
            if not match:
                continue
            fields = match[1].split()
            kind = fields[0]
            if kind == b"layer":
                i, on = map(int, fields[1:])
                layers[i] = on
            elif kind == b"raster":
                layer = fields[1]
                i, w, h = map(int, fields[2:])
                if layer == b"glyph":
                    sizes[i] = w * h * 4
                if measured:
                    counts[{b"glyph": "glyph_rasterizations", b"body": "body_rasterizations",
                            b"all": "combined_tray_rasterizations"}[layer]] += 1
            elif measured and kind in (b"draw", b"adaptive"):
                counts["draw_calls" if kind == b"draw" else "adaptive_glyph_draws"] += 1
            if measured:
                n, size = snapshot()
                peak_layers, peak_bytes = max(peak_layers, n), max(peak_bytes, size)
    if not layers:
        raise RuntimeError("missing D5 diagnostic layer events")
    counts.update(active_glyph_layers=peak_layers, glyph_texture_bytes=peak_bytes,
                  additional_scene_nodes=0)
    return counts
