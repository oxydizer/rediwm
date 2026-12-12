"""Native integration and qualification for GPU-resident recording."""
import json
import os
from pathlib import Path
import socket
import statistics
import subprocess
import sys
import tempfile
import time

from PIL import Image, ImageChops, ImageStat

from capture import wait_for_capture_sessions
from ipc_client import IPCClient, ROOT, spawn_compositor, stop_process
from memory_retention import drm_memory
from recording import (build_failpoints, build_timings, expected_backend, probe,
                       recording_shortcut, run_dmabuf_vaapi, timing_stats)
from screenshot_tool import picker_button_x, wait_for


def packet_data(movie):
    return json.loads(subprocess.check_output([
        "ffprobe", "-v", "error", "-show_packets", "-show_data_hash", "sha256", "-of", "json", str(movie),
    ]))["packets"]


def run_gpu_capture():
    """Exercise the real pool plus injected failures at its transport and encoder boundaries."""
    assert any(Path("/dev/dri").glob("renderD*")), "GPU capture qualification requires a DRM render node"
    crop = (40, 40, 440, 240)
    size = (crop[2] - crop[0], crop[3] - crop[1])
    hardware = expected_backend(size)
    assert hardware.startswith("VAAPI"), "GPU capture qualification requires a VAAPI encoder"
    with tempfile.TemporaryDirectory(prefix="rediwm-recording-gpu-") as directory:
        tmp = Path(directory)
        hook = build_failpoints(tmp)
        _, copy_timings = build_timings(tmp)
        process, log = spawn_compositor(
            tmp, scale="auto", renderer="gles2", config_content="[compositor]\nxwayland = false\n",
            env_extra={"HOME": str(tmp), "XDG_CACHE_HOME": str(tmp / "cache"),
                       "LD_PRELOAD": f"{copy_timings}:{hook}", "REDIWM_RECORDER_GPU_CAPTURE": "1",
                       "REDIWM_TEST_FAILPOINT": "gpu_stall"},
        )
        recorder = None
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                ipc.require_renderer()
                ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                output = ipc.get_outputs()[0]["name"]
                baseline = tmp / "screen.png"
                ipc.screenshot(path=str(baseline), output=output)
                screen = Image.open(baseline).convert("RGB")
                expected = screen.crop(crop)
                display = next(p.name for p in tmp.glob("wayland-*") if not p.name.endswith(".lock"))

                def record(label, expected_backend_name, peak, *, failpoint="", fallback=None,
                           change=False, gpu=True, fixed_time=False):
                    nonlocal recorder
                    movie = tmp / f"{label}.mp4"
                    recorder_log = tmp / f"{label}.log"
                    log_start = Path(log.name).stat().st_size
                    env = dict(os.environ, LD_PRELOAD=str(hook), REDIWM_TEST_GPU_AUDIT="1",
                               REDIWM_TEST_FAILPOINT=failpoint, REDIWM_RECORDER_GPU_CAPTURE=str(int(gpu)))
                    if fixed_time:
                        env["REDIWM_TEST_FIXED_CLIP_TIME"] = "1"
                    with recorder_log.open("w") as sink, socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
                        connection.connect(str(tmp / display))
                        recorder = subprocess.Popen(
                            [str(ROOT / "zig-out/bin/rediwm-recorder"), "--managed", output, str(movie),
                             str(crop[0]), str(crop[1]), str(size[0]), str(size[1]), "1"],
                            stdin=connection, stdout=sink, stderr=sink, env=env,
                        )
                    wait_for_capture_sessions(ipc, 1, f"{label}: capture did not start")
                    wait_for(lambda: next(tmp.glob(movie.name + ".part-*"), None), f"{label}: no frames received")
                    assert not movie.exists(), f"{label}: published before stop"
                    end = time.monotonic() + 1.05
                    position = 0
                    while time.monotonic() < end:
                        ipc.move_cursor(500 + (position % 3) * 60, 310 + (position % 4) * 40, output=output)
                        position += 1
                    assert position >= 10, f"{label}: compositor stopped responding under capture load"
                    if change:
                        # Headless custom modes follow the logical output size times its scale.
                        ipc.request(query="set_output_config", params={"output": output, "scale": 1.5})
                    else:
                        # Leave a capture request waiting for damage while the encoder drains.
                        time.sleep(0.2)
                        recorder.terminate()
                    assert recorder.wait(timeout=12) == 0, recorder_log.read_text()
                    text = recorder_log.read_text()
                    wait_for_capture_sessions(ipc, 0, f"{label}: capture did not stop")
                    assert probe(movie, minimum_duration=0 if fixed_time else 0.8) == size, f"{label}: wrong capture dimensions"
                    assert not list(tmp.glob(movie.name + ".part-*")), f"{label}: temporary file left behind"
                    backends = [line for line in text.splitlines() if "recording with " in line]
                    assert len(backends) == 1 and f"recording with {expected_backend_name}" in backends[0], text
                    assert ("gpu capture recording through 4 dmabuf buffers" in text) == (peak == 4), text
                    if fallback:
                        assert f"{fallback}; using SHM" in text, text
                    audit, = [line for line in text.splitlines() if line.startswith("gpu-audit ")]
                    counts = dict(field.split("=") for field in audit.split()[1:])
                    assert counts["open"] == counts["live"] == "0", audit
                    assert int(counts["peak"]) == peak, audit
                    if gpu:
                        assert int(counts["exported"]) >= 3, audit
                    if peak == 4:
                        assert counts["imports"] == "4", audit
                    elif peak == 2:
                        assert counts["imports"] == "3", audit
                    png = tmp / f"{label}.png"
                    subprocess.run(["ffmpeg", "-v", "error", "-i", str(movie),
                                    "-frames:v", "1", "-threads", "1", str(png)], check=True, timeout=8)
                    difference = ImageChops.difference(Image.open(png).convert("RGB"), expected)
                    assert max(ImageStat.Stat(difference).mean) < 7, f"{label}: incorrect crop or colour"
                    copies = [int(line.split()[2]) for line in Path(log.name).read_bytes()[log_start:].decode().splitlines()
                              if line.startswith("compositor-timing capture-copy ")]
                    return packet_data(movie), text, copies

                _, _, normal_copies = record("vaapi", hardware, 4)
                record("wayland-rejection", hardware, 0, failpoint="gpu_wayland", fallback="CaptureDmabufRejected")
                record("prime-rejection", hardware, 2, failpoint="gpu_prime", fallback="VaapiPrimeImportRejected")
                record("vpp-failure", hardware, 4, failpoint="gpu_vpp", fallback="CannotCreateVideoPipeline")
                record("software-encoder", "software", 4, failpoint="gpu_software")
                baseline_packets, _, _ = record("shm-software", "software", 0, failpoint="gpu_software",
                                                gpu=False, fixed_time=True)
                fallback_packets, _, _ = record("all-fallback", "software", 2, failpoint="gpu_all_fallback",
                                                fallback="VaapiPrimeImportRejected", fixed_time=True)
                assert len(baseline_packets) == len(fallback_packets) == 1
                assert (tmp / "shm-software.mp4").read_bytes() == (tmp / "all-fallback.mp4").read_bytes()

                packets, text, stalled_copies = record("stalled", hardware, 4, failpoint="gpu_stall")
                presented = [int(line.split()[1]) for line in text.splitlines()
                             if line.startswith("capture-presentation-ms ")]
                encoded = [round(float(packet["pts_time"]) * 1000) for packet in packets]
                assert len(encoded) >= 5, encoded
                assert encoded == [pts - presented[0] for pts in presented[:len(encoded)]], (encoded, presented)
                normal_copy = timing_stats(normal_copies)
                stalled_copy = timing_stats(stalled_copies)
                assert normal_copy[0] >= 5 and stalled_copy[0] >= 5
                assert max(stalled_copies) < 65000, "a compositor copy waited for the injected 65 ms recorder stall"
                print(f"capture-copy p95 under normal/stalled VPP delivery: {normal_copy[2]}/{stalled_copy[2]} µs")

                record("constraints-change", hardware, 4, change=True)

                # Lock stops the compositor-managed recorder. Launch it
                # through the normal picker so it owns the private connection.
                start = Path(log.name).stat().st_size
                videos = tmp / "Videos"
                recording_shortcut(ipc)
                ipc.click_at(picker_button_x(screen.width, "monitor"), 45)
                wait_for_capture_sessions(ipc, 1, "managed recorder did not start")
                wait_for(lambda: next(videos.glob("*.part-*"), None), "managed recorder received no frames")
                for position in range(6):
                    ipc.move_cursor(500 + position * 60, 310, output=output)
                    ipc.wait_for_frame()
                ipc.key(29, True)
                ipc.key(56, True)
                ipc.key(38, True)
                locked = wait_for(lambda: next(videos.glob("*.mp4"), None), "lock did not finalize stalled recording")
                assert probe(locked) == (1920, 1080)
                assert not list(videos.glob("*.part-*"))
                assert process.poll() is None
                managed = Path(log.name).read_bytes()[start:].decode()
                assert "gpu capture recording through 4 dmabuf buffers" in managed, managed
                assert "capture-presentation-ms " in managed, managed
        except Exception:
            log.flush()
            print(Path(log.name).read_text()[-6000:])
            for recorder_log in sorted(tmp.glob("*.log")):
                if recorder_log != Path(log.name):
                    print(recorder_log.name, recorder_log.read_text()[-2000:])
            raise
        finally:
            if recorder is not None and recorder.poll() is None:
                stop_process(recorder)
            stop_process(process)
            log.close()
    print("screen recording: DMA-BUF transport, independent fallback, pool retirement and timestamps passed")


