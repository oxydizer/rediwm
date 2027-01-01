#!/usr/bin/env python3
"""Check source and staged copies of every shipped event-sound theme."""
import configparser
import hashlib
from pathlib import Path
import re
import sys
import wave

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "assets/sounds"
THEMES = {
    "enterprise-lcars": "Enterprise LCARS",
    "glass-marbles": "Glass Marbles",
    "machined-steel-asmr": "Machined Steel ASMR",
    "walnut-felt": "Walnut & Felt",
}
ALIASES = ("message.wav", "message-new-email.wav")
EVENTS = re.search(
    r"pub const Event = enum \{(.*?)pub fn parse",
    (ROOT / "src/audio/sound_catalog.zig").read_text(),
    re.S,
).group(1)
EVENT_NAMES = {quoted or plain for quoted, plain in re.findall(r'(?m)^\s*(?:@"([a-z0-9-]+)"|([a-z0-9_]+)),', EVENTS)}


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def check(root):
    root = Path(root)
    common = None
    for id, name in THEMES.items():
        pack = root / id
        source = SOURCE / id
        assert pack.is_dir() and not pack.is_symlink(), pack
        cp = configparser.ConfigParser(interpolation=None)
        cp.read(pack / "index.theme")
        index = cp["Sound Theme"]
        assert index["Name"] == name, id
        assert index["Directories"] == "stereo" and cp["stereo"]["OutputProfile"] == "stereo", id
        assert index["Inherits"] == "freedesktop", id
        assert (pack / "LICENSE").is_file() and "CC0 1.0 Universal" in (pack / "LICENSE").read_text(), id
        assert (pack / "README.md").is_file(), id
        files = {p.name for p in (pack / "stereo").glob("*.wav")}
        expected = {p.name for p in (source / "stereo").glob("*.wav")}
        assert files == expected and len(files) == 50, (id, files ^ expected)
        assert {event + ".wav" for event in EVENT_NAMES} <= files, (id, EVENT_NAMES)
        assert {"bell-window-system.wav", "bell-terminal.wav"} <= files, id
        assert common is None or files == common, id
        common = files
        if root.resolve() == SOURCE.resolve():
            assert {p.name for p in pack.iterdir()} == {"index.theme", "LICENSE", "README.md", "stereo"}, pack
        for file in ("index.theme", "LICENSE", "README.md", *("stereo/" + p for p in sorted(files))):
            path = pack / file
            assert path.is_file() and not path.is_symlink(), path
            assert digest(path) == digest(source / file), path
            if path.suffix == ".wav":
                with wave.open(str(path)) as sound:
                    assert (sound.getnchannels(), sound.getsampwidth(), sound.getframerate(), sound.getcomptype()) == (2, 2, 44100, "NONE"), path
                    assert sound.getnframes() > 0 and len(sound.readframes(sound.getnframes())) == sound.getnframes() * 4, path
        original = digest(pack / "stereo/message-new-instant.wav")
        assert all(digest(pack / "stereo" / alias) == original for alias in ALIASES), id
    print(f"PASS: four complete sound themes, 200 valid WAV filenames, licenses and aliases ({root})")


if __name__ == "__main__":
    check(Path(sys.argv[1]) if len(sys.argv) > 1 else SOURCE)
