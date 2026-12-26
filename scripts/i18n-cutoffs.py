#!/usr/bin/env python3
"""Screenshot translated text that no longer fits, Russian and German by default.

    python3 scripts/i18n-cutoffs.py            # ru and de
    python3 scripts/i18n-cutoffs.py fr --scale 1.5

Drafts behind `fuzzy` show in English, so this copies the working tree into
.zig-cache/i18n-cutoffs, removes the flags there and builds that copy; the
checkout is not touched. It then runs scripts/i18n-screens.py in an isolated
headless session for each language, and once in English, and marks each
translated text the build shortened with an ellipsis. Text that is cut in
English too is listed last: a shorter translation alone won't fix it.

Not detected: text that overlaps its neighbour or is clipped without an
ellipsis, wrapped text that runs out of lines, and screens the walk does not
open (lock screen, greeter, authentication, hardware dialogs).
"""
import argparse
import html
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
RED = (230, 30, 60)


def read_catalog(path):
    """[(English, translation)] of a .po file, plural forms included."""
    entries, fields, key = [], {}, None

    def flush():
        english = [fields[k] for k in ("msgid", "msgid_plural") if fields.get(k)]
        if english:
            entries.extend((english[-1 if k not in ("msgstr", "msgstr[0]") else 0], v)
                           for k, v in fields.items() if k.startswith("msgstr") and v)
        fields.clear()

    for line in path.read_text(encoding="utf-8").splitlines():
        match = re.match(r'(msgctxt|msgid_plural|msgid|msgstr(?:\[\d\])?)?\s*(".*")$', line)
        if not match:
            if not line.strip():
                flush()
            continue
        if match[1]:
            key = match[1]
            fields[key] = ""
        if key:
            fields[key] += json.loads(match[2])
    flush()
    return entries


class Catalog:
    """Finds the English for a text on screen, placeholders filled in."""

    def __init__(self, path):
        self.exact, patterns = {}, []
        for english, text in read_catalog(path):
            self.exact.setdefault(text.casefold(), english)
            literal = re.sub(r"\{\w+\}", "", text)
            # A pattern that is nearly all placeholder would match anything.
            if literal != text and sum(ch.isalpha() for ch in literal) >= 3:
                pattern = "".join(".+?" if re.fullmatch(r"\{\w+\}", part) else re.escape(part)
                                  for part in re.split(r"(\{\w+\})", text))
                patterns.append((len(literal), re.compile(pattern, re.S | re.I), english))
        # The most specific match wins.
        self.patterns = [entry[1:] for entry in sorted(patterns, key=lambda entry: -entry[0])]

    def english(self, text):
        found = self.exact.get(text.casefold())
        return found or next((english for pattern, english in self.patterns if pattern.fullmatch(text)), None)


def cuts(folder, report, scale):
    """[{text, capture, box}] of a walk, each text once per screen it is on.
    `box` is in image pixels, or None when the screen does not say where."""
    captures = report["captures"]
    result, seen = [], set()
    for index, capture in enumerate(captures):
        for cut in capture.get("cut", ()):
            text = cut["text"]
            where, box = capture, None
            if capture.get("client_box"):
                client = capture["client_box"]
                box = (client["x"] * scale + cut["x"], client["y"] * scale + cut["y"], cut["w"], cut["h"])
            elif capture.get("panel"):
                # A panel paints rows that are still scrolled out of sight:
                # use the first capture of the same page that shows the text.
                page = re.sub(r"-\d+$", "", capture["name"])
                for later in captures[index:]:
                    if later.get("panel") != capture["panel"] or re.sub(r"-\d+$", "", later["name"]) != page:
                        break
                    widget = next((w for w in tree(folder, later["name"]) if w.get("label") == text
                                   and w.get("visible") and not w.get("clipped")), None)
                    if widget:
                        b = widget["global_box"]
                        where, box = later, tuple(b[k] * scale for k in ("x", "y", "width", "height"))
                        break
            key = (text, where["name"], box and tuple(round(v / 4) for v in box))
            # Each repaint is logged, and a state repaints what was there before.
            if key in seen or (text, capture.get("app") or capture.get("panel"), key[2]) in seen:
                continue
            seen.update({key, (text, capture.get("app") or capture.get("panel"), key[2])})
            result.append({"text": text, "capture": where, "box": box})
    # A page's last repaint can land in the next capture, where it has no
    # position. Such an entry only repeats one that was found in its place.
    placed = {cut["text"] for cut in result if cut["box"]}
    return [cut for cut in result if cut["box"] or cut["text"] not in placed]


