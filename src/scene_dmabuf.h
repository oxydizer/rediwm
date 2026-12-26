// Share the kernel fence exchange across rendering APIs. Publication
// covers every plane before the buffer can reach a consumer.
#pragma once
#include "platform/dmabuf_sync.h"
#include <unistd.h>
#include <wlr/types/wlr_buffer.h>

static inline bool scene_dmabuf_exchange_supported(struct wlr_buffer *buffer) {
    struct wlr_dmabuf_attributes dma;
    if (!buffer || !wlr_buffer_get_dmabuf(buffer, &dma)) return false;
    int probe = dmabuf_export_fence(dma.fd[0], true);
    if (probe < 0) return false;
    bool importable = dmabuf_import_fence(dma.fd[0], probe, true);
    close(probe);
    return importable;
}

static inline bool scene_dmabuf_publish_fence(struct wlr_buffer *buffer, int fd, bool write_access) {
    struct wlr_dmabuf_attributes dma;
    if (!wlr_buffer_get_dmabuf(buffer, &dma)) return false;
    for (int i = 0; i < dma.n_planes; i++)
        if (!dmabuf_import_fence(dma.fd[i], fd, write_access)) return false;
    return true;
}
