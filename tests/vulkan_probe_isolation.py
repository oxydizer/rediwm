#!/usr/bin/env python3
"""Bounded Vulkan helper regression without a GPU or Vulkan/wlroots libraries.

The real C helper is linked against a controlled libdrm/renderer stand-in.
An actual inherited fd must be closed, and incorrect device identity or a
non-render node must never reach the capability test. The optional installed
binary check exercises the early CLI path with a safe non-DRM device.
"""
import argparse
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
HEADER = """#pragma once
#define DRM_NODE_RENDER 2
char *drmGetRenderDeviceNameFromFd(int);
int drmGetNodeTypeFromFd(int);
"""
HARNESS = r"""
#define _GNU_SOURCE
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#include <errno.h>
#include <xf86drm.h>

int rediwm_vulkan_probe_run(const char *, uint64_t);
char *rediwm_vulkan_probe_node(int, uint64_t *);
static int calls;
static int node_type = DRM_NODE_RENDER;
static bool supported = true;
static int leaked_fd = 200;

char *drmGetRenderDeviceNameFromFd(int fd) {
    return fd < 0 ? NULL : strdup("/dev/null");
}
int drmGetNodeTypeFromFd(int fd) {
    assert(fd >= 0);
    return node_type;
}
bool rediwm_vulkan_probe_device(int fd) {
    assert(fd >= 0);
    assert(fcntl(leaked_fd, F_GETFD) < 0 && errno == EBADF);
    calls++;
    return supported;
}
int main(int argc, char **argv) {
    assert(argc == 2);
    int source = open("/dev/null", O_RDONLY);
    assert(source >= 0);
    assert(dup2(source, leaked_fd) == leaked_fd);
    assert(fcntl(leaked_fd, F_GETFD) >= 0);

    uint64_t identity;
    char *name = rediwm_vulkan_probe_node(source, &identity);
    assert(name && !strcmp(name, "/dev/null"));
    // Metadata lookup does not close the parent's fd or call the renderer.
    assert(fcntl(leaked_fd, F_GETFD) >= 0 && calls == 0);
    free(name);

    int expected = 0;
    int expected_calls = 1;
    const char *path = "/dev/null";
    if (!strcmp(argv[1], "unsupported")) {
        supported = false;
        expected = 1;
    } else if (!strcmp(argv[1], "wrong-device")) {
        identity ^= 1;
        expected = 2;
        expected_calls = 0;
    } else if (!strcmp(argv[1], "primary")) {
        node_type = 0;
        expected = 2;
        expected_calls = 0;
    } else if (!strcmp(argv[1], "missing")) {
        path = "/nonexistent-rediwm-probe-node";
        expected = 2;
        expected_calls = 0;
    }
    assert(rediwm_vulkan_probe_run(path, identity) == expected);
    assert(calls == expected_calls);
    assert(fcntl(leaked_fd, F_GETFD) < 0 && errno == EBADF);
    return 0;
}
"""


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--binary", type=Path, help="optional compiled rediwm executable")
    args = parser.parse_args()
    if os.getuid() == 0 or os.geteuid() == 0:
        raise SystemExit("Run this test as a regular user")
    with tempfile.TemporaryDirectory(prefix="rediwm-vk-probe-") as temp:
        temp = Path(temp)
        (temp / "xf86drm.h").write_text(HEADER)
        (temp / "harness.c").write_text(HARNESS)
        exe = temp / "probe-test"
        subprocess.run(
            ["cc", "-std=c11", "-Wall", "-Wextra", "-Werror", "-I", str(temp),
             str(ROOT / "src/server/vulkan_probe.c"), str(temp / "harness.c"),
             "-o", str(exe)], check=True,
        )
        for case in ("supported", "unsupported", "wrong-device", "primary", "missing"):
            subprocess.run([str(exe), case], check=True, timeout=2)
            print(f"PASS isolated probe {case}")
        if args.binary:
            # The command must not start a compositor, even on the old
            # ordinary launch path. An unprivileged non-DRM node is refused.
            actual = subprocess.run(
                [str(args.binary.resolve()), "--internal-vulkan-probe", "/dev/null",
                 str(os.stat("/dev/null").st_rdev), str(os.getpid())],
                env={"XDG_RUNTIME_DIR": str(temp), "WLR_BACKENDS": "headless",
                     "WLR_RENDERER": "pixman"},
                capture_output=True, timeout=3,
            )
            assert actual.returncode == 2, (actual.returncode, actual.stderr)
            assert not list(temp.glob("wayland-*")), "helper started a Wayland compositor"
            print("PASS actual executable refuses non-render node without compositor startup")

    source = (ROOT / "src/server/renderer.zig").read_text()
    assert "return server.vulkan_probe.available(server);" in source
    assert "rediwm_vulkan_available(" not in source
    print("PASS Settings renderer query uses isolated capability lifecycle")


if __name__ == "__main__":
    main()
