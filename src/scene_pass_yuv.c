// External samplers return RGB. Supply the client's coefficients and range at
// EGLImage import, before the driver converts/clamps the samples. The original
// buffer, plane layout, modifier and acquire/release synchronization stay intact.
#include "scene_pass_internal.h"
#include "node.h"
#include "gles/interop.h"
#include <drm_fourcc.h>

struct yuv_image {
    struct wlr_addon addon;
    struct wl_list link;
    EGLDisplay display;
    EGLImageKHR image, chroma;
    bool deep;
    PFNEGLDESTROYIMAGEKHRPROC destroy_image;
    enum wlr_color_encoding encoding;
    enum wlr_color_range range;
};
static void yuv_destroy(struct wlr_addon *addon) {
    struct yuv_image *y = wl_container_of(addon, y, addon);
    y->destroy_image(y->display, y->image);
    if (y->chroma) y->destroy_image(y->display, y->chroma);
    wlr_addon_finish(addon);
    wl_list_remove(&y->link);
    free(y);
}
static const struct wlr_addon_interface yuv_impl = {"rediwm-ycbcr", yuv_destroy};
void scene_pass_yuv_finish(struct rediwm_scene_renderer *r) {
    struct yuv_image *y, *next;
    wl_list_for_each_safe(y, next, &r->yuv_images, link) yuv_destroy(&y->addon);
}

// NVIDIA ignores range and matrix hints on linear NV12 and P010. The
// single-channel formats and RG views on this driver expose Y and Cb/Cr
// directly. Keep opaque modifier layouts together for the driver's importer.
static bool split_planes(struct yuv_image *y, const struct wlr_dmabuf_attributes *dma,
        PFNEGLCREATEIMAGEKHRPROC create_image) {
    if (dma->modifier != DRM_FORMAT_MOD_LINEAR || dma->n_planes != 2 ||
            (dma->format != DRM_FORMAT_NV12 && dma->format != DRM_FORMAT_P010)) return false;
    y->deep = dma->format == DRM_FORMAT_P010;
    struct wlr_dmabuf_attributes plane = *dma;
    plane.n_planes = 1;
    plane.format = y->deep ? DRM_FORMAT_R16 : DRM_FORMAT_R8;
    y->image = gles_import_image(create_image, y->display, &plane, WLR_COLOR_ENCODING_NONE, WLR_COLOR_RANGE_NONE);
    if (!y->image) return false;
    plane.format = y->deep ? DRM_FORMAT_RG1616 : DRM_FORMAT_RG88;
    plane.width = (dma->width + 1) / 2;
    plane.height = (dma->height + 1) / 2;
    plane.fd[0] = dma->fd[1];
    plane.offset[0] = dma->offset[1];
    plane.stride[0] = dma->stride[1];
    y->chroma = gles_import_image(create_image, y->display, &plane, WLR_COLOR_ENCODING_NONE, WLR_COLOR_RANGE_NONE);
    if (y->chroma) return true;
    y->destroy_image(y->display, y->image);
    y->image = EGL_NO_IMAGE_KHR;
    return false;
}

static struct yuv_image *image_create(struct pass *p, const struct rediwm_buffer *b,
        struct wlr_buffer *storage) {
    struct wlr_dmabuf_attributes dma;
    if (!wlr_buffer_get_dmabuf(storage, &dma)) return NULL;
    PFNEGLCREATEIMAGEKHRPROC create_image = (PFNEGLCREATEIMAGEKHRPROC)eglGetProcAddress("eglCreateImageKHR");
    PFNEGLDESTROYIMAGEKHRPROC destroy_image = (PFNEGLDESTROYIMAGEKHRPROC)eglGetProcAddress("eglDestroyImageKHR");
    if (!create_image || !destroy_image) return NULL;
    struct yuv_image *y = calloc(1, sizeof(*y));
    if (!y) return NULL;
    y->display = p->state.display;
    y->destroy_image = destroy_image;
    y->encoding = b->color_encoding;
    y->range = b->color_range;
    if (!p->renderer->split_linear_yuv || !split_planes(y, &dma, create_image)) {
        y->image = gles_import_image(create_image, y->display, &dma, y->encoding, y->range);
        if (!y->image) { free(y); return NULL; }
    }
    wlr_log(WLR_DEBUG, "Imported tagged video EGLImage %dx%d format %#x", dma.width, dma.height, dma.format);
    wlr_addon_init(&y->addon, &storage->addons, p->renderer, &yuv_impl);
    wl_list_insert(&p->renderer->yuv_images, &y->link);
    return y;
}