def read_profile(recorded, stages):
    frames = {}
    assert "compositor-profile-dropped " not in recorded, "compositor profiling buffer overflow"
    for line in recorded.splitlines():
        if line.startswith("compositor-profile "):
            _, frame, phase, wall, cpu, count = line.split()
            frames.setdefault(int(frame), {})[phase] = [int(wall), int(cpu), int(count)]
        elif line.startswith("compositor-switches "):
            _, frame, voluntary, involuntary = line.split()
            frames.setdefault(int(frame), {})["switches"] = [int(voluntary), int(involuntary)]
    assert len(frames) == len(stages[("compositor", "capture-copy")]) >= 90, "incomplete compositor profile"
    return list(frames.values())


def recorder_resources(pid):
    proc = Path(f"/proc/{pid}")
    rss = next(int(line.split()[1]) for line in (proc / "status").read_text().splitlines()
               if line.startswith("VmRSS:"))
    clients = drm_memory(proc) or {}
    allocations = {}
    for identity, counters in clients.items():
        totals = {key: value for key, value in counters.items() if key.startswith("drm-total-")}
        allocations[identity] = totals or {key: value for key, value in counters.items() if key.startswith("drm-memory-")}
    return rss, len(list((proc / "fd").iterdir())), allocations


def check_resources(samples):
    assert len(samples) >= 2
    first_rss, first_fds, first_drm = samples[0]
    assert all(fds <= first_fds for _, fds, _ in samples), samples
    assert (max(rss for rss, _, _ in samples) - first_rss) * 1024 <= 24_000_000, samples
    assert first_drm and all(first_drm.values()), "DRM client allocations unavailable in fdinfo"
    for _, _, drm in samples:
        assert drm.keys() == first_drm.keys(), drm
        assert all(drm[client].keys() == regions.keys() for client, regions in first_drm.items()), drm
    for client, regions in first_drm.items():
        for region, first in regions.items():
            values = [drm[client][region] for _, _, drm in samples]
            print(f"endurance DRM {client} {region} first/final/peak {first}/{values[-1]}/{max(values)} KiB")
            assert values[-1] <= first, (client, region, values)


