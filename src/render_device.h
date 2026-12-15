// Shared by RediWM renderers. A returned wlr_buffer owns its storage and
// never needs to call back into a live graphics context on release.
#pragma once
#include <gbm.h>
#include <wlr/backend.h>
#include <wlr/render/allocator.h>
#include <wlr/render/dmabuf.h>
#include <wlr/render/drm_format_set.h>

struct wlr_renderer;
struct owned_device {
    struct gbm_device *gbm;
    struct wlr_renderer *exporter; // borrowed until renderer teardown
    bool (*export_dmabuf)(struct wlr_renderer *, const uint64_t *, unsigned, struct wlr_dmabuf_attributes *);
    int fd;
    unsigned refs;
    int max_size;
    struct wlr_drm_format_set render;
};

struct owned_device *owned_device_create(struct wlr_backend *);
void owned_device_unref(struct owned_device *);

bool owned_device_ensure_gbm(struct owned_device *);
struct wlr_allocator *owned_device_allocator(struct owned_device *);