def tree(folder, name, cache={}):
    path = folder / f"{name}.json"
    if path not in cache:
        cache[path] = json.loads(path.read_text(encoding="utf-8")).get("widgets", []) if path.exists() else []
    return cache[path]


def prepare_copy():
    """The working tree with every draft switched on, built."""
    copy = ROOT / ".zig-cache" / "i18n-cutoffs"
    copy.mkdir(parents=True, exist_ok=True)
    for old in copy.iterdir():
        # Its own build cache makes the next run quick.
        if old.name in (".zig-cache", "zig-out"):
            continue
        if old.is_dir() and not old.is_symlink():
            shutil.rmtree(old)
        else:
            old.unlink()
    listing = subprocess.run(["git", "-C", str(ROOT), "ls-files", "-z", "--cached", "--others", "--exclude-standard"],
                             check=True, capture_output=True).stdout.decode()
    for name in filter(None, listing.split("\0")):
        source, target = ROOT / name, copy / name
        if source.is_symlink() or source.is_file():
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(source, target, follow_symlinks=False)
    if (ROOT / "zig-pkg").is_dir() and not (copy / "zig-pkg").exists():
        (copy / "zig-pkg").symlink_to((ROOT / "zig-pkg").resolve())
    for catalog in (copy / "po").glob("*.po"):
        lines = catalog.read_text(encoding="utf-8").splitlines(keepends=True)
        catalog.write_text("".join(line for line in lines if line.strip() != "#, fuzzy"), encoding="utf-8")
    print("Building a copy with every draft switched on…", flush=True)
    # The record of shortened text exists in debug builds only.
    subprocess.run(["zig", "build", "-Doptimize=debug", "-Dtransfers=false"], cwd=copy, check=True)
    return copy


def walk(copy, language, folder, scale):
    print(f"Walking the screens in {language}…", flush=True)
    folder.mkdir(parents=True, exist_ok=True)
    (folder / "review.json").unlink(missing_ok=True)
    result = subprocess.run([sys.executable, str(copy / "scripts/i18n-screens.py"), language, "--scale", scale,
                             "--out", str(folder), "--allow-overflow"], cwd=copy, capture_output=True, text=True)
    path = folder / "review.json"
    report = json.loads(path.read_text(encoding="utf-8")) if path.exists() else {"captures": []}
    if result.returncode:
        # What was captured before the failure is still worth reading.
        report["walk_error"] = report.get("error") or "; ".join(report.get("failed", [])) or result.stderr[-1500:]
        print(f"  incomplete: {report['walk_error']}", file=sys.stderr)
    return report


def mark(folder, out, language, findings):
    """One screenshot per capture with its findings numbered, and a crop each."""
    from PIL import Image, ImageDraw
    images = {}
    for finding in findings:
        images.setdefault(finding["capture"]["name"], []).append(finding)
    for name, group in images.items():
        source = folder / group[0]["capture"]["image"]
        if not source.exists():
            continue
        clean = Image.open(source).convert("RGB")
        image = clean.copy()
        draw = ImageDraw.Draw(image)
        for finding in group:
            if finding["box"] is None:
                continue
            x, y, w, h = finding["box"]
            box = (max(0, x - 3), max(0, y - 3), min(image.width - 1, x + w + 3), min(image.height - 1, y + h + 3))
            if box[2] <= box[0] or box[3] <= box[1]:
                finding["box"] = None
                continue
            draw.rectangle(box, outline=RED, width=2)
            tag = str(finding["number"])
            draw.rectangle((box[0], max(0, box[1] - 13), box[0] + 7 * len(tag) + 5, max(13, box[1])), fill=RED)
            draw.text((box[0] + 3, max(0, box[1] - 13)), tag, fill="white")
            crop = clean.crop((int(max(0, box[0] - 60)), int(max(0, box[1] - 24)),
                               int(min(image.width, box[2] + 60)), int(min(image.height, box[3] + 24))))
            finding["crop"] = f"{language}-{finding['number']:03}.png"
            crop.save(out / finding["crop"])
        marked = f"{language}-{name}.png"
        image.save(out / marked)
        for finding in group:
            finding["image"] = marked


