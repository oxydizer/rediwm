// Capability probing is performed only by an exec'd copy of the compositor,
// with no display/session, no live DRM file description, and no desktop fds.
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#include <xf86drm.h>
#ifdef __linux__
#include <sys/syscall.h>
#endif

// Implemented by scene_pass.c; the Vulkan backend owns the test graph.
bool rediwm_vulkan_probe_device(int drm_fd);

// The parent only reads the identity for the selected renderer's GPU.
// No primary device is opened, nor any Vulkan or EGL function called here.
char *rediwm_vulkan_probe_node(int renderer_fd, uint64_t *identity) {
    if (renderer_fd < 0) return NULL;
    char *name = drmGetRenderDeviceNameFromFd(renderer_fd);
    struct stat info;
    if (!name || lstat(name, &info) != 0 || !S_ISCHR(info.st_mode)) {
        free(name);
        return NULL;
    }
    *identity = (uint64_t)info.st_rdev;
    return name;
}

static bool close_inherited(void) {
#if defined(__linux__) && defined(SYS_close_range)
    // No fallback to guessing an fd limit. An unsupported kernel yields
    // an inconclusive result rather than sharing a sensitive desktop fd.
    return syscall(SYS_close_range, 3u, ~0u, 0u) == 0;
#elif defined(__FreeBSD__)
    closefrom(3);
    return true;
#else
    return false;
#endif
}

// Status: 0 supported, 1 capability test rejected, 2 could not run the test.
// Open the named render device after exec, never a primary/master/lease fd.
// Compare the actual node with the parent's identity; refuse path changes,
// even when they still name another render device.
int rediwm_vulkan_probe_run(const char *path, uint64_t identity) {
    if (getuid() == 0 || geteuid() == 0 || !close_inherited()) return 2;
    int fd = open(path, O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NOCTTY);
    if (fd < 0) return 2;
    struct stat info;
    const bool correct = fstat(fd, &info) == 0 && S_ISCHR(info.st_mode) &&
        (uint64_t)info.st_rdev == identity && drmGetNodeTypeFromFd(fd) == DRM_NODE_RENDER;
    int result = correct ? (rediwm_vulkan_probe_device(fd) ? 0 : 1) : 2;
    close(fd);
    return result;
}