bool scene_pass_yuv_texture(struct pass *p, struct wlr_gles2_texture_attribs *texture,
        enum wlr_scale_filter_mode filter_mode) {
    const struct rediwm_buffer *b = p->source;
    if (b->color_encoding == WLR_COLOR_ENCODING_NONE || b->color_encoding == WLR_COLOR_ENCODING_IDENTITY)
        return true;
    if (!b->buffer) return false;
    // wlroots replaces the client wrapper on every immutable DMA-BUF
    // commit. A decoder reuses the storage across many such wrappers.
    struct wlr_client_buffer *client = wlr_client_buffer_get(b->buffer);
    struct wlr_buffer *storage = client && client->source ? client->source : b->buffer;
    struct wlr_addon *addon = wlr_addon_find(&storage->addons, p->renderer, &yuv_impl);
    struct yuv_image *y = addon ? wl_container_of(addon, y, addon) : NULL;
    if (y && !y->chroma && (y->encoding != b->color_encoding || y->range != b->color_range)) {
        yuv_destroy(&y->addon);
        y = NULL;
    }
    if (!y) y = image_create(p, b, storage);
    if (!y) return false;
    if (!p->yuv_texture) glGenTextures(1, &p->yuv_texture);
    glActiveTexture(GL_TEXTURE0);
    glBindTexture(GL_TEXTURE_EXTERNAL_OES, p->yuv_texture);
    PFNGLEGLIMAGETARGETTEXTURE2DOESPROC bind_image =
        (PFNGLEGLIMAGETARGETTEXTURE2DOESPROC)eglGetProcAddress("glEGLImageTargetTexture2DOES");
    if (!bind_image) return false;
    bind_image(GL_TEXTURE_EXTERNAL_OES, y->image);
    if (y->chroma) {
        glActiveTexture(GL_TEXTURE2);
        if (!p->chroma_texture) {
            glGetIntegerv(GL_TEXTURE_BINDING_EXTERNAL_OES, &p->saved_chroma);
            glGenTextures(1, &p->chroma_texture);
        }
        glBindTexture(GL_TEXTURE_EXTERNAL_OES, p->chroma_texture);
        bind_image(GL_TEXTURE_EXTERNAL_OES, y->chroma);
        GLint filter = filter_mode == WLR_SCALE_FILTER_NEAREST ? GL_NEAREST : GL_LINEAR;
        glTexParameteri(GL_TEXTURE_EXTERNAL_OES, GL_TEXTURE_MIN_FILTER, filter);
        glTexParameteri(GL_TEXTURE_EXTERNAL_OES, GL_TEXTURE_MAG_FILTER, filter);
        glActiveTexture(GL_TEXTURE0);
    }
    if (glGetError() != GL_NO_ERROR) return false;
    if (y->chroma) {
        bool bt709 = b->color_encoding == WLR_COLOR_ENCODING_BT709;
        bool bt2020 = b->color_encoding == WLR_COLOR_ENCODING_BT2020;
        p->yuv_coefficients[0] = bt709 ? .2126f : bt2020 ? .2627f : .299f;
        p->yuv_coefficients[1] = bt709 ? .0722f : bt2020 ? .0593f : .114f;
        p->yuv_coefficients[2] = b->color_range == WLR_COLOR_RANGE_FULL;
        p->yuv_coefficients[3] = y->deep ? 65535.f / 256.f : 255.f;
    }
    texture->target = GL_TEXTURE_EXTERNAL_OES;
    texture->tex = p->yuv_texture;
    return true;
}
