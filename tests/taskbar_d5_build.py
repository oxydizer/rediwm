#!/usr/bin/env python3
"""Build a controlled D5 pair in two new, permanent detached worktrees.

Only the clock-only tree receives a source change. Neither build is installed.
Keep both trees for inspection and subsequent measurements.
"""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[1]
SOURCE = "src/taskbar/paint.zig"
ORIGINAL = """pub fn glyphLayersWanted(bar: *Taskbar) bool {
    const look = @import("../effects/material_scene.zig").current(bar.server);
    return glyph_layers.wanted(bar.server.config.compositor.taskbar_material_enabled,
        look != null and look.?.preset == .clear, bar.glass_effect != null, bar.server.renderer.isGles2());
}"""
BASELINE = """pub fn glyphLayersWanted(bar: *Taskbar) bool {
    _ = bar;
    return false;
}"""


def git(*args, cwd=ROOT):
    return subprocess.check_output(["git", *args], cwd=cwd, text=True).strip()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--clock-tree", type=Path, required=True)
    parser.add_argument("--tray-tree", type=Path, required=True)
    parser.add_argument("--manifest", type=Path, required=True)
    parser.add_argument("--diagnostic", action="store_true")
    args = parser.parse_args()
    trees = {"A": args.clock_tree.resolve(), "B": args.tray_tree.resolve()}
    if trees["A"] == trees["B"] or any(path.exists() for path in trees.values()):
        parser.error("provide two distinct, nonexistent worktree paths")
    projects = (Path.home() / "Projects").resolve()
    if any(path.parent != projects or not path.name.startswith("rediwm-")
           for path in trees.values()):
        parser.error("worktrees must be directly under ~/Projects/rediwm-*")
    revision = git("rev-parse", "HEAD")
    source = git("show", f"{revision}:{SOURCE}")
    if source.count(ORIGINAL) != 1:
        parser.error("baseline policy changed; review the patch before building")
    manifest = {"revision": revision, "optimization": "Debug",
                "baseline": "tray split policy disabled; empty glyph nodes retained",
                "diagnostic": args.diagnostic, "builds": {}}
    for mode, tree in trees.items():
        git("worktree", "add", "--detach", str(tree), revision)
        if mode == "A":
            path = tree / SOURCE
            original = path.read_text()
            if original.count(ORIGINAL) != 1:
                raise RuntimeError("unexpected baseline source")
            path.write_text(original.replace(ORIGINAL, BASELINE, 1))
        if args.diagnostic:
            from taskbar_d5_probes import instrument
            instrument(tree)
        diff = git("diff", "--", cwd=tree)
        changed = git("diff", "--name-only", cwd=tree)
        expected = {SOURCE} if mode == "A" else set()
        if args.diagnostic:
            expected.update((SOURCE, "src/scene_pass_draw.c"))
        if set(changed.splitlines()) != expected:
            raise RuntimeError(f"unexpected source changes in {tree}: {changed}")
        subprocess.run(["zig", "build", "-Doptimize=Debug"], cwd=tree, check=True)
        binary = tree / "zig-out/bin/rediwm"
        manifest["builds"][mode] = {
            "worktree": str(tree), "binary": str(binary),
            "sha256": hashlib.sha256(binary.read_bytes()).hexdigest(),
            "diff": diff,
        }
    if manifest["builds"]["A"]["sha256"] == manifest["builds"]["B"]["sha256"]:
        raise RuntimeError("comparison binaries are identical")
    args.manifest.parent.mkdir(parents=True, exist_ok=True)
    args.manifest.write_text(json.dumps(manifest, indent=2) + "\n")
    print(json.dumps(manifest, indent=2))


if __name__ == "__main__":
    main()
