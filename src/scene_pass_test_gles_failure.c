// Included by the noninstalled GPU fixture. Replace one backend callback at a
// time, then restore it before checking that a fresh operation succeeds.

static EGLint EGLAPIENTRY fail_dup_fence(EGLDisplay display, EGLSyncKHR sync) {
    (void)display;
    (void)sync;
    return EGL_NO_NATIVE_FENCE_FD_ANDROID;
}

static void GL_APIENTRY fail_bind_texture(GLenum target, GLeglImageOES image) {
    (void)target;
    (void)image;
    glBindTexture(0, 0); // deterministic GL_INVALID_ENUM
}

static void GL_APIENTRY fail_bind_storage(GLenum target, GLeglImageOES image) {
    (void)target;
    (void)image;
    glBindRenderbuffer(0, 0);
}

static void gles_binding_failure(struct rediwm_scene_renderer *r,
        struct wlr_allocator *allocator) {
    if (!rediwm_renderer_is_owned_gles(r->renderer)) return;
    struct owned_gles *gles = owned_gles_from_renderer(r->renderer);
    struct wlr_buffer *source = rediwm_scene_allocate_buffer(r, allocator, DRM_FORMAT_XRGB8888, WIDTH, HEIGHT);
    assert(source && source->n_locks == 0);
    int images = wl_list_length(&gles->images);
    int textures = wl_list_length(&gles->textures);
    PFNGLEGLIMAGETARGETTEXTURE2DOESPROC bind = gles->bind_texture;
    gles->bind_texture = fail_bind_texture;
    assert(!wlr_texture_from_buffer(r->renderer, source));
    assert(wl_list_length(&gles->images) == images);
    assert(wl_list_length(&gles->textures) == textures && source->n_locks == 0);
    gles->bind_texture = bind;

    struct wlr_texture *t = wlr_texture_from_buffer(r->renderer, source);
    assert(t && source->n_locks == 1);
    assert(wl_list_length(&gles->images) == images + 1);
    gles->bind_texture = fail_bind_texture;
    assert(!wlr_texture_from_buffer(r->renderer, source));
    assert(wl_list_length(&gles->images) == images + 1);
    assert(wl_list_length(&gles->textures) == textures + 1 && source->n_locks == 1);
    gles->bind_texture = bind;
    // A failed renderbuffer binding must preserve the cached sampling image.
    PFNGLEGLIMAGETARGETRENDERBUFFERSTORAGEOESPROC storage = gles->bind_storage;
    gles->bind_storage = fail_bind_storage;
    assert(!rediwm_scene_pass_begin(r, source, NULL));
    assert(!r->active && source->n_locks == 1);
    assert(wl_list_length(&gles->images) == images + 1);
    gles->bind_storage = storage;
    struct wlr_render_pass *pass = rediwm_scene_pass_begin(r, source, NULL);
    assert(pass);
    clear(pass);
    assert(wlr_render_pass_submit(pass));
    wlr_texture_destroy(t);
    assert(source->n_locks == 0 && wl_list_length(&gles->textures) == textures);
    wlr_buffer_drop(source);
    assert(wl_list_length(&gles->images) == images);
    puts("PASS: GLES failed EGLImage texture and renderbuffer binding, cache and retry");
}

static void gles_completion_failure(struct rediwm_scene_renderer *r,
        struct wlr_allocator *allocator, struct wlr_buffer *target) {
    if (!rediwm_renderer_is_owned_gles(r->renderer) || !r->has_sync) return;
    int drm_fd = wlr_renderer_get_drm_fd(r->renderer);
    struct wlr_drm_syncobj_timeline *missing = wlr_drm_syncobj_timeline_create(drm_fd);
    struct wlr_drm_syncobj_timeline *signal = wlr_drm_syncobj_timeline_create(drm_fd);
    assert(missing && signal);
    struct wlr_buffer *source = rediwm_scene_allocate_buffer(r, allocator, DRM_FORMAT_XRGB8888, WIDTH, HEIGHT);
    assert(source);
    struct wlr_render_pass *pass = rediwm_scene_pass_begin(r, source, NULL);
    assert(pass);
    clear(pass);
    assert(wlr_render_pass_submit(pass));
    struct wlr_texture *t = wlr_texture_from_buffer(r->renderer, source);
    assert(t && source->n_locks == 1);
    struct wlr_render_texture_options draw = {.texture = t, .dst_box = {7, 9, TW, TH}};
    const struct wlr_buffer_pass_options options = {.signal_timeline = signal, .signal_point = 1};
    size_t target_locks = target->n_locks;

    for (int failure = 0; failure < 2; failure++) {
        pass = rediwm_scene_pass_begin(r, target, &options);
        assert(pass);
        clear(pass);
        wlr_render_pass_add_texture(pass, &draw);
        assert(!owned_pass(pass)->failed);
        assert(source->n_locks == (r->exchange_fences ? 2u : 1u));
        PFNEGLDUPNATIVEFENCEFDANDROIDPROC dup = r->dup_fence;
        if (failure == 0) {
            struct wlr_render_texture_options bad = draw;
            bad.wait_timeline = missing;
            bad.wait_point = 99;
            wlr_render_pass_add_texture(pass, &bad);
            assert(owned_pass(pass)->failed);
        } else {
            r->dup_fence = fail_dup_fence;
        }
        assert(!wlr_render_pass_submit(pass));
        r->dup_fence = dup;
        assert(!r->active && target->n_locks == target_locks && source->n_locks == 1);
        // No success point may have been exported on either failure.
        int fd = wlr_drm_syncobj_timeline_export_sync_file(signal, 1);
        assert(fd < 0);
    }
    pass = rediwm_scene_pass_begin(r, target, &options);
    assert(pass);
    clear(pass);
    wlr_render_pass_add_texture(pass, &draw);
    assert(wlr_render_pass_submit(pass));
    int fd = wlr_drm_syncobj_timeline_export_sync_file(signal, 1);
    assert(fd >= 0);
    struct pollfd pending = {.fd = fd, .events = POLLIN};
    assert(poll(&pending, 1, 2000) == 1 && pending.revents == POLLIN);
    close(fd);
    assert(source->n_locks == 1 && target->n_locks == target_locks);
    wlr_texture_destroy(t);
    assert(source->n_locks == 0);
    wlr_buffer_drop(source);
    wlr_drm_syncobj_timeline_unref(missing);
    wlr_drm_syncobj_timeline_unref(signal);
    puts("PASS: GLES failed draw and fence export leave no success point, release locks, and recover");
}
