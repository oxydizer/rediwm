// The renderer, allocator and outstanding buffers hold independent
// references. A backend can retain a buffer after its swapchain is gone.
#define _POSIX_C_SOURCE 200809L
#define WLR_USE_UNSTABLE
#include "render_device.h"
#include <stdlib.h>
#include <fcntl.h>
#include <xf86drm.h>
#include <drm_fourcc.h>
#include <wlr/util/log.h>
#include <unistd.h>
#include <wlr/interfaces/wlr_buffer.h>
#include <wlr/render/allocator.h>

struct owned_allocator {
    struct wlr_allocator base;
    struct owned_device *device;
};

struct render_buffer {
    struct wlr_buffer base;
    struct owned_device *device;
    struct gbm_bo *bo;
    struct wlr_dmabuf_attributes dma;
};

static int open_node(const char *path) {
    int fd = open(path, O_RDWR | O_CLOEXEC);
    if (fd < 0) {
        wlr_log_errno(WLR_ERROR, "Cannot open render node %s", path);
        return -1;
    }
    if (drmGetNodeTypeFromFd(fd) != DRM_NODE_RENDER) {
        wlr_log(WLR_ERROR, "%s is not a DRM render node", path);
        close(fd);
        return -1;
    }
    return fd;
}

static int render_node(struct wlr_backend *backend) {
    const char *path = getenv("WLR_RENDER_DRM_DEVICE");
    if (path) return open_node(path);
    int backend_fd = wlr_backend_get_drm_fd(backend);
    if (backend_fd >= 0) {
        char *node = drmGetRenderDeviceNameFromFd(backend_fd);
        if (!node) return -1;
        int fd = open_node(node);
        free(node);
        return fd;
    }
    // Headless backends have no DRM device of their own.
    int count = drmGetDevices2(0, NULL, 0);
    if (count <= 0) return -1;
    drmDevicePtr *devices = calloc(count, sizeof(*devices));
    if (!devices) return -1;
    int fd = -1;
    count = drmGetDevices2(0, devices, count);
    for (int i = 0; i < count && fd < 0; i++) {
        if (devices[i]->available_nodes & (1 << DRM_NODE_RENDER))
            fd = open_node(devices[i]->nodes[DRM_NODE_RENDER]);
    }
    if (count > 0) drmFreeDevices(devices, count);
    free(devices);
    return fd;
}

struct owned_device *owned_device_create(struct wlr_backend *backend) {
    int fd = render_node(backend);
    if (fd < 0) return NULL;
    struct owned_device *device = calloc(1, sizeof(*device));
    if (!device) {
        close(fd);
        return NULL;
    }
    device->fd = fd;
    device->refs = 1;
    return device;
}

bool owned_device_ensure_gbm(struct owned_device *device) {
    if (!device->gbm) {
        device->gbm = gbm_create_device(device->fd);
        if (device->gbm) wlr_log(WLR_DEBUG, "Created RediWM GBM device");
    }
    return device->gbm != NULL;
}

static struct owned_device *device_ref(struct owned_device *device) {
    device->refs++;
    return device;
}

void owned_device_unref(struct owned_device *device) {
    if (!device || --device->refs) return;
    wlr_drm_format_set_finish(&device->render);
    if (device->gbm) gbm_device_destroy(device->gbm);
    close(device->fd);
    free(device);
}

static void buffer_destroy(struct wlr_buffer *base) {
    struct render_buffer *buffer = wl_container_of(base, buffer, base);
    // Consumers (including the EGLImage addon) finish before storage goes.
    wlr_buffer_finish(base);
    wlr_dmabuf_attributes_finish(&buffer->dma);
    if (buffer->bo) gbm_bo_destroy(buffer->bo);
    owned_device_unref(buffer->device);
    free(buffer);
}

static bool get_dmabuf(struct wlr_buffer *base, struct wlr_dmabuf_attributes *attributes) {
    struct render_buffer *buffer = wl_container_of(base, buffer, base);
    *attributes = buffer->dma;
    return true;
}

static const struct wlr_buffer_impl buffer_impl = {
    .destroy = buffer_destroy,
    .get_dmabuf = get_dmabuf,
};

static bool export_planes(struct gbm_bo *bo, struct wlr_dmabuf_attributes *dma) {
    int planes = gbm_bo_get_plane_count(bo);
    if (planes <= 0 || planes > WLR_DMABUF_MAX_PLANES) return false;
    for (int i = 0; i < planes; i++) {
        dma->offset[i] = gbm_bo_get_offset(bo, i);
        dma->stride[i] = gbm_bo_get_stride_for_plane(bo, i);
        if (!dma->stride[i] || dma->stride[i] > INT32_MAX || dma->offset[i] > INT32_MAX) return false;
        dma->fd[i] = gbm_bo_get_fd_for_plane(bo, i);
        if (dma->fd[i] < 0) return false;
        dma->n_planes++;
    }
    return true;
}

