"""Assemble the owned pass's shaders from the same sources for both APIs."""
import argparse
import hashlib
import itertools
import json
from pathlib import Path
import re
import shutil
import struct
import subprocess
import tempfile
from typing import NamedTuple

FLAG_BITS = {"POLY": 1, "LINEAR": 2, "CLIENT_COLOR": 4, "EXTERNAL": 8}

ROOT = Path(__file__).resolve().parents[1]
SHADERS = ROOT / "src/shaders"
PROGRAMS = ("shaped", "blur", "pane", "ribbon", "encode", "area_reduce", "blur_paired")
STAGES = ("vert", "frag")


class Field(NamedTuple):
    type: str
    name: str
    count: int
    stages: str
    precision: str

    def declaration(self):
        suffix = f"[{self.count}]" if self.count > 1 else ""
        precision = "" if self.precision == "default" else self.precision + " "
        return f"{precision}{self.type} {self.name}{suffix};"


def fields(program):
    for line in (SHADERS / (program + ".def")).read_text().splitlines():
        if not line or line.startswith("//"):
            continue
        typ, name, count, stages, precision = re.fullmatch(r"UNIFORM\((.*)\)", line)[1].split(", ")
        yield Field(typ, name, int(count), stages, precision)


def expand(filename):
    source = (SHADERS / filename).read_text()
    return re.sub(r'^#include "(\w+(?:\.\w+)*\.glsl)"$', lambda match: expand(match[1]), source, flags=re.M)


def variants(program, api):
    if program == "area_reduce" and api == "vulkan":
        return
    flags = ()
    if program == "shaped":
        flags = ("POLY", "LINEAR", "CLIENT_COLOR")
        if api == "gles":
            flags += ("EXTERNAL",)
    elif program == "ribbon":
        flags = ("LINEAR",)
    for count in range(len(flags) + 1):
        yield from itertools.combinations(flags, count)


def declarations(program, stage, api):
    data = list(fields(program))
    lines = []
    if api == "vulkan":
        lines.append("layout(set=1, binding=0, std140) uniform Draw {")
        lines.extend("    " + f.declaration() for f in data if f.type != "sampler2D")
        lines.append("};")
    for f in data:
        if f.stages not in (stage, "both"):
            continue
        if f.type == "sampler2D":
            binding = 1 if f.name == "front" else 0
            if api == "vulkan":
                lines.append(f"layout(set=0,binding={binding}) uniform {f.declaration()}")
            elif program == "shaped" and f.name == "tex":
                lines.extend(("#ifdef EXTERNAL", "#define TEX_TYPE samplerExternalOES", "#else",
                              "#define TEX_TYPE sampler2D", "#endif", "#ifdef CLIENT_COLOR",
                              "uniform highp TEX_TYPE tex;", "#else", "uniform TEX_TYPE tex;", "#endif"))
            else:
                lines.append("uniform " + f.declaration())
        elif api == "gles":
            lines.append("uniform " + f.declaration())
    return "\n".join(lines) + "\n"


def body(program, stage, api):
    # GLES vertex shaders use the native attribute and varying declarations.
    preamble = "" if (api, stage) == ("gles", "vert") else expand(f"{api}.{stage}.glsl")
    return (preamble + declarations(program, stage, api) + expand("matrices.glsl")
            + expand(f"{program}.{stage}.glsl"))


def sources(program, flags, api):
    lines = ["#version 450" if api == "vulkan" else "#version 100"]
    lines.extend(f"#define {flag} 1" for flag in (program.upper(), *flags))
    return {stage: "\n".join(lines) + "\n" + body(program, stage, api) for stage in STAGES}


def std140_members(program):
    # GLES locations and Vulkan members come from the same .def file.
    alignments = {"float": 4, "int": 4, "bool": 4, "vec2": 8, "vec3": 16, "vec4": 16, "mat3": 16}
    widths = {"float": 1, "int": 1, "bool": 1, "vec2": 2, "vec3": 3, "vec4": 4, "mat3": 12}
    offset = 0
    for f in fields(program):
        if f.type == "sampler2D":
            continue
        alignment = 16 if f.count > 1 else alignments[f.type]
        # Name the gaps. Zig's C translation misplaces members after implicit ones.
        gap = -offset % alignment
        padding = f"    float _pad{offset}[{gap // 4}];\n" if gap else ""
        offset += gap
        scalar = "int32_t" if f.type in ("int", "bool") else "float"
        width = widths[f.type]
        if f.count > 1:
            width = (width + 3) // 4 * 4
            suffix = f"[{f.count}][{width}]"
        elif f.type == "mat3":
            suffix = "[3][4]"
        else:
            suffix = f"[{width}]" if width > 1 else ""
        yield f, offset, f"{padding}    _Alignas({alignment}) {scalar} {f.name}{suffix};"
        offset += 4 * width * f.count


