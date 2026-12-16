// The frame another DRM master left on a connector, as a dmabuf wlr_buffer:
// the greeter's last frame for a session started beside it
// (session/dm_handoff.zig, plans/greeter-handover.md stage 4). Reads the
// connector's CRTC, that CRTC's primary framebuffer (drmModeGetFB2, which
// gives buffer handles only to the DRM master), exports each plane as a
// dmabuf and closes the GEM handles at once. The buffer then keeps the
// memory alive after the previous owner exits.
#define _POSIX_C_SOURCE 200809L
#define WLR_USE_UNSTABLE
#include <drm_fourcc.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <xf86drm.h>
#include <xf86drmMode.h>
#include <wlr/backend.h>
#include <wlr/backend/drm.h>
#include <wlr/interfaces/wlr_buffer.h>
#include <wlr/render/dmabuf.h>
#include <wlr/types/wlr_output.h>
#include <wlr/util/log.h>

#include "output_inherit.h"

struct inherited_buffer {
    struct wlr_buffer base;
    struct wlr_dmabuf_attributes dmabuf;
};

static void inherited_destroy(struct wlr_buffer *base) {
    struct inherited_buffer *buffer = wl_container_of(base, buffer, base);
    wlr_buffer_finish(base);
    wlr_dmabuf_attributes_finish(&buffer->dmabuf);
    free(buffer);
}

static bool inherited_get_dmabuf(struct wlr_buffer *base, struct wlr_dmabuf_attributes *out) {
    struct inherited_buffer *buffer = wl_container_of(base, buffer, base);
    *out = buffer->dmabuf;
    return true;
}

static const struct wlr_buffer_impl inherited_impl = {
    .destroy = inherited_destroy,
    .get_dmabuf = inherited_get_dmabuf,
};

static uint32_t connector_crtc(int fd, uint32_t connector) {
    uint32_t crtc = 0;
    drmModeObjectProperties *props = drmModeObjectGetProperties(fd, connector, DRM_MODE_OBJECT_CONNECTOR);
    if (!props) return 0;
    for (uint32_t i = 0; i < props->count_props && !crtc; i++) {
        drmModePropertyRes *prop = drmModeGetProperty(fd, props->props[i]);
        if (!prop) continue;
        if (strcmp(prop->name, "CRTC_ID") == 0) crtc = (uint32_t)props->prop_values[i];
        drmModeFreeProperty(prop);
    }
    drmModeFreeObjectProperties(props);
    return crtc;
}

struct wlr_buffer *rediwm_output_inherit_frame(struct wlr_output *output) {
    if (!wlr_output_is_drm(output)) return NULL;
    const int fd = wlr_backend_get_drm_fd(output->backend);
    if (fd < 0) return NULL;
    const uint32_t crtc_id = connector_crtc(fd, wlr_drm_connector_get_id(output));
    if (!crtc_id) return NULL;
    drmModeCrtc *crtc = drmModeGetCrtc(fd, crtc_id);
    if (!crtc) return NULL;
    const uint32_t fb_id = crtc->mode_valid ? crtc->buffer_id : 0;
    drmModeFreeCrtc(crtc);
    if (!fb_id) return NULL;
    drmModeFB2 *fb = drmModeGetFB2(fd, fb_id);
    if (!fb) return NULL;
    struct inherited_buffer *buffer = NULL;
    struct wlr_dmabuf_attributes dmabuf = {
        .width = (int32_t)fb->width,
        .height = (int32_t)fb->height,
        .format = fb->pixel_format,
        .modifier = (fb->flags & DRM_MODE_FB_MODIFIERS) ? fb->modifier : DRM_FORMAT_MOD_INVALID,
    };
    for (int i = 0; i < WLR_DMABUF_MAX_PLANES; i++) dmabuf.fd[i] = -1;
    bool ok = fb->handles[0] != 0;
    for (int i = 0; ok && i < 4 && fb->handles[i]; i++) {
        if (i >= WLR_DMABUF_MAX_PLANES || drmPrimeHandleToFD(fd, fb->handles[i], DRM_CLOEXEC, &dmabuf.fd[i]) != 0) {
            ok = false;
            break;
        }
        dmabuf.offset[i] = fb->offsets[i];
        dmabuf.stride[i] = fb->pitches[i];
        dmabuf.n_planes = i + 1;
    }
    // The handles are ours to close, once each.
    for (int i = 0; i < 4; i++) {
        if (!fb->handles[i]) continue;
        bool seen = false;
        for (int j = 0; j < i; j++) seen = seen || fb->handles[j] == fb->handles[i];
        if (!seen) drmCloseBufferHandle(fd, fb->handles[i]);
    }
    drmModeFreeFB2(fb);
    if (ok) buffer = calloc(1, sizeof(*buffer));
    if (!buffer) {
        if (!ok) wlr_log(WLR_DEBUG, "output %s: cannot export the framebuffer left on screen", output->name);
        wlr_dmabuf_attributes_finish(&dmabuf);
        return NULL;
    }
    buffer->dmabuf = dmabuf;
    wlr_buffer_init(&buffer->base, &inherited_impl, dmabuf.width, dmabuf.height);
    return &buffer->base;
}

uint32_t rediwm_output_inherited_format(struct wlr_buffer *base) {
    struct wlr_dmabuf_attributes dmabuf;
    return wlr_buffer_get_dmabuf(base, &dmabuf) ? dmabuf.format : 0;
}