PAGE = """<!doctype html><meta charset="utf-8"><title>Cut-off translations</title><style>
body{font:15px/1.45 system-ui,sans-serif;max-width:1100px;margin:2rem auto;padding:0 1rem;color-scheme:light dark}
table{border-collapse:collapse;width:100%%}td,th{border-bottom:1px solid #8885;padding:.6rem;text-align:left;vertical-align:top}
img{max-width:420px;border-radius:4px}small{opacity:.7}</style><h1>Cut-off translations</h1>%s"""


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("languages", nargs="*", default=["ru", "de"], help="Catalog tags (default: ru de)")
    parser.add_argument("--scale", default="1", help="Output scale, such as 1.5")
    parser.add_argument("--out", type=Path, default=Path("/tmp/rediwm-i18n-cutoffs"))
    args = parser.parse_args()
    for language in args.languages:
        if not (ROOT / "po" / f"{language}.po").exists():
            parser.error(f"no catalog po/{language}.po")
    try:
        import PIL  # noqa: F401
    except ImportError:
        parser.error("Pillow is missing (Arch: python-pillow)")

    out = args.out.resolve()
    if out.exists() and any(out.iterdir()) and not (out / "report.txt").exists() and not (out / "walks").exists():
        parser.error(f"{out} holds something else; choose another --out")
    shutil.rmtree(out, ignore_errors=True)
    out.mkdir(parents=True)
    copy = prepare_copy()
    scale = float(args.scale)

    folder = out / "walks" / "en"
    english = walk(copy, "C", folder, args.scale)
    cut_in_english = {cut["text"].casefold() for cut in cuts(folder, english, scale)}

    lines, sections, incomplete = [], [], bool(english.get("walk_error"))
    for language in args.languages:
        folder = out / "walks" / language
        report = walk(copy, language, folder, args.scale)
        incomplete |= bool(report.get("walk_error"))
        catalog = Catalog(copy / "po" / f"{language}.po")
        found, other = [], set()
        for cut in cuts(folder, report, scale):
            cut["english"] = catalog.english(cut["text"])
            if cut["english"] is None:
                other.add(cut["text"])  # File names and other content.
                continue
            cut["also_english"] = cut["english"].casefold() in cut_in_english
            found.append(cut)
        found.sort(key=lambda cut: cut["also_english"])
        for number, cut in enumerate(found, 1):
            cut["number"] = number
        mark(folder, out, language, found)

        title = f"{language}: {len(found)} cut off, {sum(c['also_english'] for c in found)} of them in English too"
        lines.append(title)
        rows = []
        for cut in found:
            note = " (also cut in English)" if cut["also_english"] else ""
            place = "" if cut["box"] else " (position unknown)"
            lines += [f"  {cut['number']:>3}. {cut['capture']['name']}{place}{note}",
                      f"       {language}: {cut['text']}", f"       en: {cut['english']}"]
            esc = html.escape
            picture = f'<a href="{esc(cut.get("image", ""))}">{{}}</a>'.format(
                f'<img src="{esc(cut["crop"])}" alt="">' if cut.get("crop") else "Whole screen")
            rows.append(f"<tr><td>{cut['number']}<td>{picture}<td lang={language}>{esc(cut['text'])}<br>"
                        f"<small>{esc(cut['english'])}</small><td>{esc(cut['capture']['name'])}<small>{esc(note)}</small>")
        if other:
            lines.append(f"  Not translations, so not marked: {len(other)} other shortened texts")
        lines += [f"  Not covered: {item}" for item in report.get("manual_review", [])]
        if report.get("walk_error"):
            lines.append(f"  INCOMPLETE: {report['walk_error']}")
        lines.append("")
        sections.append(f"<h2>{html.escape(title)}</h2>"
                        + (f"<p>Incomplete: {html.escape(report['walk_error'])}</p>" if report.get("walk_error") else "")
                        + f"<table><tr><th>#<th>Screen<th>Text<th>Where{''.join(rows)}</table>")
    if english.get("walk_error"):
        lines.append(f"English comparison INCOMPLETE: {english['walk_error']}")
    text = "\n".join(lines)
    (out / "report.txt").write_text(text + "\n", encoding="utf-8")
    (out / "index.html").write_text(PAGE % "".join(sections), encoding="utf-8")
    print("\n" + text)
    print(f"Open {out / 'index.html'}")
    return 1 if incomplete else 0


if __name__ == "__main__":
    raise SystemExit(main())
