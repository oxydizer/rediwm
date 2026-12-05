// Device-specific, replace-on-close pipeline cache. Invalid or unavailable
// cache files are a cache miss. Only the Vulkan session reaches this code.
#define _POSIX_C_SOURCE 200809L
#include "internal.h"
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <sys/stat.h>

enum { MAX_CACHE_BYTES = 16 * 1024 * 1024 };

static int cache_directory(void) {
    const char *base = getenv("XDG_CACHE_HOME"), *home = getenv("HOME");
    char path[PATH_MAX];
    if (!base || base[0] != '/') {
        if (!home || home[0] != '/' || snprintf(path, sizeof(path), "%s/.cache", home) >= (int)sizeof(path))
            return -1;
        base = path;
    }
    if (mkdir(base, 0700) && errno != EEXIST) return -1;
    int parent = open(base, O_RDONLY | O_CLOEXEC | O_DIRECTORY);
    if (parent < 0) return -1;
    if (mkdirat(parent, "rediwm", 0700) && errno != EEXIST) {
        close(parent);
        return -1;
    }
    int dir = openat(parent, "rediwm", O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW);
    close(parent);
    struct stat info;
    if (dir >= 0 && (fstat(dir, &info) != 0 || info.st_uid != geteuid() || (info.st_mode & 0022))) {
        close(dir);
        return -1;
    }
    return dir;
}

static void *load_cache(struct vk_device *device, const VkPhysicalDeviceProperties *props, size_t *size) {
    if (device->cache_dir < 0) return NULL;
    int fd = openat(device->cache_dir, device->cache_name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) return NULL;
    struct stat stat;
    void *bytes = NULL;
    if (!fstat(fd, &stat) && S_ISREG(stat.st_mode) && stat.st_uid == geteuid() &&
        stat.st_size >= (off_t)sizeof(VkPipelineCacheHeaderVersionOne) && stat.st_size <= MAX_CACHE_BYTES) {
        size_t length = stat.st_size;
        bytes = malloc(length);
        if (bytes) {
            size_t used = 0;
            while (used < length) {
                ssize_t n = read(fd, (char *)bytes + used, length - used);
                if (n < 0 && errno == EINTR) continue;
                if (n <= 0) break;
                used += n;
            }
            const VkPipelineCacheHeaderVersionOne *header = bytes;
            if (used == length && header->headerVersion == VK_PIPELINE_CACHE_HEADER_VERSION_ONE &&
                header->headerSize >= sizeof(*header) && header->headerSize <= length &&
                header->vendorID == props->vendorID && header->deviceID == props->deviceID &&
                !memcmp(header->pipelineCacheUUID, props->pipelineCacheUUID, VK_UUID_SIZE))
                *size = length;
            else {
                free(bytes);
                bytes = NULL;
            }
        }
    }
    close(fd);
    return bytes;
}
bool vk_cache_open(struct vk_device *device, const VkPhysicalDeviceProperties *props) {
    snprintf(device->cache_name, sizeof(device->cache_name), "vulkan-%08x-%08x-%08x.cache", props->vendorID,
             props->deviceID, props->driverVersion);
    device->cache_dir = cache_directory();
    size_t size = 0;
    void *bytes = load_cache(device, props, &size);
    VkPipelineCacheCreateInfo info = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_CACHE_CREATE_INFO, .initialDataSize = size, .pInitialData = bytes};
    VkResult result = vkCreatePipelineCache(device->dev, &info, NULL, &device->cache);
    free(bytes);
    if (result != VK_SUCCESS && size) {
        info.initialDataSize = 0;
        info.pInitialData = NULL;
        result = vkCreatePipelineCache(device->dev, &info, NULL, &device->cache);
    }
    return vk_ok(device, result, "create pipeline cache");
}
void vk_cache_close(struct vk_device *device) {
    size_t size = 0;
    if (device->cache_dir < 0) return;
    if (device->cache && !wl_list_empty(&device->pipelines) &&
        vkGetPipelineCacheData(device->dev, device->cache, &size, NULL) == VK_SUCCESS && size &&
        size <= MAX_CACHE_BYTES) {
        void *bytes = malloc(size);
        if (bytes && vkGetPipelineCacheData(device->dev, device->cache, &size, bytes) == VK_SUCCESS) {
            char temp[80];
            snprintf(temp, sizeof(temp), "%s.%ld", device->cache_name, (long)getpid());
            int fd = openat(device->cache_dir, temp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
            if (fd >= 0) {
                size_t used = 0;
                while (used < size) {
                    ssize_t n = write(fd, (char *)bytes + used, size - used);
                    if (n < 0 && errno == EINTR) continue;
                    if (n <= 0) break;
                    used += n;
                }
                if (!close(fd) && used == size)
                    renameat(device->cache_dir, temp, device->cache_dir, device->cache_name);
                unlinkat(device->cache_dir, temp, 0);
            }
        }
        free(bytes);
    }
    close(device->cache_dir);
}
