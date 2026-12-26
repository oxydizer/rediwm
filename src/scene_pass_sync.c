// EGL native fences order explicit client timelines and implicit DMA-BUF
// readers/writers. No GL handles cross into output state or presentation.
#include "scene_pass_internal.h"
#include "scene_dmabuf.h"
#include "scene_completion.h"

static bool wait_file(struct pass *p, int fd) {
    if (fd < 0) return false;
    struct rediwm_scene_renderer *r = p->renderer;
    EGLint attrs[] = {EGL_SYNC_NATIVE_FENCE_FD_ANDROID, fd, EGL_NONE};
    EGLSyncKHR sync = r->create_sync(p->state.display, EGL_SYNC_NATIVE_FENCE_ANDROID, attrs);
    if (sync == EGL_NO_SYNC_KHR) { close(fd); return false; }
    // EGL owns the fd after a successful import. GPU wait, never a CPU poll.
    bool ok = r->wait_sync(p->state.display, sync, 0) == EGL_TRUE;
    r->destroy_sync(p->state.display, sync);
    return ok;
}

static bool wait_buffer(struct pass *p, struct wlr_buffer *buffer, bool write) {
    struct wlr_dmabuf_attributes dma;
    if (!wlr_buffer_get_dmabuf(buffer, &dma)) return false;
    for (int i = 0; i < dma.n_planes; i++)
        if (!wait_file(p, dmabuf_export_fence(dma.fd[i], write))) return false;
    return true;
}

bool scene_pass_wait_target(struct pass *p, struct wlr_buffer *buffer) {
    return !p->renderer->exchange_fences || wait_buffer(p, buffer, true);
}

bool scene_pass_wait_texture(struct pass *p, struct wlr_texture *texture,
        struct wlr_drm_syncobj_timeline *timeline, uint64_t point) {
    if (timeline) return p->renderer->has_sync &&
        wait_file(p, wlr_drm_syncobj_timeline_export_sync_file(timeline, point));
    if (!p->renderer->exchange_fences) return true;
    struct wlr_buffer *buffer = owned_gles_texture_buffer(texture);
    if (!buffer) return true; // shm is already uploaded in this context
    if (buffer == p->buffer) return false;
    struct wlr_buffer **slot;
    wl_array_for_each(slot, &p->implicit_reads) if (*slot == buffer) return true;
    if (!wait_buffer(p, buffer, false)) return false;
    slot = wl_array_add(&p->implicit_reads, sizeof(*slot));
    if (!slot) return false;
    *slot = wlr_buffer_lock(buffer);
    return true;
}

static int completion_export(void *ctx) {
    struct pass *p = ctx;
    struct rediwm_scene_renderer *r = p->renderer;
    EGLSyncKHR sync = r->create_sync(p->state.display, EGL_SYNC_NATIVE_FENCE_ANDROID, NULL);
    if (sync == EGL_NO_SYNC_KHR) return -1;
    glFlush();
    int fd = r->dup_fence(p->state.display, sync);
    r->destroy_sync(p->state.display, sync);
    return fd;
}

static bool completion_implicit(void *ctx, int fd) {
    struct pass *p = ctx;
    bool ok = scene_dmabuf_publish_fence(p->buffer, fd, true);
    struct wlr_buffer **slot;
    // Try every retained reader even if one import fails.
    wl_array_for_each(slot, &p->implicit_reads)
        ok = scene_dmabuf_publish_fence(*slot, fd, false) && ok;
    return ok;
}

static bool completion_explicit(void *ctx, int fd) {
    struct pass *p = ctx;
    return wlr_drm_syncobj_timeline_import_sync_file(p->signal_timeline, p->signal_point, fd);
}

static void completion_close(void *ctx, int fd) { (void)ctx; close(fd); }
static void completion_flush(void *ctx) { (void)ctx; glFlush(); }
static void completion_finish(void *ctx) { (void)ctx; glFinish(); }

static void completion_retire(void *ctx) {
    struct pass *p = ctx;
    struct wlr_buffer **slot;
    wl_array_for_each(slot, &p->implicit_reads) wlr_buffer_unlock(*slot);
    wl_array_release(&p->implicit_reads);
}

bool scene_pass_finish_gles(struct pass *p) {
    const struct scene_completion_ops ops = {
        .export_fence = completion_export,
        .publish_implicit = completion_implicit,
        .publish_explicit = completion_explicit,
        .close_fence = completion_close,
        .flush = completion_flush,
        .finish = completion_finish,
        .retire = completion_retire,
    };
    return scene_complete(&ops, p, p->failed, p->renderer->exchange_fences, p->signal_timeline != NULL);
}
