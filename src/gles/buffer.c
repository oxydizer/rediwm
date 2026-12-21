// A buffer addon caches the EGLImage and its framebuffer for the lifetime of
// the storage. It never holds a lock that could keep a swapchain slot busy.
#include "internal.h"

struct gles_image {
    struct wlr_addon addon;
    struct wl_list link;
    struct owned_gles *renderer;
    EGLImageKHR image;
    GLuint fbo, storage;
    bool renderable;
};

static void image_destroy(struct wlr_addon *addon) {
    struct gles_image *image = wl_container_of(addon, image, addon);
    struct owned_gles *renderer = image->renderer;
    wlr_addon_finish(addon);
    wl_list_remove(&image->link);
    struct saved_context saved;
    if ((image->fbo || image->storage) && gles_enter(&renderer->egl, &saved)) {
        glDeleteFramebuffers(1, &image->fbo);
        glDeleteRenderbuffers(1, &image->storage);
        gles_leave(&renderer->egl, &saved);
    }
    renderer->destroy_image(renderer->egl.display, image->image);
    free(image);
}

static const struct wlr_addon_interface image_impl = {"rediwm-gles-image", image_destroy};

void owned_gles_finish_images(struct owned_gles *renderer) {
    struct gles_image *image, *next;
    wl_list_for_each_safe(image, next, &renderer->images, link) image_destroy(&image->addon);
}

static struct gles_image *image_for(struct owned_gles *renderer, struct wlr_buffer *buffer, bool *created) {
    *created = false;
    struct wlr_addon *addon = wlr_addon_find(&buffer->addons, renderer, &image_impl);
    struct gles_image *image;
    if (addon) return wl_container_of(addon, image, addon);
    struct wlr_dmabuf_attributes dma;
    if (!wlr_buffer_get_dmabuf(buffer, &dma) || dma.width != buffer->width || dma.height != buffer->height ||
            !wlr_drm_format_set_has(&renderer->sample, dma.format, dma.modifier)) return NULL;
    image = calloc(1, sizeof(*image));
    if (!image) return NULL;
    image->image = gles_import_image(renderer->create_image, renderer->egl.display,
        &dma, WLR_COLOR_ENCODING_NONE, WLR_COLOR_RANGE_NONE);
    if (image->image == EGL_NO_IMAGE_KHR) {
        wlr_log(WLR_ERROR, "EGLImage import failed for %#x (EGL %#x)", dma.format, eglGetError());
        free(image);
        return NULL;
    }
    image->renderer = renderer;
    image->renderable = wlr_drm_format_set_has(&renderer->device->render, dma.format, dma.modifier);
    wlr_addon_init(&image->addon, &buffer->addons, renderer, &image_impl);
    wl_list_insert(&renderer->images, &image->link);
    *created = true;
    return image;
}

// Called by scene_pass with the renderer context current.
GLuint owned_gles_fbo(struct owned_gles *renderer, struct wlr_buffer *buffer) {
    bool created;
    struct gles_image *image = image_for(renderer, buffer, &created);
    if (!image) return 0;
    if (!image->renderable) {
        if (created) image_destroy(&image->addon);
        return 0;
    }
    if (image->fbo) return image->fbo;
    GLint saved_fbo, saved_storage;
    glGetIntegerv(GL_FRAMEBUFFER_BINDING, &saved_fbo);
    glGetIntegerv(GL_RENDERBUFFER_BINDING, &saved_storage);
    glGenRenderbuffers(1, &image->storage);
    glBindRenderbuffer(GL_RENDERBUFFER, image->storage);
    renderer->bind_storage(GL_RENDERBUFFER, image->image);
    glGenFramebuffers(1, &image->fbo);
    glBindFramebuffer(GL_FRAMEBUFFER, image->fbo);
    glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, image->storage);
    GLenum status = glCheckFramebufferStatus(GL_FRAMEBUFFER);
    GLenum error = glGetError();
    bool ok = status == GL_FRAMEBUFFER_COMPLETE && error == GL_NO_ERROR;
    glBindFramebuffer(GL_FRAMEBUFFER, saved_fbo);
    glBindRenderbuffer(GL_RENDERBUFFER, saved_storage);
    if (!ok) {
        // Preserve an image already used by a sampling texture. Only these
        // unsuccessfully created attachments belong to this attempt.
        glDeleteFramebuffers(1, &image->fbo);
        glDeleteRenderbuffers(1, &image->storage);
        image->fbo = image->storage = 0;
        if (created) image_destroy(&image->addon);
        return 0;
    }
    return image->fbo;
}

// Each import has its own texture name and buffer lock. Destroying a texture
// releases the producer even though the next commit can reuse the EGLImage.
bool owned_gles_bind_image(struct owned_gles *renderer, struct wlr_buffer *buffer,
        const struct wlr_dmabuf_attributes *dma, struct owned_texture *texture) {
    bool created;
    struct gles_image *image = image_for(renderer, buffer, &created);
    if (!image) return false;
    struct saved_context saved;
    if (!gles_enter(&renderer->egl, &saved)) {
        if (created) image_destroy(&image->addon);
        return false;
    }
    bool external = wlr_drm_format_set_has(&renderer->external, dma->format, dma->modifier);
    GLenum target = external ? GL_TEXTURE_EXTERNAL_OES : GL_TEXTURE_2D;
    GLint binding;
    glGetIntegerv(external ? GL_TEXTURE_BINDING_EXTERNAL_OES : GL_TEXTURE_BINDING_2D, &binding);
    texture->format = dma->format;
    texture->gl.target = target;
    texture->gl.has_alpha = owned_gles_has_alpha(dma->format);
    glGenTextures(1, &texture->gl.tex);
    glBindTexture(target, texture->gl.tex);
    renderer->bind_texture(target, image->image);
    glTexParameteri(target, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(target, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    glBindTexture(target, binding);
    bool ok = glGetError() == GL_NO_ERROR;
    if (!ok) {
        // Retire the failed texture in its owning context, before restoring
        // the caller context. A cached image may have other live siblings.
        glDeleteTextures(1, &texture->gl.tex);
        texture->gl.tex = 0;
        if (created) image_destroy(&image->addon);
    }
    gles_leave(&renderer->egl, &saved);
    if (ok) texture->buffer = wlr_buffer_lock(buffer);
    return ok;
}