def run_timings(*, gpu=False, duration=12, qualify=False, stress=False, profile=None):
    """C1 baseline: decompose the per-frame recording cost with fixtures.

    `tests/recorder_timings.c` times the recorder's FFmpeg stages and
    `tests/capture_copy_timings.c` times wlroots' capture copy in the
    compositor. A constant cursor-motion load keeps damage flowing, so the
    recorder requests frames at its ~30 Hz ceiling for about 12 seconds
    (about 350 frames, the Batch B measurement load). Every stage line
    lands in the shared log; the summary is the reproducible SHM baseline
    the GPU-resident capture batches have to beat.
    """
    with tempfile.TemporaryDirectory(prefix="rediwm-recording-timings-") as directory:
        tmp = Path(directory)
        recorder_hook, compositor_hook = build_timings(tmp)
        compositor_env = {"HOME": str(tmp), "XDG_CACHE_HOME": str(tmp / "cache"),
                          "LD_PRELOAD": str(compositor_hook)}
        recorder_env = dict(os.environ, LD_PRELOAD=str(recorder_hook), REDIWM_RECORDER_GPU_CAPTURE=str(int(gpu)))
        if profile is not None:
            compositor_env["REDIWM_TIMING_DETAIL"] = profile["mode"]
            recorder_env["REDIWM_TIMING_DETAIL"] = "1"
        process, log = spawn_compositor(
            tmp, scale="auto" if qualify else "1", config_content="[compositor]\nxwayland = false\n",
            renderer="gles2" if profile is not None else None, env_extra=compositor_env,
        )
        other = None
        sync_probe = None
        resource_samples = []
        sync_log = tmp / "sync.log"
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                output = ipc.get_outputs()[0]["name"]
                if qualify:
                    ipc.request(query="set_output_config", params={"output": output, "scale": 1.5})
                baseline = tmp / "screen.png"
                ipc.screenshot(path=str(baseline), output=output)
                clean = Image.open(baseline).convert("RGB")
                if qualify:
                    assert clean.size == (1920, 1080), f"wrong qualification size: {clean.size}"
                timing_log_start = Path(log.name).stat().st_size
                display = next(p.name for p in tmp.glob("wayland-*") if not p.name.endswith(".lock"))

                movie = tmp / "timings.mp4"
                with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
                    connection.connect(str(tmp / display))
                    other = subprocess.Popen(
                        [str(ROOT / "zig-out/bin/rediwm-recorder"), "--managed", output, str(movie)],
                        stdin=connection, stdout=log, stderr=log,
                        env=recorder_env,
                    )
                wait_for_capture_sessions(ipc, 1, "timings capture did not start")
                wait_for(lambda: next(tmp.glob("timings.mp4.part-*"), None), "timings recorder received no frames")

                # Constant cursor motion: every frame carries damage, so each
                # capture request is served at the recorder's own ceiling.
                load_start = time.monotonic()
                deadline = load_start + duration
                next_sample = load_start + 5
                position = 0
                while time.monotonic() < deadline:
                    ipc.move_cursor(400 + 60 * (position % 3), 300 + 40 * (position % 4), output=output)
                    position += 1
                    if stress and time.monotonic() >= next_sample:
                        resource_samples.append(recorder_resources(other.pid))
                        if sync_probe is None:
                            with sync_log.open("w") as sink:
                                sync_probe = subprocess.Popen([sys.executable, str(Path(__file__).with_name("recording.py")), "--dmabuf-sync"],
                                                              stdout=sink, stderr=sink)
                        next_sample += 5
                load_seconds = time.monotonic() - load_start
                other.terminate()
                assert other.wait(timeout=10) == 0, "the timed recording did not finalize"
                assert not list(tmp.glob("timings.mp4.part-*")), "recorder left a temporary file behind"
                assert probe(movie, minimum_duration=0.95) == clean.size
                if qualify:
                    packets = packet_data(movie)
                wait_for_capture_sessions(ipc, 0, "timings capture did not stop")
                if profile is not None:
                    stop_process(process)
                    assert process.returncode == 0, "compositor did not drain its profile at exit"
                log.flush()
                recorded = Path(log.name).read_bytes()[timing_log_start:].decode()
        except Exception:
            log.flush()
            print(Path(log.name).read_text()[-10000:])
            raise
        finally:
            if other is not None and other.poll() is None:
                stop_process(other)
            if process.poll() is None:
                stop_process(process)
            log.close()
            if sync_probe is not None:
                try:
                    sync_probe.wait(timeout=10)
                finally:
                    if sync_probe.poll() is None:
                        stop_process(sync_probe)

        if stress:
            sync_evidence = sync_log.read_text()
            print(sync_evidence.strip())
            assert sync_probe.returncode == 0 and "synchronization held" in sync_evidence, sync_evidence
            check_resources(resource_samples)
            pts = [float(packet["pts_time"]) for packet in packets]
            sample = 15
            first_count = sum(5 <= timestamp < 5 + sample for timestamp in pts)
            last_count = sum(load_seconds - sample <= timestamp < load_seconds for timestamp in pts)
            assert first_count >= 10 * sample and last_count >= 0.95 * first_count, (first_count, last_count)
            print(f"endurance {load_seconds:.1f}s: {first_count}/{last_count} frames in first/last {sample}s, "
                  f"RSS sample range {min(rss for rss, _, _ in resource_samples)}–"
                  f"{max(rss for rss, _, _ in resource_samples)} KiB, peak {max(fds for _, fds, _ in resource_samples)} FDs")

        text = recorded
        backend = next((line for line in text.splitlines() if "recording with" in line), "")
        assert backend, "the recorder did not name its backend:\n" + text[-2000:]
        stages = {}
        for line in text.splitlines():
            parts = line.split()
            if len(parts) >= 3 and parts[0] == "recorder-timing":
                stages.setdefault(("recorder", parts[1]), []).append(int(parts[2]))
            elif len(parts) >= 4 and parts[0] == "compositor-timing":
                stages.setdefault(("compositor", parts[1]), []).append(int(parts[2]))
        for (owner, stage), samples in sorted(stages.items()):
            count, median, p95, p99 = timing_stats(samples)
            print(f"timings {owner} {stage} count {count} median {median} p95 {p95} p99 {p99} (us/frame)")
        if profile is not None:
            profile["compositor_frames_ns"] = read_profile(recorded, stages)
            profile["stages_us"] = {f"{owner}/{phase}": values for (owner, phase), values in stages.items()}
        # Delivery rate and compositor main-loop occupancy: the load seconds
        # are the denominator, the conversion count is the frames the
        # recorder actually encoded, and capture-copy is main-loop time.
        frames = len(packets) if qualify else timing_stats(stages.get(("recorder", "conversion"), []))[0]
        if frames and load_seconds > 0:
            print(f"timings delivery {frames} frames over {load_seconds:.1f} s ({frames / load_seconds:.1f} fps at the 33 ms ceiling)")
        copies = timing_stats(stages.get(("compositor", "capture-copy"), []))
        if copies[0]:
            occupancy = copies[1] / (33.3 * 1000) * 100
            print(f"timings occupancy compositor main loop {copies[1]} us median per frame ({occupancy:.2f}% of a 33.3 ms frame budget)")
        # Every pipeline stage that the selected backend exercises must have
        # a full run of samples behind it.
        if qualify:
            peak_rss, = [int(line.split()[1]) for line in text.splitlines() if line.startswith("recorder-maxrss-kib ")]
            print(f"timings peak recorder RSS {peak_rss} KiB ({backend})")
            assert "VAAPI" in backend and copies[0] >= 90 and frames >= 90, text[-2000:]
            if gpu:
                assert "gpu capture recording through 4 dmabuf buffers" in text, text[-2000:]
                assert not stages.get(("compositor", "readback")), "GPU capture read pixels back"
                for stage in ("conversion", "upload", "download"):
                    assert not stages.get(("recorder", stage)), f"GPU capture used CPU {stage}"
                vpp = timing_stats(stages.get(("recorder", "vpp"), []))
                cpu = timing_stats(stages.get(("recorder", "cpu"), []))
                assert vpp[0] >= 90 and cpu[0] >= 90, (vpp, cpu)
                return frames / load_seconds, peak_rss, Path(backend.split()[-1]), stages
            assert stages.get(("compositor", "readback")), "SHM baseline did not exercise readback"
            assert stages.get(("recorder", "upload")), "SHM baseline did not exercise upload"
        assert timing_stats(stages.get(("recorder", "conversion"), []))[0] >= 90, \
            "too few conversion samples for a baseline:\n" + text[-2000:]
        assert timing_stats(stages.get(("compositor", "capture-copy"), []))[0] >= 90, \
            "too few capture copy samples for a baseline:\n" + text[-2000:]
        if "VAAPI" in backend:
            assert timing_stats(stages.get(("recorder", "upload"), []))[0] >= 90, \
                "the VAAPI backend never uploaded a frame:\n" + text[-2000:]
        print(f"screen recording: SHM cost baseline recorded ({backend}) passed")
        if qualify:
            return frames / load_seconds, peak_rss, Path(backend.split()[-1]), stages


