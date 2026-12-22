#!/usr/bin/env python3
"""Test the Zig engine owner with generated WAVs and paced null output."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import wave


def wav(path, frames):
    with wave.open(str(path), "wb") as out:
        out.setnchannels(1)
        out.setsampwidth(2)
        out.setframerate(8000)
        out.writeframes(b"\x00\x00" * frames)


def main(exe):
    with tempfile.TemporaryDirectory(prefix="rediwm-native-engine-") as temp:
        folder = Path(temp)
        short = folder / "short.wav"
        long = folder / "long.wav"
        wav(short, 1600)
        wav(long, 16000)
        subprocess.run([exe, str(short), str(long), str(folder / "missing.wav")],
                       env=dict(os.environ, REDIWM_TEST_AUDIO_ENGINE="1"),
                       check=True, timeout=15)


if __name__ == "__main__":
    main(sys.argv[1])