def std140_header(program):
    members = list(std140_members(program))
    checks = [f'_Static_assert(offsetof(struct {program}_uniforms, {field.name}) == {offset}, "{program}.{field.name}");'
              for field, offset, _ in members]
    return "\n".join([f"struct {program}_uniforms {{", *(declaration for _, _, declaration in members),
                      "};", *checks, ""])


def verify_layout(binary, program):
    # Compare the actual SPIR-V decorations to the offsets enforced in C.
    assembly = subprocess.check_output(["spirv-dis", binary], text=True)
    offsets = {int(index): int(value) for index, value in re.findall(r"OpMemberDecorate %Draw (\d+) Offset (\d+)", assembly)}
    expected = {i: offset for i, (_, offset, _) in enumerate(std140_members(program))}
    if offsets != expected:
        raise SystemExit(f"{binary.name}: shader and C std140 layout differ: {offsets} != {expected}")


def headers(directory, binaries):
    directory.mkdir(parents=True, exist_ok=True)
    gl = ["/* Generated from src/shaders. */"]
    layouts = ["#pragma once", "#include <stddef.h>", "#include <stdint.h>"]
    for program in PROGRAMS:
        layouts.append(std140_header(program))
        for stage in STAGES:
            source = body(program, stage, "gles")
            gl.append(f"static const char {program}_{stage}[] =")
            gl.extend(json.dumps(line) for line in source.splitlines(keepends=True))
            gl[-1] += ";"
    names = sorted({f.name for program in PROGRAMS for f in fields(program)})
    layouts.extend(["enum shader_family {", *(f"    SHADER_{p.upper()}," for p in PROGRAMS), "};"])
    layouts.extend(["enum shader_flag {", *(f"    SHADER_{key} = {value}," for key, value in FLAG_BITS.items()), "};"])
    layouts.extend(["union shader_params {", *(f"    struct {p}_uniforms {p};" for p in PROGRAMS), "};"])
    layouts.extend(["struct uniform_slot { int location, offset; };", "struct shader_locations {",
                    *(f"    struct uniform_slot {name};" for name in names), "};"])
    gl.append("static const struct shader_sources { const char *vert, *frag, *prefix[16]; } shader_sources[] = {")
    for program in PROGRAMS:
        gl.append(f"    [SHADER_{program.upper()}] = {{{program}_vert, {program}_frag, {{")
        for flags in variants(program, "gles"):
            prefix = "#version 100\n" + "".join(f"#define {f} 1\n" for f in (program.upper(), *flags))
            gl.append(f"        [{sum(FLAG_BITS[f] for f in flags)}] = {json.dumps(prefix)},")
        gl.append("    }},")
    gl.append("};")
    gl.append("static void get_locations(struct program *program, enum shader_family family, unsigned flags) {")
    gl.append("    program->loc = (struct shader_locations){")
    gl.extend(f"        .{name} = {{-1, -1}}," for name in names)
    gl.append("    };")
    gl.append("    switch (family) {")
    for program in PROGRAMS:
        gl.append(f"    case SHADER_{program.upper()}:")
        for f in fields(program):
            subscript = "[0]" if f.count > 1 else ""
            offset = "-1" if f.type == "sampler2D" else f"offsetof(struct {program}_uniforms, {f.name})"
            active = "1"
            if program == "shaped":
                if f.name in ("npoly", "poly", "sector_map", "sector_coords", "sector_rect"):
                    active = "(flags & SHADER_POLY)"
                elif f.name == "source_color":
                    active = "(flags & SHADER_CLIENT_COLOR)"
            gl.append(f'        program->loc.{f.name} = (struct uniform_slot){{program->packed ? ({active} ? 0 : -1) : '
                      f'glGetUniformLocation(program->id, "{f.name}{subscript}"), {offset}}};')
        gl.append("        break;")
    gl.extend(["    }", "}"])
    (directory / "gles_sources.h").write_text("\n".join(gl) + "\n")
    (directory / "draw_uniforms.h").write_text("\n".join(layouts) + "\n")

    modules = ["/* Generated SPIR-V words, in host byte order. */"]
    # Every slot in order. Zig's C translation misplaces designated entries.
    table = []
    for program in PROGRAMS:
        slots = ["{0, 0, 0, 0}"] * 8
        for flags in variants(program, "vulkan"):
            name = variant_name(program, flags)
            for stage in STAGES:
                binary = (binaries / f"{name}.{stage}.spv").read_bytes()
                words = [f"0x{word:08x}" for word, in struct.iter_unpack("<I", binary)]
                modules.append(f"static const uint32_t spv_{name}_{stage}[] = {{")
                modules.extend(",".join(words[i:i + 8]) + "," for i in range(0, len(words), 8))
                modules.append("};")
            index = sum(FLAG_BITS[f] for f in flags)
            slots[index] = (f"{{spv_{name}_vert, sizeof(spv_{name}_vert), "
                            f"spv_{name}_frag, sizeof(spv_{name}_frag)}}")
        table.extend([f"    {{  // SHADER_{program.upper()}", *(f"        {slot}," for slot in slots), "    },"])
    modules.extend(["static const struct shader_pair { const uint32_t *vert; size_t vert_bytes;",
                    "    const uint32_t *frag; size_t frag_bytes; } shader_modules[][8] = {", *table, "};"])
    (directory / "shader_modules.h").write_text("\n".join(modules) + "\n")