def run_gpu_performance():
    baseline_rate, baseline_rss, _, _ = run_timings(qualify=True)
    gpu_rate, gpu_rss, node, stages = run_timings(qualify=True, gpu=True)
    # Gate 3 uses the isolated 1080p probe. The in-situ wait above also
    # includes the compositor's outstanding work on the capture surface.
    vpp_medians = run_dmabuf_vaapi(size=(1920, 1080), node=node)
    _, _, copy_p95, _ = timing_stats(stages[("compositor", "capture-copy")])
    _, cpu_median, _, _ = timing_stats(stages[("recorder", "cpu")])
    assert copy_p95 <= 250, f"capture-copy p95 {copy_p95} µs exceeds 250 µs"
    assert cpu_median <= 400, f"recorder CPU median {cpu_median} µs exceeds 400 µs"
    assert vpp_medians and max(vpp_medians.values()) <= 600, vpp_medians
    assert gpu_rate >= 0.95 * baseline_rate, (baseline_rate, gpu_rate)
    assert (gpu_rss - baseline_rss) * 1024 <= 24_000_000, (baseline_rss, gpu_rss)
    print("screen recording: 1080p DMA-BUF performance and RSS gates passed")


def run_gpu_profile(path):
    """Five 1080p comparisons, retaining samples even when a timing gate fails."""
    modes = {"shm": (False, "inline"), "gpu-inline": (True, "inline"), "gpu-buffered": (True, "buffered")}
    order = list(modes)
    evidence = []
    with path.open("x") as report:
        for trial in range(5):
            for name in order:
                gpu, mode = modes[name]
                print(f"profile trial {trial + 1}: {name}", flush=True)
                profile = {"trial": trial + 1, "name": name, "mode": mode}
                rate, rss, node, _ = run_timings(qualify=True, gpu=gpu, profile=profile)
                profile.update(rate=rate, peak_rss_kib=rss, node=str(node))
                evidence.append(profile)
                report.write(json.dumps(profile) + "\n")
                report.flush()
            order = order[1:] + order[:1]

    for name in modes:
        measurements = [timing_stats(item["stages_us"]["compositor/capture-copy"])[1:]
                        for item in evidence if item["name"] == name]
        print(f"{name} median/p95/p99 (µs): {measurements}")
        print(f"{name} sample variance (µs²): {[round(statistics.variance(values), 2) for values in zip(*measurements)]}")
    overruns = [(item["trial"], item["name"], timing_stats(item["stages_us"]["compositor/capture-copy"])[2])
                for item in evidence if item["name"] != "shm"
                and timing_stats(item["stages_us"]["compositor/capture-copy"])[2] > 250]
    assert not overruns, f"1080p compositor copy p95 gate exceeded: {overruns}"
