// Private to the opt-in renderer. All GL objects belong to this EGL context.
#pragma once
#define WLR_USE_UNSTABLE
#define WLR_PRIVATE private
#include "interop.h"
#include <GLES2/gl2ext.h>
#include <drm_fourcc.h>
#include <gbm.h>
#include <stdlib.h>
#include <wlr/render/drm_format_set.h>
#include <wlr/render/interface.h>
#include <wlr/types/wlr_buffer.h>
#include <wlr/util/log.h>

struct owned_gles {
    struct wlr_renderer base;
    struct gles_context egl;
    struct gbm_device *device;
    int fd;
    struct rediwm_scene_renderer *scene; // borrowed while the output renderer is alive
    struct wlr_drm_format_set shm, render;
    const char *extensions;
    GLint max_texture_size;
    PFNEGLCREATEIMAGEKHRPROC create_image;
    PFNEGLDESTROYIMAGEKHRPROC destroy_image;
    PFNGLEGLIMAGETARGETRENDERBUFFERSTORAGEOESPROC bind_storage;
    struct wl_list images;
    struct wl_list textures;
};

struct owned_texture {
    struct wlr_texture base;
    struct wl_list link;
    struct wlr_gles2_texture_attribs gl;
    uint32_t format;
};

struct owned_gles *owned_gles_from_renderer(struct wlr_renderer *);
bool owned_gles_init_shm(struct owned_gles *);
struct wlr_texture *owned_gles_texture(struct wlr_renderer *, struct wlr_buffer *);
GLuint owned_gles_fbo(struct owned_gles *, struct wlr_buffer *);
void owned_gles_finish_images(struct owned_gles *);