def variant_name(program, flags):
    return "_".join((program, *(flag.lower() for flag in flags)))


def digest(data):
    return hashlib.sha256(data).hexdigest()


def regenerate(destination):
    version = subprocess.check_output(["glslangValidator", "--version"], text=True).splitlines()[0]
    manifest = {"compiler": version, "stages": {}}
    with tempfile.TemporaryDirectory(prefix="rediwm-shaders-") as directory:
        scratch = Path(directory)
        for program, api in itertools.product(PROGRAMS, ("gles", "vulkan")):
            for flags in variants(program, api):
                pair = sources(program, flags, api)
                name = variant_name(program, flags)
                paths = [f"{name}.{stage}" for stage in STAGES]
                for path, stage in zip(paths, STAGES):
                    (scratch / path).write_text(pair[stage])
                options = ["-V", "--target-env", "vulkan1.1", "--auto-map-locations"] if api == "vulkan" else []
                subprocess.run(["glslangValidator", "-l", *options, *paths], cwd=scratch, check=True)
                if api == "vulkan":
                    for stage in STAGES:
                        filename = f"{name}.{stage}.spv"
                        binary = scratch / (stage + ".spv")
                        subprocess.run(["spirv-val", "--target-env", "vulkan1.1", binary], check=True)
                        verify_layout(binary, program)
                        binary = binary.rename(scratch / filename)
                        manifest["stages"][filename] = [digest(pair[stage].encode()), digest(binary.read_bytes())]
        # Complete validation before replacing any tracked files.
        destination.mkdir(parents=True, exist_ok=True)
        for name in manifest["stages"]:
            shutil.copyfile(scratch / name, destination / name)
        for old in destination.glob("*.spv"):
            if old.name not in manifest["stages"]:
                old.unlink()
        (destination / "manifest.json").write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n")


def verify(directory):
    entries = json.loads((directory / "manifest.json").read_text())["stages"]
    expected = {}
    for program in PROGRAMS:
        for flags in variants(program, "vulkan"):
            for stage, source in sources(program, flags, "vulkan").items():
                file = f"{variant_name(program, flags)}.{stage}.spv"
                expected[file] = [digest(source.encode()), digest((directory / file).read_bytes())]
    if entries != expected or set(entries) != {p.name for p in directory.glob("*.spv")}:
        raise SystemExit("shaders changed: run scripts/shaders.sh regen")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("embed", "regen", "verify", "check"))
    parser.add_argument("directory", nargs="?", type=Path)
    parser.add_argument("--regenerate", action="store_true")
    parser.add_argument("--depfile", type=Path)
    args = parser.parse_args()
    committed = SHADERS / "spirv"
    if args.action == "embed":
        binaries = committed
        if args.regenerate:
            binaries = args.directory / "spirv"
            regenerate(binaries)
        headers(args.directory, binaries)
        if args.depfile:
            inputs = sorted(SHADERS.glob("*.glsl")) + sorted(SHADERS.glob("*.def"))
            if not args.regenerate:
                inputs.extend(sorted(committed.glob("*.spv")))
            def escape(path):
                return str(path.resolve()).replace("\\", "\\\\").replace(" ", "\\ ").replace("#", "\\#").replace("$", "$$")
            args.depfile.write_text(escape(args.directory / "gles_sources.h") + ": "
                                    + " ".join(escape(path) for path in inputs) + "\n")
    elif args.action == "verify":
        try:
            verify(committed)
        except (FileNotFoundError, KeyError, ValueError) as error:
            raise SystemExit(f"shaders changed: run scripts/shaders.sh regen ({error})") from error
    elif args.action == "regen":
        regenerate(args.directory or committed)
    else:
        with tempfile.TemporaryDirectory() as scratch:
            result = Path(scratch)
            regenerate(result)
            if {p.name: p.read_bytes() for p in result.iterdir()} != {p.name: p.read_bytes() for p in committed.iterdir()}:
                raise SystemExit("committed SPIR-V differs: regenerate with the pinned compiler")


if __name__ == "__main__":
    main()