static bool allocate(struct owned_device *device, const struct wlr_drm_format *format,
        struct render_buffer *buffer) {
    struct wlr_dmabuf_attributes *dma = &buffer->dma;
    if (!format->len || format->len > UINT32_MAX) return false;
    // An output supplies its intersection with display formats. A capture
    // source may instead have offered the whole set of sampleable layouts.
    bool implicit = false, linear = false;
    uint64_t *modifiers = calloc(format->len, sizeof(*modifiers));
    if (!modifiers) return false;
    unsigned count = 0;
    for (size_t i = 0; i < format->len; i++) {
        uint64_t modifier = format->modifiers[i];
        if (!wlr_drm_format_set_has(&device->render, format->format, modifier)) continue;
        if (modifier == DRM_FORMAT_MOD_INVALID) {
            implicit = true;
            continue;
        }
        modifiers[count++] = modifier;
        if (modifier == DRM_FORMAT_MOD_LINEAR) linear = true;
    }
    if (device->exporter && count && device->export_dmabuf(device->exporter, modifiers, count, dma)) {
        free(modifiers);
        return true;
    }
    if ((!count && !implicit) || !owned_device_ensure_gbm(device)) {
        free(modifiers);
        return false;
    }
    struct gbm_bo *bo = NULL;
    if (count) {
        bo = gbm_bo_create_with_modifiers2(device->gbm, dma->width, dma->height,
            dma->format, modifiers, count, GBM_BO_USE_RENDERING);
        if (bo) {
            dma->modifier = gbm_bo_get_modifier(bo);
            bool allowed = false;
            for (unsigned i = 0; i < count; i++) allowed |= dma->modifier == modifiers[i];
            if (!allowed) {
                gbm_bo_destroy(bo);
                bo = NULL;
            }
        }
    }
    free(modifiers);
    if (bo) {
        buffer->bo = bo;
        return export_planes(bo, dma);
    }
    if (!implicit && !linear) return false;
    // Legacy GBM can guarantee linear placement, but no other explicit
    // layout. Never reinterpret an explicit-only request as implicit.
    unsigned flags = GBM_BO_USE_RENDERING | GBM_BO_USE_SCANOUT;
    if (!implicit) flags |= GBM_BO_USE_LINEAR;
    dma->modifier = implicit ? DRM_FORMAT_MOD_INVALID : DRM_FORMAT_MOD_LINEAR;
    buffer->bo = gbm_bo_create(device->gbm, dma->width, dma->height, dma->format, flags);
    return buffer->bo && export_planes(buffer->bo, dma);
}

static struct wlr_buffer *create_buffer(struct wlr_allocator *base, int width, int height,
        const struct wlr_drm_format *format) {
    struct owned_allocator *allocator = wl_container_of(base, allocator, base);
    if (width <= 0 || height <= 0 || width > allocator->device->max_size ||
            height > allocator->device->max_size) return NULL;
    struct render_buffer *buffer = calloc(1, sizeof(*buffer));
    if (!buffer) return NULL;
    buffer->dma = (struct wlr_dmabuf_attributes){.width = width, .height = height, .format = format->format};
    if (!allocate(allocator->device, format, buffer)) {
        wlr_dmabuf_attributes_finish(&buffer->dma);
        if (buffer->bo) gbm_bo_destroy(buffer->bo);
        free(buffer);
        return NULL;
    }
    buffer->device = device_ref(allocator->device);
    wlr_buffer_init(&buffer->base, &buffer_impl, width, height);
    return &buffer->base;
}

static void allocator_destroy(struct wlr_allocator *base) {
    struct owned_allocator *allocator = wl_container_of(base, allocator, base);
    owned_device_unref(allocator->device);
    free(allocator);
}

static const struct wlr_allocator_interface allocator_impl = {
    .create_buffer = create_buffer,
    .destroy = allocator_destroy,
};

struct wlr_allocator *owned_device_allocator(struct owned_device *device) {
    struct owned_allocator *allocator = calloc(1, sizeof(*allocator));
    if (!allocator) return NULL;
    allocator->device = device_ref(device);
    wlr_allocator_init(&allocator->base, &allocator_impl, WLR_BUFFER_CAP_DMABUF);
    return &allocator->base;
}
