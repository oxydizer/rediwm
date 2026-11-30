#!/usr/bin/env python3
"""End-to-end tests for rediwm-video's headless thumbnail extractor."""

import shutil
import struct
import subprocess
import sys
import tempfile
from pathlib import Path


def run(command, **kwargs):
    return subprocess.run(
        command,
        check=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        **kwargs,
    )


def make_video(path, size="320x180", duration=5):
    run([
        "ffmpeg", "-loglevel", "error", "-y",
        "-f", "lavfi", "-i",
        f"color=black:size={size}:rate=10:duration={duration},"
        "geq=lum='32+4*N':cb=128:cr=128",
        "-an", "-c:v", "libx264", "-preset", "ultrafast",
        "-crf", "0", "-g", "10", "-pix_fmt", "yuv420p",
        str(path),
    ])


def set_matroska_duration(path, milliseconds):
    """Change the Segment Info Duration without changing video packets."""
    data = bytearray(path.read_bytes())
    marker = b"\x44\x89\x88"  # Duration element, 8-byte float payload.
    offset = data.find(marker)
    assert offset >= 0, "Matroska file has no 64-bit Duration element"
    data[offset + 3:offset + 11] = struct.pack(">d", milliseconds)
    path.write_bytes(data)


def thumbnail(helper, source):
    return subprocess.run(
        [str(helper), "--thumbnail", str(source)],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=30,
    )


def dimensions(png):
    assert png.startswith(b"\x89PNG\r\n\x1a\n"), "stdout is not a PNG"
    assert len(png) >= 24, "PNG header is truncated"
    assert png[12:16] == b"IHDR", "PNG has no IHDR"
    return struct.unpack(">II", png[16:24])


def gray_sample(png, width, height):
    decoded = run([
        "ffmpeg", "-loglevel", "error",
        "-i", "pipe:0",
        "-frames:v", "1",
        "-f", "rawvideo",
        "-pix_fmt", "gray",
        "pipe:1",
    ], input=png)
    assert len(decoded.stdout) == width * height
    return decoded.stdout[(height // 2) * width + width // 2]


def expect_success(helper, source):
    result = thumbnail(helper, source)
    assert result.returncode == 0, (
        f"{source.name}: extraction failed ({result.returncode}): "
        f"{result.stderr.decode(errors='replace')}"
    )
    return result.stdout


def expect_failure(helper, source):
    result = thumbnail(helper, source)
    assert result.returncode != 0, f"{source.name}: invalid video was accepted"
    assert not result.stdout, f"{source.name}: failure wrote partial PNG data"


def main():
    if shutil.which("ffmpeg") is None:
        print("SKIP: ffmpeg CLI is not installed")
        return

    helper = Path(sys.argv[1]).resolve()
    assert helper.is_file(), helper

    with tempfile.TemporaryDirectory(prefix="rediwm-video-thumbnails-") as directory:
        tmp = Path(directory)

        # Normal extraction must select a representative frame around 10%,
        # not blindly return the first frame.
        normal = tmp / "normal.mkv"
        make_video(normal)
        png = expect_success(helper, normal)
        width, height = dimensions(png)
        assert (width, height) == (128, 72), (width, height)
        level = gray_sample(png, width, height)
        assert 38 <= level <= 48, (
            f"expected a representative frame near 10%, got luma {level}"
        )
        print(f"normal extraction: {width}x{height}, representative luma {level}")

        # A zero Duration field exercises the no-duration path. The first
        # decoded frame is the only reliable fallback in this case.
        missing_duration = tmp / "missing-duration.mkv"
        make_video(missing_duration)
        set_matroska_duration(missing_duration, 0)
        png = expect_success(helper, missing_duration)
        width, height = dimensions(png)
        level = gray_sample(png, width, height)
        assert (width, height) == (128, 72)
        assert level <= 36, f"zero-duration input should use its first frame, got {level}"
        print(f"missing duration: first-frame fallback, luma {level}")

        # The metadata claims two minutes, but the actual stream is five
        # seconds. Seeking beyond the real end must still yield a usable
        # thumbnail from the final decoded frame.
        inaccurate_duration = tmp / "overreported-duration.mkv"
        make_video(inaccurate_duration)
        set_matroska_duration(inaccurate_duration, 120_000)
        png = expect_success(helper, inaccurate_duration)
        width, height = dimensions(png)
        level = gray_sample(png, width, height)
        assert (width, height) == (128, 72)
        assert level >= 150, f"expected the final available frame, got luma {level}"
        print(f"overreported duration: EOF fallback, luma {level}")

        # Portrait sources must fit the same 128-pixel longest-edge bound.
        portrait = tmp / "portrait.mkv"
        make_video(portrait, size="180x320", duration=2)
        png = expect_success(helper, portrait)
        assert dimensions(png) == (72, 128), dimensions(png)
        print("portrait extraction: 72x128")

        # A very short clip must not depend on seeking to a later frame.
        short = tmp / "short.mkv"
        make_video(short, duration=0.1)
        png = expect_success(helper, short)
        assert dimensions(png) == (128, 72)
        print("short video extraction: PASS")

        # Raw H.264 has no container Duration field.
        raw = tmp / "durationless.h264"
        run([
            "ffmpeg", "-loglevel", "error", "-y",
            "-f", "lavfi", "-i",
            "color=black:size=320x180:rate=10:duration=2,"
            "geq=lum='32+4*N':cb=128:cr=128",
            "-an", "-c:v", "libx264", "-preset", "ultrafast",
            "-crf", "0", "-f", "h264", str(raw),
        ])
        png = expect_success(helper, raw)
        assert dimensions(png) == (128, 72)
        print("raw H.264 without container duration: PASS")

        # Files without a video stream and corrupt files must fail cleanly.
        audio = tmp / "audio-only.mkv"
        run([
            "ffmpeg", "-loglevel", "error", "-y",
            "-f", "lavfi", "-i",
            "sine=frequency=440:sample_rate=44100:duration=1",
            "-c:a", "pcm_s16le", str(audio),
        ])
        expect_failure(helper, audio)

        corrupt = tmp / "corrupt.mp4"
        corrupt.write_bytes(b"this is not a video container")
        expect_failure(helper, corrupt)
        print("audio-only and corrupt inputs: clean failure")

    print("All video thumbnail integration tests passed.")


if __name__ == "__main__":
    main()
